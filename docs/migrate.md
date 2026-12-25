# RelayDrop 服务端迁移清单

适用场景：旧服务器到期/更换，把 RelayDrop 服务端搬到新服务器。全部状态（账号、设备绑定、暂存文件）都在数据目录里，搬过去后手机和电脑不用重新绑定。

## 迁移前（旧服务器还在时）

1. 停服务，保证数据库文件一致：
   ```bash
   sudo systemctl stop relaydrop
   ```
2. 打包数据目录和配置：
   ```bash
   sudo tar czf ~/relaydrop-backup.tar.gz -C / var/lib/relaydrop etc/relaydrop
   ```
3. 把 `relaydrop-backup.tar.gz` 下载到本地保存（SFTP 或 scp）。服务器到期后数据无法找回，这一步不能省。
4. 记下旧服务器的 Tailscale 地址，方便迁移后对比。

## 新服务器准备

1. 安装 Tailscale 并登录同一账号：
   ```bash
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up
   tailscale ip -4
   ```
   记下新服务器的 Tailscale 地址（100.x.x.x）。
2. 云控制台安全组放行入站 UDP 41641（来源 0.0.0.0/0），否则 Tailscale 走中继，延迟很高。RelayDrop 的 8080 不要放行公网。
3. 创建专用用户并安装服务端程序（部署包里的 `relaydrop-server`、`relaydrop.service`）：
   ```bash
   sudo useradd --system --no-create-home --shell /usr/sbin/nologin relaydrop
   sudo install -m 0755 relaydrop-server /usr/local/bin/relaydrop-server
   sudo install -m 0644 relaydrop.service /etc/systemd/system/relaydrop.service
   ```

## 恢复数据并启动

1. 上传备份包到新服务器，解包到原位置：
   ```bash
   sudo tar xzf relaydrop-backup.tar.gz -C /
   sudo chown -R relaydrop:relaydrop /var/lib/relaydrop
   ```
2. 检查配置 `/etc/relaydrop/relaydrop.env`：监听地址若写死了旧 Tailscale 地址，改成新地址或 `0.0.0.0:8080`（只靠 Tailscale 隔离时需确认防火墙不放行公网 8080）。
3. 启动并设开机自启：
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now relaydrop
   systemctl is-enabled relaydrop
   curl http://<新服务器Tailscale地址>:8080/api/v1/server-info
   ```

## 客户端切换

1. 手机 App 和电脑 App 里把服务器地址改成新服务器的 Tailscale 地址。绑定关系在数据库里，不用重新绑定、不用重新输密码。
2. 各发一个小文件双向验证：手机→电脑、电脑→手机，确认接收、拒收都正常。
3. `tailscale status` 确认手机和电脑与新服务器是 direct 而不是 relay；若是 relay，检查安全组 UDP 41641。

## 收尾

- 验证无误后再让旧服务器到期/释放；旧服务器上的 Tailscale 设备可在管理后台删除。
- 备份包保留一份在本地，下次迁移继续用这个流程。
- 若数据目录没备份成功：只能在新服务器重新建号、各设备重新绑定，暂存中的文件会丢失。
