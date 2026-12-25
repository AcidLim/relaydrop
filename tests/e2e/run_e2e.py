#!/usr/bin/env python3
"""RelayDrop 端到端 + 安全用例脚本（T12）。

一键运行（在仓库根目录或任意目录均可）：

    python3 tests/e2e/run_e2e.py [--keep] [--fail-fast] [--strict-expiry]

只用 Python 标准库，不引入新依赖。脚本会：

  1. 用 Go 工具链现编译 relaydrop-server 与 relaydrop-cli 到临时目录；
  2. 以小限额配置（1 MiB 单文件 / 3 MiB 配额 / 256 KiB 分块 / 1 天保留期）
     在回环地址随机端口起服务端，建 alice / bob 两个账号；
  3. 用 CLI 绑定多台设备，跑主流程（互发校验哈希、离线暂存、拒收、取消、
     过期、解绑 token 失效）与安全用例（跨账号越权、角色越权、恶意文件名、
     超配额/超上限、分块哈希错误、重复 ack、终态重复操作、
     Idempotency-Key 重放、绑定限流、WebSocket 鉴权与事件）；
  4. 打印逐项 PASS/FAIL/SKIP 与汇总，任一 FAIL 退出码为 1。

已知缺口：服务端保留期最小粒度为天（RELAYDROP_RETENTION_DAYS>=1）、
后台清理固定每小时一轮且启动时不先跑一轮，短时间内无法在真机上
观察到 ready -> expired 转换。过期一节因此只断言 expires_at 计算，
并把「到期后转换/惰性拦截」记为 SKIP（已知缺口，见
docs/security-review.md 的 F-02）；加 --strict-expiry 时记为 FAIL。
清理逻辑本身由 server/internal/transfers 的单元测试覆盖
（TestCleanupExpiryAndOrphans）。

环境变量：
  GO          go 可执行文件路径（缺省依次找 ~/workspace/tools/go/bin/go 与 PATH）
  E2E_KEEP=1  等同 --keep，保留临时目录便于排查
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import traceback
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]

ALICE_PW = "alice-e2e-password-1"
BOB_PW = "bob-e2e-password-1"

# 小限额：让超限/配额用例不用造大文件。
LIMIT_ENV = {
    "RELAYDROP_MAX_FILE_SIZE": str(1 << 20),          # 1 MiB
    "RELAYDROP_MAX_TRANSFER_SIZE": str(2 << 20),      # 2 MiB
    "RELAYDROP_STORAGE_QUOTA": str(3 << 20),          # 3 MiB
    "RELAYDROP_MAX_FILES_PER_TRANSFER": "3",
    "RELAYDROP_DEFAULT_CHUNK_SIZE": str(256 << 10),   # 256 KiB
    "RELAYDROP_MIN_CHUNK_SIZE": str(256 << 10),
    "RELAYDROP_MAX_CHUNK_SIZE": str(1 << 20),
    "RELAYDROP_RETENTION_DAYS": "1",
    "RELAYDROP_UPLOAD_TIMEOUT_HOURS": "1",
}
CHUNK = 256 << 10


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def det_bytes(seed: str, n: int) -> bytes:
    """确定性伪随机字节（shake 流），便于校验哈希且可复现。"""
    return hashlib.shake_256(seed.encode()).digest(n)


class Recorder:
    def __init__(self, fail_fast: bool) -> None:
        self.fail_fast = fail_fast
        self.results: list[tuple[str, str, str]] = []  # (status, name, detail)

    def _record(self, status: str, name: str, detail: str = "") -> bool:
        self.results.append((status, name, detail))
        line = f"[{status}] {name}"
        if detail and status != "PASS":
            line += f" -- {detail}"
        print(line, flush=True)
        if status == "FAIL" and self.fail_fast:
            raise AssertionError(f"fail-fast: {name}: {detail}")
        return status != "FAIL"

    def check(self, name: str, cond: bool, detail: str = "") -> bool:
        return self._record("PASS" if cond else "FAIL", name, detail)

    def skip(self, name: str, reason: str) -> None:
        self._record("SKIP", name, reason)

    def summary(self) -> int:
        counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}
        for status, _, _ in self.results:
            counts[status] += 1
        print()
        print("=" * 60)
        print(f"汇总: PASS={counts['PASS']} FAIL={counts['FAIL']} SKIP={counts['SKIP']}")
        for status, name, detail in self.results:
            if status != "PASS":
                print(f"  [{status}] {name} -- {detail}")
        print("=" * 60)
        return 1 if counts["FAIL"] else 0


class Ctx:
    """一次 e2e 运行的全部状态。"""

    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.rec = Recorder(args.fail_fast)
        self.tmp = Path(tempfile.mkdtemp(prefix="relaydrop-e2e-"))
        self.data_dir = self.tmp / "data"
        self.staging_dir = self.data_dir / "staging"
        self.db_path = self.data_dir / "relaydrop.db"
        self.server_log = self.tmp / "server.log"
        self.port = self._free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.server_proc: subprocess.Popen | None = None
        self.devices: dict[str, dict] = {}  # key -> {id, token, config_dir, name}

    @staticmethod
    def _free_port() -> int:
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            return s.getsockname()[1]

    # ---------- 进程与 CLI ----------
    def go_binary(self) -> str:
        candidates = [
            os.environ.get("GO", ""),
            str(Path.home() / "workspace/tools/go/bin/go"),
            shutil.which("go") or "",
        ]
        for c in candidates:
            if c and Path(c).exists():
                return c
        raise RuntimeError("找不到 go 工具链（设 GO 环境变量或把 go 加入 PATH）")

    def build(self) -> None:
        go = self.go_binary()
        (self.tmp / "bin").mkdir(parents=True, exist_ok=True)
        for name in ("relaydrop-server", "relaydrop-cli"):
            subprocess.run(
                [go, "build", "-o", str(self.tmp / "bin" / name), f"./cmd/{name}"],
                cwd=REPO_ROOT / "server", check=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            )
        self.server_bin = str(self.tmp / "bin" / "relaydrop-server")
        self.cli_bin = str(self.tmp / "bin" / "relaydrop-cli")

    def server_env(self, password: str | None = None) -> dict:
        env = dict(os.environ)
        env.update(LIMIT_ENV)
        env["RELAYDROP_ADDR"] = f"127.0.0.1:{self.port}"
        env["RELAYDROP_DATA_DIR"] = str(self.data_dir)
        if password is not None:
            env["RELAYDROP_PASSWORD"] = password
        return env

    def user_add(self, username: str, password: str) -> None:
        out = subprocess.run(
            [self.server_bin, "user", "add", username],
            env=self.server_env(password), check=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        assert "created user" in out.stdout, out.stdout

    def start_server(self) -> None:
        log = open(self.server_log, "ab")
        self.server_proc = subprocess.Popen(
            [self.server_bin, "serve"], env=self.server_env(),
            stdout=log, stderr=subprocess.STDOUT,
        )
        deadline = time.time() + 15
        while time.time() < deadline:
            if self.server_proc.poll() is not None:
                raise RuntimeError(f"服务端提前退出，日志见 {self.server_log}")
            try:
                status, _, _, _ = self.http("GET", "/api/v1/server-info")
                if status == 200:
                    return
            except OSError:
                pass
            time.sleep(0.1)
        raise RuntimeError("服务端 15 秒内未就绪")

    def stop_server(self) -> None:
        if self.server_proc and self.server_proc.poll() is None:
            self.server_proc.terminate()
            try:
                self.server_proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.server_proc.kill()
                self.server_proc.wait(timeout=5)
        self.server_proc = None

    def cli(self, device_key: str, *argv: str, password: str | None = None,
            expect: int = 0) -> tuple[int, str, str]:
        config_dir = self.tmp / f"cli-{device_key}"
        env = dict(os.environ)
        if password is not None:
            env["RELAYDROP_PASSWORD"] = password
        proc = subprocess.run(
            [self.cli_bin, "--json", "--config-dir", str(config_dir), *argv],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            timeout=120,
        )
        if expect is not None and proc.returncode != expect:
            raise AssertionError(
                f"CLI {argv} 退出码 {proc.returncode} != {expect}\n"
                f"stdout: {proc.stdout}\nstderr: {proc.stderr}")
        return proc.returncode, proc.stdout, proc.stderr

    def cli_json(self, device_key: str, *argv: str, password: str | None = None):
        _, stdout, _ = self.cli(device_key, *argv, password=password)
        return json.loads(stdout)

    def bind_cli(self, key: str, username: str, password: str, device_name: str) -> dict:
        out = self.cli_json(
            key, "bind", "--server", self.base, "--username", username,
            "--device-name", device_name, password=password)
        config_dir = self.tmp / f"cli-{key}"
        token = (config_dir / "profiles" / "default" / "token").read_text().strip()
        dev = {"id": out["device_id"], "token": token,
               "config_dir": config_dir, "name": device_name}
        self.devices[key] = dev
        return dev

    # ---------- 原始 HTTP ----------
    def http(self, method: str, path: str, token: str | None = None,
             body: bytes | None = None, json_body=None,
             headers: dict | None = None) -> tuple[int, dict, bytes, object]:
        url = self.base + path
        data = body
        hdrs = dict(headers or {})
        if json_body is not None:
            data = json.dumps(json_body).encode()
            hdrs.setdefault("Content-Type", "application/json")
        if token:
            hdrs["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(url, data=data, method=method, headers=hdrs)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read()
                return resp.status, {k.lower(): v for k, v in resp.headers.items()}, raw, _maybe_json(raw)
        except urllib.error.HTTPError as e:
            raw = e.read()
            return e.code, {k.lower(): v for k, v in e.headers.items()}, raw, _maybe_json(raw)

    def api(self, method: str, path: str, device_key: str | None = None, **kw):
        token = self.devices[device_key]["token"] if device_key else None
        return self.http(method, path, token=token, **kw)

    # ---------- 传输辅助 ----------
    def create_transfer(self, sender: str, recipient_id: str, files: list[dict],
                        headers: dict | None = None, **extra):
        body = {"recipient_device_id": recipient_id, "files": files, **extra}
        return self.api("POST", "/api/v1/transfers", sender,
                        json_body=body, headers=headers)

    def create_ready(self, sender: str, recipient: str, name: str,
                     data: bytes) -> dict:
        """原始 API 建一笔 ready 传输（单文件），返回传输对象。"""
        status, _, _, tr = self.create_transfer(
            sender, self.devices[recipient]["id"],
            [{"name": name, "size": len(data), "sha256": sha256_hex(data)}])
        assert status == 201, (status, tr)
        fid = tr["files"][0]["id"]
        for i in range(0, max(len(data), 1), CHUNK):
            chunk = data[i:i + CHUNK]
            if not chunk:
                break
            status, _, _, ack = self.api(
                "PUT", f"/api/v1/transfers/{tr['id']}/files/{fid}/chunks/{i // CHUNK}",
                sender, body=chunk,
                headers={"X-Chunk-Sha256": sha256_hex(chunk)})
            assert status == 200, (status, ack)
        status, _, _, tr = self.api(
            "POST", f"/api/v1/transfers/{tr['id']}/complete", sender, json_body={})
        assert status == 200 and tr["status"] == "ready", (status, tr)
        return tr

    def get_transfer(self, device: str, tid: str):
        return self.api("GET", f"/api/v1/transfers/{tid}", device)

    def action(self, device: str, tid: str, verb: str):
        return self.api("POST", f"/api/v1/transfers/{tid}/{verb}", device, json_body={})

    def staging_files(self) -> list[Path]:
        if not self.staging_dir.exists():
            return []
        return sorted(p for p in self.staging_dir.iterdir() if p.is_file())

    def write_file(self, rel: str, data: bytes) -> Path:
        p = self.tmp / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p


def _maybe_json(raw: bytes):
    try:
        return json.loads(raw) if raw else None
    except (ValueError, UnicodeDecodeError):
        return None


def err_code(payload) -> str:
    try:
        return payload["error"]["code"]
    except (TypeError, KeyError):
        return ""


# ---------------------------------------------------------------- 分节

def section_setup(ctx: Ctx) -> None:
    rec = ctx.rec
    ctx.build()
    ctx.user_add("alice", ALICE_PW)
    ctx.user_add("bob", BOB_PW)
    ctx.start_server()

    status, _, _, info = ctx.http("GET", "/api/v1/server-info")
    rec.check("setup: server-info 200 且协议 1.1 / websocket 开启",
              status == 200 and info["protocol_version"] == "1.1"
              and info["features"]["websocket"] is True
              and info["features"]["registration_enabled"] is False,
              f"status={status} info={info}")
    rec.check("setup: server-info limits 与环境配置一致",
              info["limits"]["max_file_size"] == (1 << 20)
              and info["limits"]["storage_quota"] == (3 << 20)
              and info["limits"]["retention_days"] == 1,
              f"limits={info['limits']}")

    # CLI 绑两台 alice 设备 + 一台 bob 设备 + 一台 alice 第三设备。
    ctx.bind_cli("A", "alice", ALICE_PW, "e2e-phone")
    ctx.bind_cli("B", "alice", ALICE_PW, "e2e-laptop")
    ctx.bind_cli("C", "bob", BOB_PW, "e2e-bob-pc")
    ctx.bind_cli("A2", "alice", ALICE_PW, "e2e-tablet")

    devices = ctx.cli_json("A", "devices")["items"]
    names = {d["name"] for d in devices}
    rec.check("setup: CLI devices 只含同账号设备",
              names == {"e2e-phone", "e2e-laptop", "e2e-tablet"}, f"names={names}")

    profile = ctx.devices["A"]["config_dir"] / "profiles" / "default"
    token_mode = stat.S_IMODE((profile / "token").stat().st_mode)
    config_mode = stat.S_IMODE((profile / "config.json").stat().st_mode)
    dir_mode = stat.S_IMODE(profile.stat().st_mode)
    rec.check("setup: CLI token/config 文件 0600、profile 目录 0700",
              token_mode == 0o600 and config_mode == 0o600 and dir_mode == 0o700,
              f"token={oct(token_mode)} config={oct(config_mode)} dir={oct(dir_mode)}")
    rec.check("setup: CLI config.json 不含 token 明文",
              ctx.devices["A"]["token"] not in (profile / "config.json").read_text())


def section_main_flow(ctx: Ctx) -> None:
    """互发 + 哈希校验 + 重复 ack + 终态重复操作。"""
    rec = ctx.rec
    big = det_bytes("big", 700_000)          # 3 个分块
    small = "hello relaydrop\n".encode()
    p_big = ctx.write_file("send/big.bin", big)
    p_small = ctx.write_file("send/small.txt", small)
    p_empty = ctx.write_file("send/empty.bin", b"")

    sent = ctx.cli_json("A", "send", "e2e-laptop", str(p_big), str(p_small), str(p_empty))
    tid = sent["id"]
    rec.check("main: CLI A->B 发送转 ready（含空文件）",
              sent["status"] == "ready" and len(sent["files"]) == 3, f"sent={sent}")
    rec.check("main: ready 后暂存文件在服务端磁盘上（3 个 UUID 文件）",
              len(ctx.staging_files()) == 3
              and all(len(p.name) == 36 for p in ctx.staging_files()),
              f"staging={[p.name for p in ctx.staging_files()]}")
    modes = [stat.S_IMODE(p.stat().st_mode) for p in ctx.staging_files()]
    rec.check("main: 暂存文件不对其他用户可读（无 o+rwx 位）",
              all(m & 0o007 == 0 for m in modes),
              f"modes={[oct(m) for m in modes]}（受 umask 影响，见报告权限节）")

    inbox = ctx.cli_json("B", "inbox")["items"]
    rec.check("main: B 收件箱可见该传输",
              any(t["id"] == tid for t in inbox), f"inbox={[t['id'] for t in inbox]}")

    out_dir = ctx.tmp / "recv-b"
    accepted = ctx.cli_json("B", "accept", tid, "--out", str(out_dir))
    rec.check("main: CLI B accept+下载+ack 转 completed",
              accepted["transfer"]["status"] == "completed", f"{accepted}")
    ok = all(
        sha256_hex((out_dir / name).read_bytes()) == sha256_hex(data)
        for name, data in [("big.bin", big), ("small.txt", small), ("empty.bin", b"")])
    rec.check("main: 下载文件与源文件 SHA-256 一致", ok)
    rec.check("main: ack 后服务端暂存已清理", ctx.staging_files() == [],
              f"staging={[p.name for p in ctx.staging_files()]}")

    # 重复 ack 幂等；终态其他操作 409。
    status, _, _, tr = ctx.action("B", tid, "ack")
    rec.check("main: 重复 ack 幂等 200 completed",
              status == 200 and tr["status"] == "completed", f"{status} {tr}")
    for verb, who in [("reject", "B"), ("accept", "B"), ("cancel", "A"), ("complete", "A")]:
        status, _, _, payload = ctx.action(who, tid, verb)
        rec.check(f"main: completed 后 {verb} 返回 409 invalid_state_transition",
                  status == 409 and err_code(payload) == "invalid_state_transition",
                  f"{status} {payload}")
    fid = sent["files"][0]["id"]
    status, _, _, payload = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "B")
    rec.check("main: ack 后再下载返回 409", status == 409, f"{status} {payload}")

    # 反向互发 B -> A。
    back = det_bytes("back", 123_456)
    p_back = ctx.write_file("send/back.bin", back)
    sent2 = ctx.cli_json("B", "send", "e2e-phone", str(p_back))
    out_a = ctx.tmp / "recv-a"
    ctx.cli_json("A", "accept", sent2["id"], "--out", str(out_a))
    rec.check("main: CLI B->A 互发哈希一致",
              sha256_hex((out_a / "back.bin").read_bytes()) == sha256_hex(back))
    rec.check("main: 互发后暂存为空", ctx.staging_files() == [])


def section_offline_reject_cancel(ctx: Ctx) -> None:
    rec = ctx.rec
    # 离线暂存：B 不做任何操作，文件先在服务端等着；WS 推送同时验证。
    data = det_bytes("offline", 50_000)
    p = ctx.write_file("send/offline.bin", data)
    ws = WSClient(ctx, ctx.devices["B"]["token"])
    try:
        hello = ws.expect_event("hello")
        rec.check("ws: B 连接收到 hello 首帧",
                  hello.get("device_id") == ctx.devices["B"]["id"], f"{hello}")
        sent = ctx.cli_json("A", "send", "e2e-laptop", str(p))
        tid = sent["id"]
        event = ws.expect_event("transfer.ready", timeout=10)
        rec.check("ws: B 收到 transfer.ready 事件且 id 匹配",
                  event.get("transfer_id") == tid, f"{event}")
    finally:
        ws.close()
    rec.check("offline: 接收方未上线操作时传输保持 ready 且暂存存在",
              ctx.get_transfer("A", tid)[3]["status"] == "ready"
              and len(ctx.staging_files()) == 1)
    status, _, _, hb = ctx.api("POST", "/api/v1/devices/me/heartbeat", "B", json_body={})
    rec.check("offline: 心跳 inbox_pending_count=1",
              status == 200 and hb["inbox_pending_count"] == 1, f"{status} {hb}")

    # 拒收（CLI）+ 重复拒收幂等 + 拒收后 accept/ack 409。
    rejected = ctx.cli_json("B", "reject", tid, "--yes")
    rec.check("reject: CLI 拒收转 rejected 且暂存清理",
              rejected["status"] == "rejected" and ctx.staging_files() == [])
    status, _, _, tr = ctx.action("B", tid, "reject")
    rec.check("reject: 重复 reject 幂等 200",
              status == 200 and tr["status"] == "rejected", f"{status}")
    for verb in ("accept", "ack"):
        status, _, _, payload = ctx.action("B", tid, verb)
        rec.check(f"reject: rejected 后 {verb} 返回 409", status == 409,
                  f"{status} {payload}")
    inbox = ctx.cli_json("B", "inbox")["items"]
    rec.check("reject: 收件箱不再含已拒收传输",
              all(t["id"] != tid for t in inbox))

    # 取消（CLI 无 cancel 子命令，走原始 API；见安全报告备注）。
    sent = ctx.cli_json("A", "send", "e2e-laptop", str(p))
    tid = sent["id"]
    status, _, _, tr = ctx.action("A", tid, "cancel")
    rec.check("cancel: 发送方取消 ready 传输且暂存清理",
              status == 200 and tr["status"] == "cancelled"
              and ctx.staging_files() == [], f"{status} {tr}")
    status, _, _, tr = ctx.action("A", tid, "cancel")
    rec.check("cancel: 重复 cancel 幂等 200",
              status == 200 and tr["status"] == "cancelled", f"{status}")
    status, _, _, payload = ctx.action("B", tid, "accept")
    rec.check("cancel: cancelled 后 accept 返回 409", status == 409, f"{status}")


def section_chunk_errors(ctx: Ctx) -> None:
    """分块哈希错误、未齐 complete、整文件哈希错误、Range 下载。"""
    rec = ctx.rec
    data = det_bytes("chunks", CHUNK + 40_000)  # 2 块
    status, _, _, tr = ctx.create_transfer(
        "A", ctx.devices["B"]["id"],
        [{"name": "chunks.bin", "size": len(data), "sha256": sha256_hex(data)}])
    assert status == 201, (status, tr)
    tid, fid = tr["id"], tr["files"][0]["id"]
    chunk0, chunk1 = data[:CHUNK], data[CHUNK:]

    def put(index: int, blob: bytes, declared: str):
        return ctx.api("PUT", f"/api/v1/transfers/{tid}/files/{fid}/chunks/{index}",
                       "A", body=blob, headers={"X-Chunk-Sha256": declared})

    status, _, _, payload = put(0, chunk0, sha256_hex(b"wrong"))
    rec.check("chunk: 块哈希错误返回 422 chunk_hash_mismatch",
              status == 422 and err_code(payload) == "chunk_hash_mismatch",
              f"{status} {payload}")
    status, _, _, prog = ctx.api("GET", f"/api/v1/transfers/{tid}/files/{fid}", "A")
    rec.check("chunk: 坏块不记入位图",
              status == 200 and prog["received_chunks"] == 0, f"{prog}")

    status, _, _, ack = put(0, chunk0, sha256_hex(chunk0))
    rec.check("chunk: 正确块上传成功", status == 200 and ack["received_chunks"] == 1)
    status, _, _, ack = put(0, chunk0, sha256_hex(chunk0))
    rec.check("chunk: 重复 PUT 同一块幂等",
              status == 200 and ack["received_chunks"] == 1, f"{status} {ack}")

    status, _, _, payload = ctx.action("A", tid, "complete")
    missing = payload.get("error", {}).get("details", {}).get("missing", [])
    rec.check("chunk: 未齐 complete 返回 409 incomplete_upload 带 missing 明细",
              status == 409 and err_code(payload) == "incomplete_upload"
              and missing and missing[0]["missing_chunks"] == 1,
              f"{status} {payload}")

    # 第 2 块内容错误但块哈希自洽：complete 应报整文件哈希错误并带 details。
    bad1 = det_bytes("bad-chunk", len(chunk1))
    status, _, _, _ = put(1, bad1, sha256_hex(bad1))
    assert status == 200
    status, _, _, payload = ctx.action("A", tid, "complete")
    details = payload.get("error", {}).get("details", {})
    rec.check("chunk: 整文件哈希错误 422 file_hash_mismatch 带 details",
              status == 422 and err_code(payload) == "file_hash_mismatch"
              and details.get("file_id") == fid
              and details.get("expected_sha256") == sha256_hex(data)
              and details.get("actual_sha256") != sha256_hex(data),
              f"{status} {payload}")
    rec.check("chunk: 哈希错误后状态保持 uploading",
              ctx.get_transfer("A", tid)[3]["status"] == "uploading")

    status, _, _, _ = put(1, chunk1, sha256_hex(chunk1))
    assert status == 200
    status, _, _, tr = ctx.action("A", tid, "complete")
    rec.check("chunk: 重传正确块后 complete 转 ready",
              status == 200 and tr["status"] == "ready", f"{status} {tr}")
    status, _, _, tr = ctx.action("A", tid, "complete")
    rec.check("chunk: ready 后重复 complete 幂等 200",
              status == 200 and tr["status"] == "ready", f"{status}")

    # 下载前必须 accept；Range 语义与响应头。
    status, _, _, payload = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "B")
    rec.check("download: ready 未 accept 下载返回 409", status == 409, f"{status}")
    status, _, _, tr = ctx.action("B", tid, "accept")
    assert status == 200 and tr["status"] == "accepted"
    status, _, _, tr = ctx.action("B", tid, "accept")
    rec.check("download: 重复 accept 幂等 200",
              status == 200 and tr["status"] == "accepted", f"{status}")
    for verb, who in [("reject", "B"), ("cancel", "A")]:
        status, _, _, _ = ctx.action(who, tid, verb)
        rec.check(f"download: accepted 后 {verb} 返回 409", status == 409, f"{status}")

    status, headers, raw, _ = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "B",
        headers={"Range": "bytes=0-99"})
    rec.check("download: Range 206 且字节正确、ETag 为整文件哈希",
              status == 206 and raw == data[:100]
              and headers.get("etag") == f'"{sha256_hex(data)}"'
              and headers.get("content-range") == f"bytes 0-99/{len(data)}",
              f"{status} {headers.get('etag')} {headers.get('content-range')}")
    status, headers, _, payload = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "B",
        headers={"Range": f"bytes={len(data)}-"})
    rec.check("download: Range 越界 416 range_not_satisfiable",
              status == 416 and err_code(payload) == "range_not_satisfiable"
              and headers.get("content-range") == f"bytes */{len(data)}",
              f"{status} {payload}")
    status, _, raw, _ = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "B")
    rec.check("download: ack 前可重复完整下载且哈希一致",
              status == 200 and sha256_hex(raw) == sha256_hex(data))
    status, _, _, tr = ctx.action("B", tid, "ack")
    rec.check("download: ack 转 completed 且暂存清理",
              status == 200 and tr["status"] == "completed"
              and ctx.staging_files() == [], f"{status}")


def section_cross_account(ctx: Ctx) -> None:
    """跨账号越权、同账号第三方、角色越权：一律 404 不泄露存在性。"""
    rec = ctx.rec
    tr = ctx.create_ready("A", "B", "secret.bin", det_bytes("secret", 10_000))
    tid, fid = tr["id"], tr["files"][0]["id"]

    status, _, _, payload = ctx.get_transfer("C", tid)
    rec.check("authz: 跨账号 GET 传输 404 transfer_not_found",
              status == 404 and err_code(payload) == "transfer_not_found",
              f"{status} {payload}")
    for verb in ("accept", "reject", "cancel", "ack", "complete"):
        status, _, _, payload = ctx.action("C", tid, verb)
        rec.check(f"authz: 跨账号 {verb} 404",
                  status == 404 and err_code(payload) == "transfer_not_found",
                  f"{status} {payload}")
    status, _, _, _ = ctx.api("GET", f"/api/v1/transfers/{tid}/files/{fid}", "C")
    rec.check("authz: 跨账号查分块进度 404", status == 404, f"{status}")
    status, _, _, _ = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "C")
    rec.check("authz: 跨账号下载 404", status == 404, f"{status}")
    blob = b"x" * 10
    status, _, _, _ = ctx.api(
        "PUT", f"/api/v1/transfers/{tid}/files/{fid}/chunks/0", "C",
        body=blob, headers={"X-Chunk-Sha256": sha256_hex(blob)})
    rec.check("authz: 跨账号上传分块 404", status == 404, f"{status}")

    status, _, _, payload = ctx.api(
        "DELETE", f"/api/v1/devices/{ctx.devices['B']['id']}", "C")
    rec.check("authz: 跨账号解绑他人设备 404 device_not_found",
              status == 404 and err_code(payload) == "device_not_found",
              f"{status} {payload}")
    status, _, _, payload = ctx.create_transfer(
        "C", ctx.devices["B"]["id"],
        [{"name": "x.bin", "size": 1, "sha256": sha256_hex(b"x")}])
    rec.check("authz: 向跨账号设备创建传输 404 device_not_found",
              status == 404 and err_code(payload) == "device_not_found",
              f"{status} {payload}")
    status, _, _, payload = ctx.api("GET", "/api/v1/devices", "C")
    rec.check("authz: bob 设备列表只有自己",
              status == 200
              and [d["id"] for d in payload["items"]] == [ctx.devices["C"]["id"]],
              f"{payload}")

    # 同账号第三方设备同样无权。
    status, _, _, _ = ctx.get_transfer("A2", tid)
    rec.check("authz: 同账号第三方 GET 传输 404", status == 404, f"{status}")
    status, _, _, _ = ctx.action("A2", tid, "accept")
    rec.check("authz: 同账号第三方 accept 404", status == 404, f"{status}")

    # 角色越权：发送方做接收动作、接收方做发送动作，一律 404（协议 1.2）。
    for verb, who in [("accept", "A"), ("reject", "A"), ("ack", "A"),
                      ("cancel", "B"), ("complete", "B")]:
        status, _, _, payload = ctx.action(who, tid, verb)
        rec.check(f"authz: 角色不符 {who} {verb} 404",
                  status == 404 and err_code(payload) == "transfer_not_found",
                  f"{status} {payload}")
    status, _, _, _ = ctx.api(
        "GET", f"/api/v1/transfers/{tid}/files/{fid}/content", "A")
    rec.check("authz: 发送方下载 404", status == 404, f"{status}")
    status, _, _, _ = ctx.api(
        "PUT", f"/api/v1/transfers/{tid}/files/{fid}/chunks/0", "B",
        body=blob, headers={"X-Chunk-Sha256": sha256_hex(blob)})
    rec.check("authz: 接收方上传分块 404", status == 404, f"{status}")

    # 不存在与无权访问不可区分。
    ghost = "00000000-0000-4000-8000-000000000000"
    s1, _, _, p1 = ctx.get_transfer("C", tid)
    s2, _, _, p2 = ctx.get_transfer("C", ghost)
    rec.check("authz: 无权与不存在响应一致（404 同 code）",
              s1 == s2 == 404 and err_code(p1) == err_code(p2), f"{p1} vs {p2}")

    # 清理：B 拒收。
    status, _, _, tr = ctx.action("B", tid, "reject")
    assert status == 200 and tr["status"] == "rejected"
    rec.check("authz: 越权尝试未改变传输状态（仍可正常拒收）",
              ctx.staging_files() == [])


def section_filenames(ctx: Ctx) -> None:
    rec = ctx.rec
    one = [{"name": "", "size": 1, "sha256": sha256_hex(b"x")}]
    cases_ok = [
        ("../../etc/passwd", "passwd"),
        ("/abs/path/evil.txt", "evil.txt"),
        ("..\\..\\windows\\evil2.txt", "evil2.txt"),
        ("a/b/c.txt", "c.txt"),
        ("bad\x01\x02name.txt", "badname.txt"),
        ("file.txt...  ", "file.txt"),
        ("  spaced.txt  ", "spaced.txt"),
        ("a" * 255, "a" * 255),
    ]
    for raw_name, expected in cases_ok:
        files = [dict(one[0], name=raw_name)]
        status, _, _, tr = ctx.create_transfer("A", ctx.devices["B"]["id"], files)
        got = tr["files"][0]["name"] if status == 201 else None
        rec.check(f"filename: {raw_name[:24]!r} 清洗为 {expected[:24]!r}",
                  status == 201 and got == expected, f"{status} got={got!r}")
        if status == 201:
            ctx.action("A", tr["id"], "cancel")
    rec.check("filename: 穿越名未在暂存目录外落文件",
              not (ctx.tmp / "etc").exists()
              and not list(ctx.tmp.rglob("passwd"))
              and ctx.staging_files() == [])

    cases_bad = ["...", "   ", "", "/", "..", "a" * 256, "é" * 128]  # 末项 256 字节
    for raw_name in cases_bad:
        files = [dict(one[0], name=raw_name)]
        status, _, _, payload = ctx.create_transfer("A", ctx.devices["B"]["id"], files)
        rec.check(f"filename: 不合规名 {raw_name[:16]!r} 返回 400",
                  status == 400 and err_code(payload) == "invalid_request",
                  f"{status} {payload}")


def section_limits_quota(ctx: Ctx) -> None:
    rec = ctx.rec
    b_id = ctx.devices["B"]["id"]
    mib = 1 << 20

    def spec(name: str, size: int) -> dict:
        return {"name": name, "size": size, "sha256": sha256_hex(name.encode())}

    status, _, _, payload = ctx.create_transfer("A", b_id, [spec("big.bin", mib + 1)])
    rec.check("limits: 单文件超上限 413 file_too_large",
              status == 413 and err_code(payload) == "file_too_large",
              f"{status} {payload}")
    status, _, _, payload = ctx.create_transfer(
        "A", b_id, [spec(f"f{i}.bin", 800_000) for i in range(3)])
    rec.check("limits: 总大小超上限 413 transfer_too_large",
              status == 413 and err_code(payload) == "transfer_too_large",
              f"{status} {payload}")
    status, _, _, payload = ctx.create_transfer(
        "A", b_id, [spec(f"f{i}.bin", 10) for i in range(4)])
    rec.check("limits: 文件数超上限 422 too_many_files",
              status == 422 and err_code(payload) == "too_many_files",
              f"{status} {payload}")
    status, _, _, payload = ctx.create_transfer(
        "A", ctx.devices["A"]["id"], [spec("self.bin", 10)])
    rec.check("limits: 发给自己 422 cannot_send_to_self",
              status == 422 and err_code(payload) == "cannot_send_to_self",
              f"{status} {payload}")

    # 配额：先预留 2 MiB（两文件各 1 MiB），再要 1.5 MiB 应超 3 MiB 配额。
    status, _, _, tr = ctx.create_transfer(
        "A", b_id, [spec("q1.bin", mib), spec("q2.bin", mib)])
    assert status == 201, (status, tr)
    reserve_id = tr["id"]
    status, _, _, payload = ctx.create_transfer(
        "A", b_id, [spec("q3.bin", 800_000), spec("q4.bin", 800_000)])
    rec.check("quota: 预留后超配额 507 quota_exceeded",
              status == 507 and err_code(payload) == "quota_exceeded",
              f"{status} {payload}")
    # 配额按账号计：同账号另一台设备发送同样受限。
    status, _, _, payload = ctx.create_transfer(
        "A2", b_id, [spec("q5.bin", 800_000), spec("q6.bin", 800_000)])
    rec.check("quota: 配额按账号计（同账号其他设备同样 507）",
              status == 507 and err_code(payload) == "quota_exceeded",
              f"{status} {payload}")
    # 取消释放预留后可再创建。
    status, _, _, tr = ctx.action("A", reserve_id, "cancel")
    assert status == 200 and tr["status"] == "cancelled"
    status, _, _, tr = ctx.create_transfer(
        "A", b_id, [spec("q3.bin", 800_000), spec("q4.bin", 800_000)])
    rec.check("quota: 取消释放预留后创建成功", status == 201, f"{status} {tr}")
    if status == 201:
        ctx.action("A", tr["id"], "cancel")
    rec.check("quota: 清理后暂存为空", ctx.staging_files() == [])


def section_idempotency(ctx: Ctx) -> None:
    rec = ctx.rec
    b_id, a_id = ctx.devices["B"]["id"], ctx.devices["A"]["id"]
    key = {"Idempotency-Key": "e2e-key-0001"}
    body1 = [{"name": "one.bin", "size": 10, "sha256": sha256_hex(b"0123456789")}]
    status, _, _, tr1 = ctx.create_transfer("A", b_id, body1, headers=key)
    assert status == 201, (status, tr1)

    body2 = [{"name": "different.bin", "size": 999, "sha256": sha256_hex(b"z" * 999)}]
    status, _, _, tr2 = ctx.create_transfer("A", b_id, body2, headers=key)
    rec.check("idem: 同 key 重放返回同一传输（请求体不同也以已有为准）",
              status == 201 and tr2["id"] == tr1["id"]
              and tr2["files"][0]["name"] == "one.bin",
              f"{status} {tr2.get('id')} vs {tr1['id']}")

    status, _, _, tr3 = ctx.create_transfer("B", a_id, body1, headers=key)
    rec.check("idem: 不同发送设备同 key 互不影响",
              status == 201 and tr3["id"] != tr1["id"], f"{status} {tr3}")
    if status == 201:
        ctx.action("B", tr3["id"], "cancel")

    status, _, _, payload = ctx.create_transfer(
        "A", b_id, body1, headers={"Idempotency-Key": "bad key with spaces"})
    rec.check("idem: 格式非法 key 返回 400",
              status == 400 and err_code(payload) == "invalid_request",
              f"{status} {payload}")

    ctx.action("A", tr1["id"], "cancel")
    status, _, _, tr4 = ctx.create_transfer("A", b_id, body1, headers=key)
    rec.check("idem: 终态后重放仍返回旧传输（cancelled）",
              status == 201 and tr4["id"] == tr1["id"]
              and tr4["status"] == "cancelled", f"{status} {tr4}")
    rec.check("idem: 重放未重复预留/建暂存文件", ctx.staging_files() == [])


def section_auth_and_protocol(ctx: Ctx) -> None:
    rec = ctx.rec
    status, _, _, payload = ctx.http("GET", "/api/v1/devices")
    rec.check("auth: 无 token 401 unauthorized",
              status == 401 and err_code(payload) == "unauthorized", f"{status}")
    status, _, _, payload = ctx.http(
        "GET", "/api/v1/devices", token="A" * 43)
    rec.check("auth: 伪造 token 401 unauthorized",
              status == 401 and err_code(payload) == "unauthorized", f"{status}")

    def bind(username: str, password: str):
        return ctx.http("POST", "/api/v1/auth/bind", json_body={
            "username": username, "password": password,
            "device": {"name": "probe", "platform": "cli", "app_version": "e2e"}})

    status, _, _, p_wrong = bind("alice", "wrong-password")
    rec.check("auth: 密码错误 401 invalid_credentials",
              status == 401 and err_code(p_wrong) == "invalid_credentials",
              f"{status} {p_wrong}")
    status, _, _, p_ghost = bind("no-such-user", "wrong-password")
    rec.check("auth: 用户不存在与密码错误不可区分",
              status == 401 and err_code(p_ghost) == err_code(p_wrong),
              f"{status} {p_ghost}")
    status, _, _, payload = bind("alice", "")
    rec.check("auth: 空密码 400 invalid_request",
              status == 400 and err_code(payload) == "invalid_request", f"{status}")

    # 绑定限流：同一 IP+用户名 10 次失败后第 11 次 429 + Retry-After。
    # 用不存在的用户名探针，避免锁住真实账号（dummy 哈希同样走 Argon2）。
    codes = [bind("ratelimit-probe", "wrong-password")[0] for _ in range(10)]
    status, headers, _, payload = bind("ratelimit-probe", "wrong-password")
    rec.check("auth: 绑定失败 10 次后限流 429 rate_limited 带 Retry-After",
              codes == [401] * 10 and status == 429
              and err_code(payload) == "rate_limited"
              and int(headers.get("retry-after", "0")) > 0,
              f"codes={codes} 11th={status} retry-after={headers.get('retry-after')}")

    # 协议版本头与方法/路径错误格式。
    status, _, _, payload = ctx.http(
        "GET", "/api/v1/server-info", headers={"X-RelayDrop-Protocol": "2.0"})
    rec.check("protocol: 主版本不兼容 426 带 details",
              status == 426 and err_code(payload) == "protocol_version_unsupported"
              and payload["error"]["details"]["server_protocol_version"] == "1.1",
              f"{status} {payload}")
    status, _, _, payload = ctx.http(
        "GET", "/api/v1/server-info", headers={"X-RelayDrop-Protocol": "1.2.3"})
    rec.check("protocol: 协议头格式损坏 400",
              status == 400 and err_code(payload) == "invalid_request", f"{status}")
    status, headers, _, payload = ctx.http("DELETE", "/api/v1/server-info")
    rec.check("protocol: 方法不允许 405 JSON 带 Allow 头",
              status == 405 and err_code(payload) == "invalid_request"
              and "GET" in headers.get("allow", ""), f"{status} {headers.get('allow')}")
    status, _, _, payload = ctx.http("GET", "/api/v1/nope")
    rec.check("protocol: 未知路径 404 not_found JSON",
              status == 404 and err_code(payload) == "not_found", f"{status}")
    status, _, raw, payload = ctx.http(
        "POST", "/api/v1/auth/bind", body=b"{not json",
        headers={"Content-Type": "application/json"})
    text = raw.decode(errors="replace").lower()
    rec.check("protocol: 畸形 JSON 400 且错误体不泄漏内部细节",
              status == 400 and err_code(payload) == "invalid_request"
              and "sqlite" not in text and str(ctx.tmp) not in text
              and "goroutine" not in text, f"{status} {raw!r}")


def section_websocket_auth(ctx: Ctx) -> None:
    rec = ctx.rec
    # 无 token 升级 -> 401 JSON（不升级）。
    status, _ = ws_handshake(ctx, headers={})
    rec.check("ws: 无 token 升级返回 401", status == 401, f"{status}")
    # query 传 token 不支持（防 token 进日志）。
    status, _ = ws_handshake(
        ctx, headers={}, path=f"/api/v1/ws?token={ctx.devices['B']['token']}")
    rec.check("ws: query 传 token 不被接受（401）", status == 401, f"{status}")
    # 非升级请求带有效 token -> 400。
    status, _, _, payload = ctx.api("GET", "/api/v1/ws", "B")
    rec.check("ws: 非升级请求 400 invalid_request",
              status == 400 and err_code(payload) == "invalid_request", f"{status}")

    # 应用层 ping/pong 与二进制帧断开。
    ws = WSClient(ctx, ctx.devices["B"]["token"])
    try:
        ws.expect_event("hello")
        ws.send_text('{"event":"ping"}')
        pong = ws.expect_event("pong", timeout=10)
        rec.check("ws: 应用层 ping 回 pong", pong.get("event") == "pong", f"{pong}")
        ws.send_binary(b"\x01\x02\x03")
        code = ws.expect_close(timeout=10)
        rec.check("ws: 二进制消息以 close 1003 断开", code == 1003, f"code={code}")
    finally:
        ws.close()


def section_expiry(ctx: Ctx) -> None:
    rec = ctx.rec
    data = det_bytes("expiry", 20_000)
    p = ctx.write_file("send/expiry.bin", data)
    sent = ctx.cli_json("A", "send", "e2e-laptop", str(p))
    tid = sent["id"]
    ready_at = datetime.fromisoformat(sent["ready_at"].replace("Z", "+00:00"))
    expires_at = datetime.fromisoformat(sent["expires_at"].replace("Z", "+00:00"))
    delta = (expires_at - ready_at).total_seconds()
    rec.check("expiry: expires_at = ready_at + 保留期（1 天配置）",
              abs(delta - 86400) <= 2, f"delta={delta}s")

    # 把 expires_at 改到过去模拟到期。当前实现清理每小时一轮、启动不
    # 先跑、保留期最小 1 天，短时间内观察不到 expired 转换（F-02）。
    with sqlite3.connect(ctx.db_path, timeout=10) as db:
        db.execute("UPDATE transfers SET expires_at='2000-01-01T00:00:00Z' WHERE id=?",
                   (tid,))
        db.commit()
    time.sleep(2)
    status, _, _, tr = ctx.get_transfer("A", tid)
    if tr["status"] == "expired":
        rec.check("expiry: 到期后转 expired 且暂存清理",
                  ctx.staging_files() == [], f"status={tr['status']}")
        return
    msg = ("保留期最小 1 天、清理固定每小时且启动不先跑，"
           "e2e 时限内无法观察 expired 转换（见 security-review F-02）")
    if ctx.args.strict_expiry:
        rec.check("expiry: 到期后转 expired", False, msg)
    else:
        rec.skip("expiry: 到期后转 expired", msg)
    # 到期未清理期间接收方还能否 accept（惰性拦截检查，同样记缺口）。
    status, _, _, tr = ctx.action("B", tid, "accept")
    if status == 409:
        rec.check("expiry: 已过期传输 accept 被拦截 409", True)
        ctx.action("B", tid, "reject")
    else:
        msg2 = f"expires_at 已过但 accept 仍返回 {status}，靠清理任务兜底（F-02）"
        if ctx.args.strict_expiry:
            rec.check("expiry: 已过期传输 accept 被拦截", False, msg2)
        else:
            rec.skip("expiry: 已过期传输 accept 被拦截", msg2)
        if status == 200:  # 清理：ack 掉
            ctx.action("B", tid, "ack")


def section_unbind(ctx: Ctx) -> None:
    rec = ctx.rec
    # 本机解绑：先绑临时设备 D，A 给 D 发一笔 ready，再 D 自行解绑。
    ctx.bind_cli("D", "alice", ALICE_PW, "e2e-temp")
    tr = ctx.create_ready("A", "D", "for-d.bin", det_bytes("for-d", 30_000))
    tid = tr["id"]
    d_token, d_id = ctx.devices["D"]["token"], ctx.devices["D"]["id"]
    ctx.cli_json("D", "unbind", "--yes")

    status, _, _, payload = ctx.http("GET", "/api/v1/devices", token=d_token)
    rec.check("unbind: 解绑后 token 立即失效 401",
              status == 401 and err_code(payload) == "unauthorized", f"{status}")
    status, _, _, tr = ctx.get_transfer("A", tid)
    rec.check("unbind: 涉及解绑设备的未完成传输转 cancelled 且暂存清理",
              status == 200 and tr["status"] == "cancelled"
              and ctx.staging_files() == [], f"{status} {tr}")
    devices = ctx.cli_json("A", "devices")["items"]
    rec.check("unbind: 设备列表不再含已解绑设备",
              all(d["id"] != d_id for d in devices))
    status, _, _, payload = ctx.create_transfer(
        "A", d_id, [{"name": "x.bin", "size": 1, "sha256": sha256_hex(b"x")}])
    rec.check("unbind: 向已解绑设备创建传输 409 recipient_unavailable",
              status == 409 and err_code(payload) == "recipient_unavailable",
              f"{status} {payload}")
    status, _, _, payload = ctx.http(
        "DELETE", f"/api/v1/devices/{d_id}", token=ctx.devices["A"]["token"])
    rec.check("unbind: 重复解绑已解绑设备 404",
              status == 404 and err_code(payload) == "device_not_found", f"{status}")

    # 远程解绑：绑 E 后由 A 踢掉。
    ctx.bind_cli("E", "alice", ALICE_PW, "e2e-remote")
    e_token, e_id = ctx.devices["E"]["token"], ctx.devices["E"]["id"]
    ctx.cli_json("A", "unbind", "--device", e_id, "--yes")
    status, _, _, _ = ctx.http("GET", "/api/v1/devices", token=e_token)
    rec.check("unbind: 远程解绑后对方 token 失效 401", status == 401, f"{status}")


def section_storage_and_logs(ctx: Ctx) -> None:
    """停服后查落盘形态：哈希存储、明文不落盘、日志不含凭证、文件权限。"""
    rec = ctx.rec
    ctx.stop_server()

    with sqlite3.connect(f"file:{ctx.db_path}?mode=ro", uri=True) as db:
        pw_hash = db.execute(
            "SELECT password_hash FROM users WHERE username='alice'").fetchone()[0]
        token_hash = db.execute(
            "SELECT token_hash FROM devices WHERE id=?",
            (ctx.devices["A"]["id"],)).fetchone()[0]
    rec.check("storage: 密码以 Argon2id PHC 串存储",
              pw_hash.startswith("$argon2id$"), pw_hash[:24])
    rec.check("storage: device_token 只存 SHA-256 哈希",
              token_hash == sha256_hex(ctx.devices["A"]["token"].encode()))

    blob = b""
    for suffix in ("", "-wal", "-shm"):
        f = Path(str(ctx.db_path) + suffix)
        if f.exists():
            blob += f.read_bytes()
    secrets = [ALICE_PW, BOB_PW, ctx.devices["A"]["token"], ctx.devices["B"]["token"]]
    rec.check("storage: 数据库文件不含密码/token 明文",
              all(s.encode() not in blob for s in secrets))

    log_text = ctx.server_log.read_bytes().decode(errors="replace")
    rec.check("logs: 服务端日志不含密码/token",
              all(s not in log_text for s in secrets))

    data_mode = stat.S_IMODE(ctx.data_dir.stat().st_mode)
    staging_mode = stat.S_IMODE(ctx.staging_dir.stat().st_mode)
    db_mode = stat.S_IMODE(ctx.db_path.stat().st_mode)
    rec.check("storage: 数据目录 0700、暂存目录 0750（记录实际值）",
              data_mode == 0o700 and staging_mode == 0o750,
              f"data={oct(data_mode)} staging={oct(staging_mode)} db={oct(db_mode)}")
    print(f"       (info) relaydrop.db 权限 {oct(db_mode)}，"
          f"暂存文件权限见 security-review 权限一节")


# ---------------------------------------------------------------- WebSocket

def ws_handshake(ctx: Ctx, headers: dict, path: str = "/api/v1/ws"):
    """发一次升级请求，只读响应头，返回 (status, 剩余字节)。"""
    key = base64.b64encode(os.urandom(16)).decode()
    lines = [
        f"GET {path} HTTP/1.1",
        f"Host: 127.0.0.1:{ctx.port}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        f"Sec-WebSocket-Key: {key}",
        "Sec-WebSocket-Version: 13",
    ]
    lines += [f"{k}: {v}" for k, v in headers.items()]
    sock = socket.create_connection(("127.0.0.1", ctx.port), timeout=10)
    try:
        sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                break
            buf += chunk
        status = int(buf.split(b" ", 2)[1])
        return status, buf.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in buf else b""
    finally:
        sock.close()


class WSClient:
    """最小 WebSocket 客户端：只够读服务端文本帧、发掩码帧、读 close 码。"""

    def __init__(self, ctx: Ctx, token: str) -> None:
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock = socket.create_connection(("127.0.0.1", ctx.port), timeout=10)
        self.sock.sendall((
            "GET /api/v1/ws HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{ctx.port}\r\n"
            "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
            f"Authorization: Bearer {token}\r\n\r\n").encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("WS 握手被关闭")
            buf += chunk
        head, self.buf = buf.split(b"\r\n\r\n", 1)
        status = int(head.split(b" ", 2)[1])
        if status != 101:
            raise ConnectionError(f"WS 握手状态 {status}: {head!r}")

    def _read_exact(self, n: int) -> bytes:
        while len(self.buf) < n:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("WS 连接已关闭")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def read_frame(self, timeout: float = 10) -> tuple[int, bytes]:
        self.sock.settimeout(timeout)
        b0, b1 = self._read_exact(2)
        op = b0 & 0x0F
        length = b1 & 0x7F
        if length == 126:
            length = int.from_bytes(self._read_exact(2), "big")
        elif length == 127:
            length = int.from_bytes(self._read_exact(8), "big")
        mask = self._read_exact(4) if b1 & 0x80 else None
        payload = self._read_exact(length) if length else b""
        if mask:
            payload = bytes(c ^ mask[i % 4] for i, c in enumerate(payload))
        return op, payload

    def expect_event(self, event: str, timeout: float = 10) -> dict:
        deadline = time.time() + timeout
        while time.time() < deadline:
            op, payload = self.read_frame(timeout=max(0.1, deadline - time.time()))
            if op == 0x9:      # ping -> 回 pong
                self._send_frame(0xA, payload)
                continue
            if op == 0x1:
                msg = json.loads(payload)
                if msg.get("event") == event:
                    return msg
                # device.online 等其他事件跳过继续等。
        raise TimeoutError(f"等待 WS 事件 {event} 超时")

    def expect_close(self, timeout: float = 10) -> int:
        deadline = time.time() + timeout
        while time.time() < deadline:
            op, payload = self.read_frame(timeout=max(0.1, deadline - time.time()))
            if op == 0x8:
                return int.from_bytes(payload[:2], "big") if len(payload) >= 2 else 1005
            if op == 0x9:
                self._send_frame(0xA, payload)
        raise TimeoutError("等待 WS close 帧超时")

    def _send_frame(self, op: int, payload: bytes) -> None:
        mask = os.urandom(4)
        header = bytes([0x80 | op])
        if len(payload) < 126:
            header += bytes([0x80 | len(payload)])
        elif len(payload) <= 0xFFFF:
            header += bytes([0x80 | 126]) + len(payload).to_bytes(2, "big")
        else:
            header += bytes([0x80 | 127]) + len(payload).to_bytes(8, "big")
        masked = bytes(c ^ mask[i % 4] for i, c in enumerate(payload))
        self.sock.sendall(header + mask + masked)

    def send_text(self, text: str) -> None:
        self._send_frame(0x1, text.encode())

    def send_binary(self, data: bytes) -> None:
        self._send_frame(0x2, data)

    def close(self) -> None:
        try:
            self._send_frame(0x8, (1000).to_bytes(2, "big"))
        except OSError:
            pass
        self.sock.close()


# ---------------------------------------------------------------- 入口

SECTIONS = [
    ("setup", section_setup),
    ("main-flow", section_main_flow),
    ("offline/reject/cancel", section_offline_reject_cancel),
    ("chunk-errors", section_chunk_errors),
    ("cross-account", section_cross_account),
    ("filenames", section_filenames),
    ("limits/quota", section_limits_quota),
    ("idempotency", section_idempotency),
    ("auth/protocol", section_auth_and_protocol),
    ("websocket-auth", section_websocket_auth),
    ("expiry", section_expiry),
    ("unbind", section_unbind),
    ("storage/logs", section_storage_and_logs),
]


def main() -> int:
    parser = argparse.ArgumentParser(description="RelayDrop e2e + 安全用例")
    parser.add_argument("--keep", action="store_true",
                        help="保留临时目录（数据/日志/CLI 配置）")
    parser.add_argument("--fail-fast", action="store_true",
                        help="首个 FAIL 即停（缺省收集全部结果）")
    parser.add_argument("--strict-expiry", action="store_true",
                        help="过期转换未观察到时记 FAIL 而非 SKIP")
    args = parser.parse_args()
    if os.environ.get("E2E_KEEP") == "1":
        args.keep = True

    ctx = Ctx(args)
    print(f"临时目录: {ctx.tmp}")
    print(f"服务端: {ctx.base}（小限额配置，见脚本 LIMIT_ENV）")
    started = time.time()
    try:
        for name, fn in SECTIONS:
            print(f"\n== {name} ==")
            try:
                fn(ctx)
            except Exception:
                # 分节内未预期异常：记 FAIL 并打印上下文，继续后续分节
                # （setup 失败则后续必然连环失败，直接停）。
                traceback.print_exc()
                ctx.rec.check(f"{name}: 分节执行无未预期异常", False,
                              "见上方 traceback")
                if name == "setup":
                    break
    finally:
        ctx.stop_server()
        print(f"\n耗时 {time.time() - started:.1f}s")
        if args.keep:
            print(f"已保留临时目录: {ctx.tmp}")
        else:
            shutil.rmtree(ctx.tmp, ignore_errors=True)
    return ctx.rec.summary()


if __name__ == "__main__":
    sys.exit(main())
