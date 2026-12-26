# RelayDrop

[English](README.md) | [简体中文](README.zh-CN.md)

Self-hosted multi-device file transfer: send files to your own devices
through your own server, like a parcel locker you run yourself.

Devices bound to the same account can see each other. Files are staged
on your server, so the receiving device does not need to be online —
when it comes online, you accept or reject from its inbox, and the
server cleans up after delivery.

RelayDrop is not LAN transfer (LocalSend), not folder sync (Syncthing),
and not link sharing (Pingvin Share). It is the elegant version of
bouncing files through your own server over SFTP: every file has a
named recipient device, an inbox with accept/reject, and per-device
credentials that can be revoked individually.

## Features

- **Device-addressed delivery** — send to a specific device bound to
  your account; the server keeps a device table.
- **Offline staging** — the recipient can be offline; files wait on
  the server (7 days by default) until accepted or rejected, then are
  deleted automatically.
- **Chunked, resumable transfers** with hash verification.
- **Real-time push** over WebSocket, with polling fallback.
- **Per-device tokens**, stored hashed on the server, revocable by
  unbinding a device.
- **Single-binary server** (Go + embedded SQLite) with a CLI client.
- **One shared Flutter UI** across Android, Linux, and Windows, with
  platform touches: system share sheet on Android; tray, drag-and-drop,
  notifications, autostart, and silent start on desktop.
- **Hardened by review** — bind rate limiting with a concurrency cap,
  lazy expiry checks, and a scripted end-to-end suite
  (131 assertions) covering the full send/receive/reject flow.

## Platforms

| Component | Status |
| --- | --- |
| Android client | ✅ |
| Linux client | ✅ |
| Windows client | ✅ |
| Server (Linux, single binary or Docker) | ✅ |
| CLI client | ✅ |
| macOS / iOS | Planned |

Current version: **1.0.0**.

## Quick start

You need a server you control — a small VPS, a NAS, or any Linux box.
2 cores / 2 GB RAM is plenty.

### 1. Run the server

Docker Compose:

```bash
docker compose -f deploy/docker-compose.yml up -d --build
docker compose -f deploy/docker-compose.yml run --rm relaydrop user add <username>
curl http://127.0.0.1:8080/api/v1/server-info
```

Or a single binary + systemd — see [docs/deploy.md](docs/deploy.md)
for both, plus HTTPS scenarios, configuration, backup, and upgrade.

The server itself speaks plain HTTP; encryption comes from how you
deploy it:

- **Domain + reverse proxy** (e.g. Caddy, automatic certificates), or
- **Tailscale** — no domain needed, nothing exposed to the public
  internet; clients connect to the server's `100.x` address, or
- a trusted LAN.

**Do not expose the plain-HTTP port directly to the public internet.**

### 2. Install a client and bind

Download a client from
[Releases](https://github.com/AcidLim/relaydrop/releases), enter your
server address, and bind with the account you created. Bind each of
your devices once; they will see each other.

### 3. Send

Pick a file, pick a device, send. The other device gets it in its
inbox and accepts or rejects — online or later.

## Downloads

Prebuilt packages for Android, Linux, Windows, and the server are
published on the
[Releases page](https://github.com/AcidLim/relaydrop/releases),
with SHA256 checksums and build provenance attestations. Releases are
built by GitHub Actions when a `v*` tag is pushed; the Android build
is signed with the maintainer's release key.

## Building from source

Server and CLI (Go 1.23+):

```bash
cd server
go build -o relaydrop-server ./cmd/relaydrop-server
go build -o relaydrop-cli ./cmd/relaydrop-cli
go test ./...
```

Client (Flutter; Android builds also need JDK 17 and Android SDK 36):

```bash
cd client
flutter pub get
flutter analyze
flutter test
flutter build apk --release      # Android
flutter build linux --release    # Linux
flutter build windows --release  # Windows
```

CI builds and tests everything on every push; see
`.github/workflows/ci.yml`.

## Documentation

- [docs/protocol.md](docs/protocol.md) — protocol contract: endpoints,
  state machine, error codes
- [docs/deploy.md](docs/deploy.md) — deployment: Docker / systemd,
  HTTPS scenarios, configuration
- [docs/migrate.md](docs/migrate.md) — moving the server to a new host
- [docs/operations.md](docs/operations.md) — day-to-day operations,
  backup, troubleshooting
- [docs/faq.md](docs/faq.md) — frequently asked questions
- [docs/security-review.md](docs/security-review.md) — security review
- [docs/roadmap.md](docs/roadmap.md) — roadmap
- [AGENT.md](AGENT.md) — product definition and architecture

## Repository layout

```
relaydrop/
├── server/    # Go module: server + CLI
├── client/    # Flutter app (Android / Linux / Windows)
├── packages/  # Shared Dart packages (protocol, domain, transfer, UI)
├── deploy/    # Docker Compose / Caddy / systemd examples
├── docs/      # Protocol, deployment, operations, FAQ
└── tests/     # End-to-end test scripts
```

## License

RelayDrop is free software, licensed under the
[GNU General Public License v3.0](LICENSE).

## Why RelayDrop?

RelayDrop started with a simple problem: transferring files shouldn't be a hassle.

I wanted something lightweight and fast, without having to keep heavyweight messaging apps like QQ or WeChat running just to send a file.

I really liked "LocalSend" (https://localsend.org/) for its simplicity and speed, but its LAN-only approach didn't fit my needs when my devices weren't on the same network.

I had an idle server, a specific need, and an idea.

After looking around, I couldn't find a solution that fully matched what I wanted, so I decided to build one myself.

RelayDrop is a personal project born out of that experience. It's built to solve my own problem, explore an approach I find interesting, and hopefully be useful to others who share the same needs.

I didn't set out to build a product for everyone. I just wanted to build something that worked the way I wanted.
