# RelayDrop 服务器运维手册

这份手册写给已经把 RelayDrop 服务端跑起来的人：日常怎么看它活着没、
出问题怎么查、备份升级怎么做。第一次部署请先看 [deploy.md](deploy.md)，
常见问题速查见 [faq.md](faq.md)。

本文以最常见的自托管形态为例：**单二进制 + systemd + Tailscale**，
服务器有公网 IP 但没域名，服务端只监听 Tailscale 地址
`100.x.y.z:8080`（把 `100.x.y.z` 换成你服务器的 Tailscale 地址，
在服务器上跑 `tailscale ip -4` 能查到）。Docker 部署的对应命令
在 deploy.md 里，原理相同。

## 先搞懂它是怎么连的（一图流）

```
手机 / 电脑                          你的服务器
┌──────────────────┐                ┌────────────────────────────┐
│ RelayDrop App    │                │ Tailscale（真装的）         │
│   │ http://100.x.y.z:8080        │   │ 解开隧道               │
│ FlClash          │  WireGuard     │ RelayDrop 服务端            │
│ （内置 Tailscale  │ ───加密隧道───▶ │ 只监听 100.x.y.z:8080      │
│   出站节点）      │                │ 数据：/var/lib/relaydrop    │
└──────────────────┘                └────────────────────────────┘
```

几个关键点，理解了后面所有排查都顺：

- **服务端本身只讲明文 HTTP**，没有自己的证书。加密靠外层
  Tailscale 的 WireGuard 隧道，所以客户端填 `http://` 是对的，
  弹明文警告确认继续即可；公网上只能看到加密后的隧道流量。
- **服务端只监听 Tailscale 地址**，公网连不到这一层。这是安全
  的根基，千万别改成监听所有网卡（见文末「安全红线」）。
- 手机/电脑**不用装官方 Tailscale App**：FlClash 内核自带
  Tailscale 出站（需要 FlClash ≥ 0.8.93），访问 `100.64.0.0/10`
  网段的流量经规则送进隧道。安卓同一时间只能一个 App 占 VPN
  通道，用 FlClash 内置的正好避免和官方 App 打架。
- FlClash 这个节点是**只出站**的：设备能主动连服务器，服务器
  反向连不进设备。对 RelayDrop 没影响——App 的所有连接（包括
  推送用的 WebSocket 长连接）都是设备主动发起的。
- 文件不要求对方在线：先暂存在服务器（默认保留 **7 天**），
  对方上线后在收件箱手动接收或拒收，处理完服务器自动删暂存。
  上传到一半断了，**24 小时**内可断点续传。

## 日常检查（四条命令看健康）

SSH 到服务器，照抄：

```bash
# 1. 服务在不在跑（看 Active: active (running)）
sudo systemctl status relaydrop --no-pager

# 2. 最近日志有没有报错
sudo journalctl -u relaydrop -n 50 --no-pager

# 3. 端口监听在哪个地址上（应该只有 100.x.y.z:8080 一行）
sudo ss -ltnp | grep 8080

# 4. 服务本身活着没（返回一段 JSON 就是好的）
curl http://$(tailscale ip -4):8080/api/v1/server-info
```

第 4 条注意：地址要填 **Tailscale 地址**，不是 `127.0.0.1`。
服务只监听 Tailscale 地址时，curl 本机回环地址会连不上，
那不代表服务坏了。

另外两个偶尔看一眼的：

```bash
tailscale status          # Tailscale 各节点在线情况
df -h /var/lib/relaydrop  # 数据目录所在磁盘还剩多少
sudo du -sh /var/lib/relaydrop/staging  # 暂存文件占了多少
```

## 启停与重启

```bash
sudo systemctl start relaydrop     # 启动
sudo systemctl stop relaydrop      # 停止（优雅停机，最多等十几秒）
sudo systemctl restart relaydrop   # 重启（改完配置后用这个）
sudo systemctl enable relaydrop    # 开机自启（部署时已设好）
```

服务崩溃会自动重启（`Restart=on-failure`），一般不用管。
一个小坑：`systemctl start` 后**立刻** curl 可能失败——进程
刚拉起、还没开始监听。等几秒再 curl，或者先看
`journalctl -u relaydrop -n 5` 里有没有 `listening` 那行。

## 看日志

```bash
journalctl -u relaydrop -f            # 实时跟踪，Ctrl+C 退出
journalctl -u relaydrop -n 100 --no-pager   # 最近 100 行
journalctl -u relaydrop --since today       # 今天的
```

日志不会打印密码、设备凭证和文件内容，可以放心贴出来求助；
但会包含监听地址、数据库路径，介意的话自己打码。

## 账号与密码

建号（不开放公开注册，只能在服务器上建）：

```bash
sudo -u relaydrop RELAYDROP_DATA_DIR=/var/lib/relaydrop relaydrop-server user add <账号>
```

密码至少 8 位，交互输入不回显。必须用 `relaydrop` 用户跑，
否则数据目录权限会乱。

几件要知道的事：

- **目前没有改密码/重置密码功能**。忘了密码：已绑定设备照常
  收发（绑定后用设备凭证，不再需要密码），但绑新设备需要密码；
  补救是再建一个新账号、所有设备重新绑定。建号时把密码存进
  密码管理器。
- 不同账号的设备互相看不见、不能互发。自己多台设备共用一个
  账号即可；配额按账号算。
- 绑定连续输错会被限流（单 IP 每分钟 20 次、全局 60 次、
  同时校验最多 2 个），等一分钟再试，别连点重试。
- 设备丢了：在任意一台还绑着的设备上远程解绑（App 设备列表
  里操作，或 CLI `relaydrop-cli unbind --device <设备ID>`），
  那台的凭证立即失效。

## 改配置

配置文件在 `/etc/relaydrop/relaydrop.env`，全部配置项和默认值
见 [deploy.md「配置项」](deploy.md#配置项)。流程永远是三步：

```bash
sudoedit /etc/relaydrop/relaydrop.env   # 改
sudo systemctl restart relaydrop        # 重启生效
curl http://$(tailscale ip -4):8080/api/v1/server-info  # 验证 limits
```

注意：

- 这个文件不是 shell 脚本：值不要加引号、不要写 `export`。
- 字节类数值写整数全称（10 GiB = `10737418240`），写错服务
  会拒绝启动，日志里会指出是哪个变量——起不来先看日志。
- 监听地址 `RELAYDROP_ADDR` 改动要格外小心：只能填 Tailscale
  地址（或配 Caddy 时填 `127.0.0.1:8080`），**不要填 `:8080`**，
  那是监听所有网卡、明文暴露公网。
- 直连部署不要开 `RELAYDROP_TRUST_PROXY`（那是给 Caddy 反代
  场景的，开了能被伪造请求头绕过限流）。

## 备份与恢复

要备份的是整个数据目录 `/var/lib/relaydrop`：`relaydrop.db`
（账号、设备、传输记录）+ `staging/`（未被接收的暂存文件），
两者必须一起备、一起恢复。SQLite 开了 WAL 模式，运行中直接
拷可能不一致，所以**停服务再打包**，停一分钟没关系：

```bash
# 备份
sudo systemctl stop relaydrop
sudo tar czf ~/relaydrop-backup-$(date +%F).tar.gz -C /var/lib/relaydrop .
sudo systemctl start relaydrop

# 恢复（换服务器或数据损坏时）
sudo systemctl stop relaydrop
sudo rm -rf /var/lib/relaydrop/*
sudo tar xzf ~/relaydrop-backup-2026-12-25.tar.gz -C /var/lib/relaydrop
sudo chown -R relaydrop:relaydrop /var/lib/relaydrop
sudo systemctl start relaydrop
curl http://$(tailscale ip -4):8080/api/v1/server-info   # 确认活着
```

恢复后账号、已绑定设备、未过期传输都在；服务器地址没变的话
客户端不用重新绑定。**备份文件里有密码哈希和设备凭证哈希**，
存自己可控的地方，别发公开网盘、别随手分享。

## 升级与回滚

升级前**先备份**（上一节），这是回滚的唯一保险。然后换二进制：

```bash
# 先把旧二进制留一份，回滚要用
sudo cp /usr/local/bin/relaydrop-server ~/relaydrop-server.old

# 新二进制装上（编译或从发布包解出，路径按你的来）
sudo install -m 0755 relaydrop-server /usr/local/bin/
sudo systemctl restart relaydrop
curl http://$(tailscale ip -4):8080/api/v1/server-info
```

升级后自己先传个小文件验证一遍再放心用。数据库表结构由
服务端启动时自动迁移，不用手动跑命令。

回滚：新版本可能改了表结构，旧二进制不一定读得了新数据库，
所以回滚 = 换回旧二进制 + 恢复升级前的备份：

```bash
sudo systemctl stop relaydrop
sudo install -m 0755 ~/relaydrop-server.old /usr/local/bin/relaydrop-server
sudo rm -rf /var/lib/relaydrop/*
sudo tar xzf ~/relaydrop-backup-<升级前日期>.tar.gz -C /var/lib/relaydrop
sudo chown -R relaydrop:relaydrop /var/lib/relaydrop
sudo systemctl start relaydrop
```

代价：升级后到回滚之间新绑定的设备、新传输会丢。

## Tailscale 运维

### 服务器端

```bash
tailscale status     # 本机和各节点在线状态
tailscale ip -4      # 本机 Tailscale 地址（服务监听的就是它）
sudo tailscale up    # 未登录时用它登录，会打印一个浏览器链接
```

- **装好 ≠ 登录**。`tailscale ip -4` 报
  `no current Tailscale IPs; state: NeedsLogin` 就是还没登录，
  跑 `sudo tailscale up`，打开打印的链接、用你的账号批准这台
  机器。**顺序很重要**：先登录拿到 `100.x` 地址、把
  `RELAYDROP_ADDR` 改成这个地址，再启动 RelayDrop。反过来
  （地址还没拿到就用脚本拼配置）容易拼出空地址、服务以
  `:8080` 监听所有网卡，明文暴露公网。
- **关掉 key expiry**：Tailscale 节点密钥默认约 180 天过期，
  到期服务器会掉线。去管理后台 Machines 页面，找到服务器
  → 右侧 ⋯ → **Disable key expiry**。手机/电脑的 FlClash
  节点同理，出现后也关掉。
- 安装脚本连不上 `tailscale.com`（比如报
  `SSL_ERROR_SYSCALL`）时，先分清是单站问题还是整机出网问题：
  分别 `curl -I https://pkgs.tailscale.com`、
  `curl -I https://github.com` 试一下。前者通就手动加 apt 源
  装；都不通就从电脑下好安装包用 SFTP 传过去装。

### 手机 / 电脑端（FlClash 内置出站）

- 版本要求 **FlClash ≥ 0.8.93**（旧版内核没有 Tailscale 出站）。
- 规则里要有这一条，并且**排在订阅规则前面**，否则访问
  `100.x` 会被机场规则截走或直连失败：

  ```
  IP-CIDR,100.64.0.0/10,Tailscale,no-resolve
  DOMAIN-SUFFIX,ts.net,Tailscale
  ```

  用 FlClash 的覆写脚本注入节点和规则，订阅刷新不会丢配置。
- 每台设备**节点名（hostname）和 state-dir 分开**，不要把
  一台的登录状态拷到另一台，会冲突。auth key 建议每台一个
  一次性 key；用可复用 key 的话，登录成功后回后台把 key
  revoke 掉（不影响已登录设备）。
- 这个节点是**按需登录**的：配好后管理后台暂时看不到设备
  是正常的，第一次真的访问服务器地址时才上线。判断配没配好
  先发起一次真实访问（打开 RelayDrop 或浏览器访问
  `http://100.x.y.z:8080/api/v1/server-info`），再看后台。
- FlClash 没开、规则模式关了、或 RelayDrop 被排除在 VPN
  之外时，App 就连不上服务器——这是最常见的「突然连不上」
  原因，先查这个。

## 故障排查表

| 症状 | 先查什么 | 常见原因与处理 |
|---|---|---|
| App 连不上服务器 | FlClash 开着没、规则在不在；服务器 `systemctl status relaydrop` | FlClash 没开/规则被订阅覆盖；服务没起看日志；地址填错（要 `http://100.x.y.z:8080`，带协议头和端口） |
| 服务器上 curl 连不上 | curl 的是不是 Tailscale 地址 | 误 curl `127.0.0.1`（服务只听 Tailscale 地址）；或刚 start 还没监听完，等几秒 |
| 服务起不来 | `journalctl -u relaydrop -n 50` | 配置写错（日志会指出变量）；8080 被占（`sudo ss -tlnp \| grep 8080` 看是谁）；监听地址不存在（Tailscale 没登录/掉线，先 `tailscale status`） |
| 绑定提示密码错误/限流 | 账号名、密码对不对 | 密码至少 8 位；连续失败被限流等一分钟；忘了密码见「账号与密码」 |
| 设备显示离线 | 对方 App 开着没、FlClash 开着没 | 心跳超过 90 秒算离线，属正常显示；离线也能发，文件暂存等上线接收 |
| 文件对方没收到/消失了 | 发送记录里的状态 | 超过 7 天没接收自动过期；对方拒收也会删暂存；上传中断超 24 小时自动取消 |
| 发文件提示配额满 | `curl .../server-info` 看 limits；收件箱有没有堆积 | 暂存配额默认每账号 10 GiB，接收/拒收/过期后释放；不够就调大 `RELAYDROP_STORAGE_QUOTA` 并重启，先确认磁盘够 |
| 怀疑端口暴露公网 | `sudo ss -ltnp \| grep 8080` | 监听地址必须是 `100.x.y.z:8080`；出现 `0.0.0.0:8080` 或 `*:8080` 立刻停服务，改 env 里 `RELAYDROP_ADDR` 后再启动 |
| Tailscale 节点掉线 | `tailscale status`、管理后台 Machines | key expiry 到期（关掉它）；服务器没登录（NeedsLogin，跑 `sudo tailscale up`）；FlClash 节点没触发按需登录（先访问一次服务器地址） |
| 磁盘快满 | `df -h`、`du -sh /var/lib/relaydrop/staging` | 有大文件没人收：让接收方处理收件箱或发送方取消；可调小保留天数。**不要手动删 staging 里的文件**，会和数据库记录对不上 |

## 安全红线

1. **明文端口不暴露公网**：`RELAYDROP_ADDR` 永远只填
   Tailscale 地址（或配 Caddy 时 `127.0.0.1`）。自查命令
   `sudo ss -ltnp | grep 8080`，看到 `0.0.0.0` 就是事故，
   先停服务再改配置。
2. **不开 `RELAYDROP_TRUST_PROXY`**：直连部署开了能被伪造
   请求头绕过绑定限流。只有前面真有可信反代（Caddy）且
   直连端口不可达时才开。
3. **备份当机密文件保管**：里面有密码哈希和设备凭证哈希，
   不上公开网盘、不随手外发。
4. **auth key 保管好**：它明文存在 FlClash 覆写脚本里，
   别截图外发、备份文件别外传；可复用 key 登录后及时 revoke。
5. 账号密码存密码管理器；设备丢了第一时间远程解绑。

## 定期事项清单

| 频率 | 做什么 |
|---|---|
| 每月 | 备份一次数据目录并确认备份文件能解开（`tar tzf` 看一眼）；`df -h` 看磁盘；`tailscale status` 看节点都在线 |
| 一次性 | 服务器和各 FlClash 节点关 key expiry；auth key 用完 revoke；密码进密码管理器 |
| 升级时 | 先备份、留旧二进制，升级后传个文件验证 |
| 换设备时 | 旧设备远程解绑；新设备 FlClash 节点用新的 hostname/state-dir |

---

部署细节见 [deploy.md](deploy.md)，协议与状态机见
[protocol.md](protocol.md)，其他问题见 [faq.md](faq.md)。
