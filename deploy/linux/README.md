# RelayDrop Linux 客户端：构建与打包

目标环境：CachyOS + Wayland（Umbriel/Noctalia），其他 Linux 桌面同理。

## 从源码构建（可复现）

前置：Flutter SDK（stable）、`clang cmake ninja pkg-config libgtk-3-dev`
（Arch/CachyOS：`sudo pacman -S clang cmake ninja pkgconf gtk3`，
Flutter 用官方 tarball 或 AUR 包均可）。

```bash
cd client
flutter pub get
flutter build linux --release
# 成品 bundle：
./build/linux/x64/release/bundle/relaydrop
```

bundle 必须整体同目录运行（可执行文件按相对路径找 `lib/`、`data/`），
不要只拷单个二进制。

运行时可选增强（没有也能用，自动降级）：

| 能力 | 需要 | 缺失时降级 |
|---|---|---|
| 托盘 | StatusNotifierWatcher（Waybar/KDE/GNOME appindicator 扩展等） | 普通窗口模式，关窗即退出 |
| 桌面通知 | org.freedesktop.Notifications（mako/dunst/GNOME/KDE 等） | 静默无通知，收件箱角标照常 |
| 文件选择 | xdg-desktop-portal（+ 对应 backend） | 路径填写对话框 |
| token 存储 | libsecret 的 `secret-tool` + Secret Service（gnome-keyring/KWallet） | 应用私有目录 0600 文件 |
| 开机自启 | XDG autostart（绝大多数桌面支持） | 设置开关写文件但不生效 |

## 打包方式一：Arch/CachyOS PKGBUILD（草案）

见同目录 `PKGBUILD`。把 Flutter bundle 装到 `/opt/relaydrop`、
软链 `/usr/bin/relaydrop`、安装 `.desktop` 到
`/usr/share/applications/`。草案未在 Arch 上实测；上 AUR 前需补
正式图标、版本 tag 与 sha256、`.SRCINFO`。

## 打包方式二：AppImage（说明，未落地）

思路：把 release bundle 做成 AppDir，`AppRun` 软链到 `relaydrop`，
根目录放 `com.relaydrop.RelayDrop.desktop` 与图标，再用
`appimagetool` 打包。注意两点：

- GTK3 依赖系统库，AppImage 里不要打包 gtk3 本身（与宿主
  Wayland/主题集成会出问题），目标机器需装 gtk3；
- 托盘/通知/portal/Secret Service 都走 session D-Bus，
  AppImage 沙盒外运行不受影响。

当前首要用户是作者本人的 CachyOS，PKGBUILD 路线更贴合；
AppImage 等有跨发行版分发需求时再做。

## 桌面集成说明

- 应用 ID：`com.relaydrop.RelayDrop`；二进制名 `relaydrop`；
  `.desktop` 文件名须与应用 ID 一致（通知、任务栏归组靠它）。
- 图标：仓库暂无正式图标，`.desktop`/托盘/通知暂用系统主题
  图标 `send-to`。图标落地后三处一起改 `relaydrop` 并随包安装。
- 关窗行为：默认「关窗最小化到托盘」开（设置可关），但仅当
  托盘可用时拦截；无托盘时关窗即退出，不会出现关不掉/找不到的窗口。
- 开机自启：设置开关写 `~/.config/autostart/relaydrop.desktop`，
  自启时正常显示窗口（暂不支持静默启动到托盘）。
- 接收目录：默认 `~/Downloads/RelayDrop`，设置里可改
  （存 `~/.config/relaydrop/settings.json`）。
- token：优先 Secret Service，降级 0600 文件；设置页「凭证存储」
  显示当前实际后端。`RELAYDROP_SECRET_SERVICE=off` 可强制文件后端。
