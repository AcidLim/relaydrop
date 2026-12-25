# RelayDrop 部署指南

RelayDrop 服务端是一个 Go 单二进制（或一个 Docker 容器），自带 SQLite
数据库，不依赖任何外部服务。2 核 2G 的小服务器绰绰有余，NAS 也能跑。

先说清一个大前提：**服务端本身只讲明文 HTTP，不内置 TLS**。加密这层
由你选的部署方式提供，三种场景任选其一（细节在下面
[HTTPS 三种场景](#https-三种场景)）：

| 场景 | 客户端填的地址 | 适合谁 |
|---|---|---|
| 有域名 + Caddy 反代 | `https://relay.example.com` | 有域名、服务器有公网 IP |
| 无域名 + Tailscale | `http://100.x.y.z:8080` | 没域名；服务器装 Tailscale，设备用官方 App 或 FlClash 内置出站（推荐） |
| 无域名 + 局域网 | `http://192.168.x.y:8080` | 只在家里用，网络可信 |
| 自签证书 | — | **现在走不通**，见下文限制说明 |

部署方式有两种，选一种即可：

- **方式一：Docker Compose**——省事，升级就是重新构建镜像。
- **方式二：单二进制 + systemd**——不用 Docker，自己编译一个二进制扔上服务器。

两种方式最后都要做同一件事：**建一个账号**（不开放公开注册），
然后在手机/电脑客户端里填服务器地址 + 账号 + 密码完成设备绑定。

---

## 方式一：Docker Compose

前提：服务器装了 Docker 和 Compose 插件（`docker compose version` 能输出版本号）。

```bash
git clone https://github.com/AcidLim/relaydrop.git
cd relaydrop

# 构建并后台启动（第一次要下载 Go 镜像编译，稍等几分钟）
docker compose -f deploy/docker-compose.yml up -d --build

# 建号：用户名自己起，密码至少 8 位，命令会交互式让你输（不回显）
docker compose -f deploy/docker-compose.yml run --rm relaydrop user add lin

# 确认服务活着：返回一段 JSON（服务器名、版本、限制）就是好的
curl http://127.0.0.1:8080/api/v1/server-info
```

几点说明：

- 默认只把端口绑在 `127.0.0.1:8080`，也就是只有服务器本机能直连，
  设计给「同机 Caddy 反代」的场景。**走 Tailscale/局域网直连的话，
  先改 `deploy/docker-compose.yml` 里 `ports` 那行**（文件里有注释
  说明改法），再 `up -d` 重建。
- 数据（SQLite + 暂存文件）存在 Docker 卷 `relaydrop-data` 里，
  删容器、重建镜像都不丢。`docker compose down -v` 才会删卷，
  没事别加 `-v`。
- 容器以非 root 用户运行，带健康检查（每 30 秒请求一次
  `/api/v1/server-info`），`docker compose ps` 能看到 healthy 状态。
- 改配置（配额等）改 compose 文件里的 `environment`，然后重新
  `docker compose -f deploy/docker-compose.yml up -d`。

常用命令：

```bash
docker compose -f deploy/docker-compose.yml logs -f        # 看日志
docker compose -f deploy/docker-compose.yml restart        # 重启
docker compose -f deploy/docker-compose.yml down           # 停止（数据卷保留）
docker compose -f deploy/docker-compose.yml exec relaydrop relaydrop-cli status --server http://127.0.0.1:8080
# ↑ 镜像里也带了 CLI，可用来在本机测连通性（status 不需要绑定）
```

## 方式二：单二进制 + systemd

前提：服务器是 Linux 且用 systemd；本地或服务器上有 Go 1.23+
（只在编译时需要，运行时不需要）。

```bash
# 1. 编译（纯 Go，不依赖 C 库，编出来一个文件就能跑）
git clone https://github.com/AcidLim/relaydrop.git
cd relaydrop/server
go build -trimpath -ldflags="-s -w" -o relaydrop-server ./cmd/relaydrop-server
go build -trimpath -ldflags="-s -w" -o relaydrop-cli ./cmd/relaydrop-cli
# 在别的机器上编译、拷到服务器也行；架构不同时加 GOOS/GOARCH 交叉编译，
# 例如 GOOS=linux GOARCH=arm64 go build ...（NAS 常见 arm64）

# 2. 安装二进制与 systemd 单元
sudo install -m 0755 relaydrop-server relaydrop-cli /usr/local/bin/
sudo install -m 0644 ../deploy/relaydrop.service /etc/systemd/system/

# 3. 建专用系统用户（服务不用 root 跑）
sudo useradd --system --no-create-home --shell /usr/sbin/nologin relaydrop

# 4. 配置文件（可选，不建就全用默认；默认监听 :8080）
sudo mkdir -p /etc/relaydrop
sudo install -m 0644 ../deploy/relaydrop.env.example /etc/relaydrop/relaydrop.env
sudoedit /etc/relaydrop/relaydrop.env   # 按需改监听地址、配额等
# ⚠️ 走 Tailscale 的顺序不能反：先 sudo tailscale up 登录、拿到
# 100.x 地址（tailscale ip -4 可查），把 RELAYDROP_ADDR 改成
# 100.x.y.z:8080，再启动服务。Tailscale 只装未登录时拿不到地址，
# 若用脚本拼 TS_IP=$(tailscale ip -4) 会拼出空值，服务将以
# :8080 监听所有网卡，明文端口直接暴露公网。

# 5. 启动并设开机自启
sudo systemctl daemon-reload
sudo systemctl enable --now relaydrop

# 6. 建号（密码至少 8 位，交互输入不回显）
#    必须用 relaydrop 用户跑，否则数据目录权限会乱
sudo -u relaydrop RELAYDROP_DATA_DIR=/var/lib/relaydrop relaydrop-server user add lin

# 7. 确认服务活着（curl 的地址要和监听地址一致）
#    只监听 Tailscale 地址时 curl 那个地址，curl 127.0.0.1 连不上是正常的；
#    刚 start 立刻 curl 失败也可能只是还没监听完，等几秒重试。
curl http://$(tailscale ip -4):8080/api/v1/server-info
#    只监听 127.0.0.1（配 Caddy）时才用：
# curl http://127.0.0.1:8080/api/v1/server-info
```

说明：

- 数据目录 `/var/lib/relaydrop` 由 systemd 自动创建并归 `relaydrop`
  用户所有（权限 0700），里面是 `relaydrop.db`（SQLite）和
  `staging/`（暂存文件）。不用手动建。
- 日志在 journald：`journalctl -u relaydrop -f`。
- 服务崩溃会自动重启（`Restart=on-failure`）；`systemctl stop`
  时服务端会优雅停机。

不想用 systemd、就想临时试一下？零配置直接跑：

```bash
./relaydrop-server user add lin     # 数据默认写 ./data
./relaydrop-server                  # 默认监听 :8080，Ctrl+C 停止
```

---

## HTTPS 三种场景

### 场景一：有域名，Caddy 自动证书

前提：域名 DNS 指向服务器，防火墙放行 80/443，服务器上装了
[Caddy](https://caddyserver.com/)。

1. 服务端只听本机：Compose 默认就是 `127.0.0.1:8080`；
   systemd 部署在 `/etc/relaydrop/relaydrop.env` 里设
   `RELAYDROP_ADDR=127.0.0.1:8080` 并重启服务。
2. 同时设 `RELAYDROP_TRUST_PROXY=1`（compose 的 `environment`
   或 env 文件），这样绑定限流能拿到真实客户端 IP。
3. 把 `deploy/Caddyfile.example` 里场景一那段抄进你的 Caddyfile，
   域名换成自己的，`caddy reload`（或重启 Caddy 服务）。
   Caddy 会自动申请并续期 Let's Encrypt 证书，不用管。
4. 客户端填 `https://你的域名` 绑定即可。

文件是分块上传的（默认每块 4 MiB），Caddy 默认不限制请求体大小，
不用额外调。注意别在 Caddy 前面再套一层会限制上传大小的代理/CDN。

### 场景二：无域名，Tailscale / 局域网（没域名就选这个）

**Tailscale（推荐）**：服务器装 Tailscale 并登录（`sudo tailscale up`，
打开打印的链接批准这台机器；只装未登录拿不到地址，状态是
`NeedsLogin`），客户端填服务器的 Tailscale 地址
`http://100.x.y.z:8080`（`tailscale ip -4` 可查）。地址是 `http`
开头，但流量在 WireGuard 隧道里全程加密，安全性没问题；客户端
因为分不清这是不是加密隧道，会对非本机明文 HTTP 弹一次警告，
确认地址没填错后继续即可。

手机/电脑这边有两种接法，任选其一（都必须和服务器在同一个
tailnet）：

- **官方 Tailscale App**：装上登录同一账号即可。
- **FlClash 内置 Tailscale 出站**（已在真实部署验证）：FlClash
  内核自带 Tailscale 节点，不用再装官方 App——安卓同一时间只能
  一个 App 占 VPN 通道，这条路正好避免和 FlClash 打架。要求
  **FlClash ≥ 0.8.93**；用覆写脚本注入 `type: tailscale` 节点
  （auth key 在 Tailscale 后台生成）和规则，规则必须排在订阅
  规则前面：

  ```
  IP-CIDR,100.64.0.0/10,Tailscale,no-resolve
  DOMAIN-SUFFIX,ts.net,Tailscale
  ```

  每台设备的节点名（hostname）与 state-dir 要分开，不要共用
  登录状态。这个节点是**只出站、按需登录**的：配好后后台暂时
  看不到设备正常，第一次访问服务器地址时才上线；只出站对
  RelayDrop 足够，因为 App 的连接（含 WebSocket 推送）都是
  设备主动发起的。auth key 明文存在覆写脚本里，别外发；
  可复用 key 登录成功后回后台 revoke。

让端口只暴露给 Tailscale 网内、别裸奔公网：

- Compose：`ports` 改成 `"100.x.y.z:8080:8080"`（换成服务器的
  Tailscale 地址）。
- systemd：env 文件里 `RELAYDROP_ADDR=100.x.y.z:8080`。
- 或者监听所有网卡但用防火墙只放行 `tailscale0` 接口。

进阶：Tailscale 自带 HTTPS 证书功能（需在管理后台启用 HTTPS
Certificates），可以用一条命令给服务套上正规证书，客户端就不用
看明文警告了：

```bash
# 服务端照常监听 127.0.0.1:8080，然后：
sudo tailscale serve --bg http://127.0.0.1:8080
# 客户端填 https://<机器名>.<你的-tailnet>.ts.net
```

**纯局域网**：客户端填 `http://192.168.x.y:8080`（服务器内网 IP）。
这是真明文：同一局域网里的人理论上能嗅探到设备凭证和文件内容。
只适合可信的家庭网络；公共 Wi-Fi、公司网络不要这么用。
另外路由器给服务器固定一个内网 IP（DHCP 保留）：服务器地址变了
的话，每台设备都要在客户端里重新绑定一次，挺麻烦。

### 场景三：自签证书——现状限制（先别走这条路）

服务端不内置 TLS，自签只能靠 Caddy 的内部 CA（`tls internal`，
示例在 `deploy/Caddyfile.example` 场景三）或自己用 openssl 生成
证书挂到反代上。**但当前客户端还不支持证书指纹固定（pinning）
和自定义 CA**：

- Android App：系统不信任你自签的 CA；就算手动把 CA 装进手机，
  Android 7 以后应用默认也不信任用户安装的 CA，连接会直接失败。
- Linux App / CLI：同理默认只信任系统根证书库，连接会报证书错误。
  CLI 是 Go 程序，理论上可用 `SSL_CERT_FILE` 环境变量指向你的
  CA 证书让它信任，但 App 没这个口子，所以整条路现在不通。

结论：没域名就用场景二（Tailscale 本身就是加密的，不需要自签）。
自签 + 指纹固定在规划里是后续选项（见 AGENT.md §7），
等客户端支持了再补这节的完整步骤。

---

## 配置项

全部通过环境变量配置，都有默认值，不配也能跑。改完要重启服务
（Compose 重新 `up -d`，systemd `systemctl restart relaydrop`）。
字节类数值必须写整数全称（10 GiB = `10737418240`），写错服务会
拒绝启动并在日志里指出是哪个变量。

| 环境变量 | 默认值 | 说明 |
|---|---|---|
| `RELAYDROP_ADDR` | `:8080` | 监听地址。`:8080` 所有网卡；`127.0.0.1:8080` 只本机（配 Caddy）；`100.x.y.z:8080` 只 Tailscale |
| `RELAYDROP_DATA_DIR` | `./data` | 数据目录（SQLite + 暂存）。Docker 固定 `/data`，systemd 固定 `/var/lib/relaydrop` |
| `RELAYDROP_DB_PATH` | `<数据目录>/relaydrop.db` | 数据库文件路径，一般不用改 |
| `RELAYDROP_STAGING_DIR` | `<数据目录>/staging` | 暂存文件目录，一般不用改 |
| `RELAYDROP_SERVER_NAME` | `RelayDrop` | 客户端绑定时看到的服务器名 |
| `RELAYDROP_TRUST_PROXY` | 关 | 设 `1` 表示在可信反代后，限流取 `X-Forwarded-For` 最右侧 IP。**开启时直连端口必须不可达**（只监听 127.0.0.1 或内网），否则伪造头可绕过单 IP 限流；全局上限与并发信号量仍兜底。直连部署不要开 |
| `RELAYDROP_BIND_MAX_CONCURRENT` | `2` | 同时进行的绑定密码校验上限，超出立即 429 |
| `RELAYDROP_BIND_RATE_PER_IP` | `20` | 单 IP 每分钟绑定尝试上限 |
| `RELAYDROP_BIND_RATE_GLOBAL` | `60` | 全局每分钟绑定尝试上限 |
| `RELAYDROP_MAX_FILE_SIZE` | `2147483648`（2 GiB） | 单个文件上限 |
| `RELAYDROP_MAX_TRANSFER_SIZE` | `4294967296`（4 GiB） | 单次传输总大小上限 |
| `RELAYDROP_MAX_FILES_PER_TRANSFER` | `100` | 单次传输文件个数上限 |
| `RELAYDROP_STORAGE_QUOTA` | `10737418240`（10 GiB） | 每账号暂存配额（未送达文件占的空间） |
| `RELAYDROP_RETENTION` | `168h` | 待接收文件保留时长（如 `168h`、`7d`），优先于 `RELAYDROP_RETENTION_DAYS`；非法值启动报错、不回退 |
| `RELAYDROP_RETENTION_DAYS` | `7` | 旧变量：保留天数（未设 `RELAYDROP_RETENTION` 时生效） |
| `RELAYDROP_CLEANUP_INTERVAL` | `1h` | 后台清理间隔；启动时先跑一轮 |
| `RELAYDROP_UPLOAD_TIMEOUT` | `24h` | 上传超时时长，优先于 `RELAYDROP_UPLOAD_TIMEOUT_HOURS`；非法值启动报错、不回退 |
| `RELAYDROP_UPLOAD_TIMEOUT_HOURS` | `24` | 旧变量：上传超时小时数（未设 `RELAYDROP_UPLOAD_TIMEOUT` 时生效） |
| `RELAYDROP_DEFAULT_CHUNK_SIZE` | `4194304`（4 MiB） | 分块大小，一般不用改 |
| `RELAYDROP_MIN_CHUNK_SIZE` | `262144`（256 KiB） | 客户端可协商的最小分块 |
| `RELAYDROP_MAX_CHUNK_SIZE` | `16777216`（16 MiB） | 客户端可协商的最大分块 |
| `RELAYDROP_HEARTBEAT_ONLINE_SECONDS` | `90` | 多久没心跳算设备离线 |
| `RELAYDROP_PASSWORD` | — | 仅 `user add` 建号时用：从环境变量读密码代替交互输入。注意同机其他进程可能看到环境变量，交互输入更安全 |

当前生效的限制可以随时查：`curl http://<监听地址>:8080/api/v1/server-info`
（只监听 Tailscale 地址时填 `100.x.y.z`，只监听本机时填 `127.0.0.1`）
返回的 `limits` 就是，或者用 CLI 的 `relaydrop-cli status`。

---

## 备份与恢复

要备份的就是**整个数据目录**：`relaydrop.db`（账号、设备、传输记录）
加上 `staging/`（还没被接收的暂存文件）。两者要一起备、一起恢复，
只备数据库的话恢复后会出现「记录在、文件没了」的传输。

注意 SQLite 开了 WAL 模式，运行中直接拷文件可能拷到不一致的状态
（还有 `relaydrop.db-wal`、`relaydrop.db-shm` 两个伴随文件）。
最稳妥的办法是**停服务再打包**——自托管小服务停一分钟没关系：

```bash
# Docker Compose 部署
docker compose -f deploy/docker-compose.yml stop
docker run --rm -v relaydrop_relaydrop-data:/data -v "$PWD":/backup alpine \
  tar czf /backup/relaydrop-backup-$(date +%F).tar.gz -C /data .
docker compose -f deploy/docker-compose.yml start
# 卷名带项目名前缀，不确定就 docker volume ls | grep relaydrop 看一眼

# systemd 部署
sudo systemctl stop relaydrop
sudo tar czf ~/relaydrop-backup-$(date +%F).tar.gz -C /var/lib/relaydrop .
sudo systemctl start relaydrop
```

恢复（换新服务器或数据损坏时）：

```bash
# systemd 部署示例：停服务 → 清空数据目录 → 解包 → 修正属主 → 启动
sudo systemctl stop relaydrop
sudo rm -rf /var/lib/relaydrop/* 
sudo tar xzf ~/relaydrop-backup-2026-12-25.tar.gz -C /var/lib/relaydrop
sudo chown -R relaydrop:relaydrop /var/lib/relaydrop
sudo systemctl start relaydrop
curl http://$(tailscale ip -4):8080/api/v1/server-info   # 确认活着（地址与监听地址一致；只听本机时换 127.0.0.1）
```

Docker 恢复同理：停容器后用 `docker run -v 卷:/data ... tar xzf`
把包解回卷里再启动。恢复后账号、已绑定设备、未过期传输都在，
客户端不用重新绑定（服务器地址没变的话）。

不想停服务做热备份也可以：`sqlite3 relaydrop.db ".backup backup.db"`
能安全地在线备份数据库，但暂存文件仍可能与数据库对不上，
所以整目录冷备份仍是推荐做法。备份文件里有密码哈希和设备凭证哈希，
别随手发到公开网盘。

## 升级与回滚

升级前先按上一节做一次备份，这是回滚的唯一保险。

```bash
# Docker Compose
git pull
docker compose -f deploy/docker-compose.yml up -d --build

# systemd：重新编译后替换二进制再重启
git pull && cd server
go build -trimpath -ldflags="-s -w" -o relaydrop-server ./cmd/relaydrop-server
sudo install -m 0755 relaydrop-server /usr/local/bin/
sudo systemctl restart relaydrop
```

- 数据库表结构由服务端启动时自动迁移，不用手动跑迁移命令。
- **回滚注意**：新版本可能改了表结构，旧二进制不一定读得了新数据库。
  真要回滚：停服务 → 换回旧二进制/旧镜像 → 恢复升级前的备份 → 启动。
  代价是升级后到回滚之间新绑定的设备、新传输会丢，所以升级后
  先自己传个文件验证没问题，再放心用。
- Docker 回滚想留后路：升级前给旧镜像打个 tag
  （`docker tag relaydrop-server:latest relaydrop-server:backup`），
  出问题把 compose 的 `image` 指回去并去掉 `build` 段即可。

---

## 部署完检查清单

1. `curl http://<监听地址>:8080/api/v1/server-info` 有 JSON 返回
   （systemd + Tailscale 填 `100.x.y.z`，别填 `127.0.0.1`）。
2. 账号已建（`user add` 成功输出 `created user ...`）。
3. 端口暴露范围符合预期：配 Caddy 的只绑 `127.0.0.1`；
   Tailscale 的只绑 `100.*` 或有防火墙挡公网。**明文端口千万别
   直接暴露在公网上**——设备凭证和文件内容会被嗅探。
4. 第一台设备绑定成功，能看到设备列表；两台设备互发一个小文件，
   接收端能下载且内容无误，服务器暂存随之清理。
5. 备份做过一次并知道恢复命令在哪（就是本页上一节）。

日常运维（检查、备份、升级、故障排查）见 [operations.md](operations.md)。

过期判定以服务端系统时钟为准，请确保服务器开启 NTP 时间同步；时钟回拨会推迟过期，时钟快进会提前过期。
