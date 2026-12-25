# RelayDrop 常见问题

部署步骤看 [deploy.md](deploy.md)，日常运维看
[operations.md](operations.md)，这里只回答出问题时怎么办。

## 启动与连接

### 服务起不来，日志说 `address already in use`

8080 端口被别的程序占了。先看是谁占的：

```bash
sudo ss -tlnp | grep 8080
```

要么停掉那个程序，要么换 RelayDrop 的端口：

- systemd 部署：`/etc/relaydrop/relaydrop.env` 里改
  `RELAYDROP_ADDR=:18080`，`sudo systemctl restart relaydrop`。
- Compose 部署：改 `deploy/docker-compose.yml` 的 `ports`
  左边那个数（如 `"127.0.0.1:18080:8080"`），重新 `up -d`。

换了端口记得客户端填地址时带上新端口；前面有 Caddy 的话
Caddyfile 里的 `reverse_proxy` 也要跟着改。

### 客户端绑定时说连不上服务器

按顺序排查：

1. 在服务器本机 curl 监听地址的 server-info（如只监听 Tailscale
   地址时 `curl http://$(tailscale ip -4):8080/api/v1/server-info`；
   这时 curl `127.0.0.1` 连不上是正常的），没返回 JSON 说明服务
   本身没起来，先看日志（下条）。
2. 地址填对没有：要带协议头和端口，如 `http://100.x.y.z:8080`
   或 `https://relay.example.com`；不要在后面加 `/api/v1`
   （加了客户端也会自动剥掉，但别加路径以外的东西）。
3. 防火墙：云服务器要在安全组/防火墙放行对应端口；
   走 Tailscale 的确认两边 Tailscale 都在线（`tailscale status`），
   且服务端监听的不是只有 `127.0.0.1`（那样只有本机能连）。
4. Compose 部署的确认 `ports` 没只绑 `127.0.0.1` 却想从手机直连
   （默认就是只绑本机，给 Caddy 用的；直连要改，见 deploy.md）。

### 日志在哪看

- Compose：`docker compose -f deploy/docker-compose.yml logs -f`
- systemd：`journalctl -u relaydrop -f`
- 直接跑二进制：日志打在终端（stderr）。

日志不会打印密码、设备凭证和文件内容，可以放心贴出来求助；
但会包含监听地址、数据库路径这类信息，介意的话自己打码。

### 绑定时提示密码错误 / 被限流

密码至少 8 位，建号时输错了就……目前**没有改密码/重置密码的命令**
（见下面「忘了账号密码怎么办」）。连续输错会被限流
（同一 IP + 账号 15 分钟内失败 10 次），等一会儿再试，
别一直重试把窗口续上。

## 账号与设备

### 忘了账号密码怎么办

现状：服务端只有建号命令 `user add`，还没有改密码功能。所以：

- **还有已绑定设备能用**：日常收发不受影响（绑定后用的是设备凭证，
  不再需要密码）；但绑新设备需要密码。
- **补救办法**：在服务器上再建一个新账号
  （`relaydrop-server user add 新名字`），把所有设备解绑后
  重新绑定到新账号。旧账号的设备记录和未完成传输就留在那儿，
  传输会按保留期自动过期清理。
- 密码只存 Argon2id 哈希，服务器上也找不回明文，别去翻数据库了。

建议建号时把密码存进密码管理器。改密码功能在后续规划里。

### 手机丢了 / 设备不用了，怎么远程解绑

在任意一台还绑着的设备上操作，解绑后那台设备的凭证立即失效，
涉及它的未完成传输会被取消、暂存文件删除：

- App：设备列表里点那台设备的菜单 →「解绑该设备」。
- CLI：

```bash
relaydrop-cli devices                 # 先找到那台设备的 ID
relaydrop-cli unbind --device <设备ID> # 会要求确认，脚本里加 --yes
```

### 同一台设备重复绑定，列表里出现好几个同名设备

每次绑定都生成一条新的设备记录，旧的不会自动消失（App 里重新绑定
会尽力自动解绑旧记录，CLI 用 `--force` 覆盖时不会）。
用上面的远程解绑把旧记录清掉即可；发送时重名会要求改用设备 ID，
所以清理掉更省心。

### 能给家人也开个账号吗

能，`user add` 多建几个账号即可。但注意：**不同账号的设备
互相看不见、不能互发**（第一版没有跨账号发送）。一家人互发文件
请共用同一个账号，各自绑定自己的设备；配额是按账号算的，
共用账号就是共用那份配额。

## 配额与限制

### 文件发不出去，提示配额/大小超限

先看当前限制是多少：`curl http://<监听地址>:8080/api/v1/server-info`
看 `limits`，或 `relaydrop-cli status`。默认值：单文件 2 GiB、
单次 4 GiB / 100 个文件、账号暂存配额 10 GiB。

配额指的是**服务器上暂存着、还没被接收**的文件总量。
接收方收走或拒收后空间就释放；没人收的按保留期（默认 7 天）过期删除。
配额满时先让接收方把收件箱清一清，或者调大配额：

- Compose：`deploy/docker-compose.yml` 的 `environment` 里加
  `RELAYDROP_STORAGE_QUOTA: "21474836480"`（20 GiB），重新 `up -d`。
- systemd：`/etc/relaydrop/relaydrop.env` 里加
  `RELAYDROP_STORAGE_QUOTA=21474836480`，`systemctl restart relaydrop`。

字节数必须写整数全称（GiB 数 × 1073741824）。单文件/单次上限
同理改 `RELAYDROP_MAX_FILE_SIZE` / `RELAYDROP_MAX_TRANSFER_SIZE`，
完整表格见 deploy.md「配置项」。调大之前先确认服务器磁盘够：
配额是每账号一份，多个账号要乘起来算。

### 服务器磁盘被暂存文件占满了

暂存文件在数据目录的 `staging/` 下。正常情况下接收/拒收/过期都会
自动删；如果磁盘告急：

1. 先看是不是有人发了大文件没人收——让接收方处理收件箱，
   或发送方取消传输。
2. 调小 `RELAYDROP_RETENTION_DAYS`（如改成 3）并重启，
   过期清理每小时跑一次，会把超期的删掉。
3. **不要手动删 `staging/` 里的文件**：数据库里还有对应记录，
   删了会出现记录在、文件没了的坏传输。要清就通过拒收/取消/过期
   这些正规途径。

### 文件发出去对方一直不收，会占多久

默认保留 7 天（`RELAYDROP_RETENTION_DAYS` 可改），过期自动删除，
发送方在已发送列表里能看到状态变成过期。上传到一半断了的传输
24 小时（`RELAYDROP_UPLOAD_TIMEOUT_HOURS`）后自动取消。

## 安全相关

### 明文 HTTP 到底能不能用

看网络：Tailscale 隧道内是加密的，`http://100.x.y.z:8080`
没问题（客户端弹警告是它分不清，确认地址无误后继续）。
可信家庭局域网勉强可以。**公网明文绝对不行**——不要把 8080
直接暴露到公网用 http 连，设备凭证和文件内容都会被沿途嗅探；
公网访问请走有域名的 HTTPS（Caddy），或 Tailscale。

### 自签证书为什么连不上

当前客户端不支持证书指纹固定/自定义 CA，自签证书会被 App 和 CLI
拒绝。无域名请用 Tailscale 方案，细节见 deploy.md 场景三。

### 设备凭证（token）存在哪，丢了怎么办

绑定成功后客户端把设备凭证存在本机安全存储里，账号密码不保存。
凭证只存哈希在服务器上。每台设备一份凭证，丢了就远程解绑那台
（见上），不影响其他设备，也不用改账号密码。
