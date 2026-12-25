# T08 Android 平台适配 · 完成报告（代码部分）

日期：2026-12-25。状态：**代码完成，未打包、未真机验证**（Lin 明确要求不打包）。
分支：`feat/T08-android-platform`（本地提交，未推送远程、未开 PR，等 Lin 确认）。

## 基线对齐

- T08 worktree 原基线 `30ba3af`（F-01/F-02 之前）；已把主工作区的
  F-01/F-02 修复提交 `aae19a9` cherry-pick 到本分支，新提交号
  `794d7f9`（内容与远程 main 合并提交 `2b2fc117` 等价；本地无
  GitHub 凭证、未 fetch，不假装与远程同步）。
- 远程已有 `feat/T08-android-platform` 分支保存了三个 Kotlin 文件
  与旧版 HANDOFF；本地这四个文件此前是未跟踪状态，本次随 T08
  提交一并纳入。推送时本地分支与远程同名分支历史不同，
  需要 Lin 确认后处理（预计以本地为准 force-with-lease 或改名），
  本次未推送。

## 六项完成情况

### a. 分享 Intent + SAF 文件选择
- Manifest 增加 SEND / SEND_MULTIPLE（`*/*`）intent-filter，
  MainActivity `singleTop` 接收：冷启动走 `initialShare`
  （拷贝未完成时 Dart 调用会排队等结果），运行中走 `onShare`
  事件；未绑定时 Dart 侧暂存分享，绑定成功后自动带入发送页。
- content URI 由 `IncomingFiles.kt` 流式（64 KiB 缓冲）落到应用
  私有 `filesDir/relaydrop_incoming/<uuid>/<清洗后展示名>`，
  大小以实际拷贝字节数为准；纯文本分享落成 `shared-text.txt`。
  为什么拷贝：传输 isolate 与续传凭据只认本地路径，content URI
  临时授权在进程被杀后不保证还在。代价是多一份磁盘副本：
  发送成功后删除并移出发送列表，过期（30 天）启动时清理。
- SAF 选择器 `ACTION_OPEN_DOCUMENT`（多选可控），选中文件走
  同一条 incoming 流式落盘；取消返回空列表，单个文件读不到
  跳过、全失败才报错。Dart 侧 `AndroidFilePicker` /
  `AndroidShareIntent` 实现 platform_api 接口，providers 注入。

### b. 前台服务 + 通知
- `TransferForegroundService`（dataSync 类型，Manifest 声明
  `FOREGROUND_SERVICE` + `FOREGROUND_SERVICE_DATA_SYNC`）；
  Dart `AndroidBackgroundKeeper` 引用计数，并发传输只起一个
  服务、最后一个结束才停；进度只在百分比变化时更新通知。
- 发送/接收在 providers 接线：开始申请保活，进度回调更新
  前台通知，完成/失败发事件通知（新文件到达也发，点开进
  收件箱；完成点开进记录/收件箱）。
- 通知权限 Android 13+ 在绑定成功后申请；被拒时通知静默
  降级，传输与全部功能不受影响。通知「取消」动作经通道
  回调 Dart 取消对应上传/下载任务。
- 已有三文件的审查修正：通知 ID 掩码扩大防撞号、取消动作
  PendingIntent requestCode 错开、安全存储 AAD 绑定键名且
  密钥失效时删别名重试（不再永久写失败）、前台服务启动走
  `startForegroundService` 合法路径、UPDATE/STOP 在服务未跑
  时不硬拉起、Android 15 dataSync 超时 `onTimeout` 停服、
  弃用的通知 Action 图标构造换 `Icon.createWithResource`。

### c. 接收落盘
- 主流程不变：应用私有暂存目录 `.part` 续传 + 哈希校验 + ack，
  全部成功后 `DownloadPublisher.kt` 流式发布到用户可见的
  「下载/RelayDrop」：API 29+ 走 MediaStore Downloads
  （IS_PENDING 写完才公开，无需存储权限），API 28- 走应用
  专属外部 Download/RelayDrop。
- 重名策略：发布前查同目录同名，冲突自动加 ` (1)`、` (2)`
  后缀，永不覆盖。发布失败保留暂存文件、位置说明回退暂存
  目录，不把已 ack 的下载报成失败。
- platform_api 的 `AndroidDownloadSink` 适配同步提供
  （暂存流式写入 → complete 发布 → abort 清理），与 Linux
  实现同一接口契约。设置页 Android 显示「下载/RelayDrop」。

### d. token 安全存储
- `SecureKeyValueStore.kt`：AndroidKeyStore AES-256-GCM
  （等效 EncryptedSharedPreferences，不引入已弃用的
  security-crypto），密文存 MODE_PRIVATE SharedPreferences，
  AAD 绑定键名，解密失败删条目按未绑定处理，日志不打印键值。
- Manifest `allowBackup=false` + `backup_rules.xml`（API 30-）
  与 `data_extraction_rules.xml`（API 31+ 云备份/设备迁移）
  全域排除，绑定信息不进备份。
- Dart `AndroidSecureStorage` 接线 providers；旧 T07 文件版
  凭证首次读取自动迁移进 Keystore 并删旧条目，升级不丢绑定。
- 顺带补上 release Manifest 此前缺失的 `INTERNET` 权限
  （此前只有 debug/profile 清单有，release 版会连不上网）。

### e. 电池优化引导与后台恢复
- 绑定成功后若未加白名单且从未提示过，弹一次说明引导，
  「去设置」拉起系统忽略电池优化申请页；设置页保留常驻
  入口并显示当前状态。拒绝不影响功能。
- 后台被杀恢复靠现有 core 能力：上传续传凭据（pending
  upload，incoming 副本路径在内）+ 下载 `.part` 残片，
  下次打开提示续传/续下。**限制（如实标注）**：不做
  WorkManager 式自动后台续传，进程被杀后传输不会自己
  继续，需用户打开 App；incoming 副本 30 天清理后超期
  续传会提示重新选择文件；前台服务通知同时只展示一个
  任务（并发时展示最新任务，取消动作针对展示中任务）。

### f. Dart Android 实现与注入
- `client/lib/platform/android/`：`android_channel.dart`
  （通道枢纽+事件缓冲+纯函数）、`android_secure_storage.dart`、
  `android_notifier.dart`（Notifier+BackgroundKeeper）、
  `android_files.dart`（FilePicker/ShareIntent/DownloadSink/
  发布器）、`android_integration.dart`（分享/通知点击/取消
  glue+电池引导）、`android_platform.dart`（桶文件）。
- providers 按平台注入（Android/Linux/通用三路），app.dart
  启动 Android 集成；设置页加 Android 段（保存位置、电池
  优化、凭证存储说明）——此文件超出 T08 原所有权清单，
  为电池引导入口与保存位置文案所必需，已最小化改动。
- 未改 `docs/protocol.md`、服务端、core/features 业务逻辑；
  无新增第三方依赖（Kotlin 全用系统 API，Dart 只用已有
  path_provider/platform_api）。

## 通道契约对照（Dart ↔ Kotlin 逐项核对）

通道名两侧一致：`com.relaydrop/platform`（脚本提取对照，
Dart 调用 17 个方法 Kotlin 全部处理，Kotlin 3 个事件
Dart 全部处理，无缺失）。

| Dart → Kotlin | 参数 | 返回 |
|---|---|---|
| ready | - | null |
| secureRead / secureDelete | {key} | String? / null |
| secureWrite | {key, value} | null |
| requestNotificationPermission | - | bool |
| showNotification | {id,title,body,payload} | null |
| cancelNotification | {id} | null |
| startTransferService / updateTransferService | {taskId,title,body,progress,payload} | null |
| stopTransferService | - | null |
| pickFiles | {allowMultiple} | [{path,name,size,mime}] |
| initialShare | - | {files:[...],text} 或 null |
| initialNotificationPayload | - | String? |
| publishDownload | {path,name,mime} | {name,locationLabel} |
| isIgnoringBatteryOptimizations | - | bool |
| requestIgnoreBatteryOptimizations | - | bool |
| cleanupIncoming | {maxAgeDays} | int |

| Kotlin → Dart 事件 | 参数 |
|---|---|
| onShare | {files:[{path,name,size,mime}], text} |
| onNotificationTap | {payload}（inbox/send/sent） |
| onTransferCancel | {taskId} |

API 级别守卫：通知渠道 API 26+、FGS 类型参数 API 29+、
MediaStore Downloads/IS_PENDING API 29+（以下走外部专属
目录）、通知运行时权限 API 33+、dataSync 超时回调 API 35
（低版本不调用）、KeyGenParameterSpec API 23+。
权限清单：INTERNET、POST_NOTIFICATIONS、FOREGROUND_SERVICE、
FOREGROUND_SERVICE_DATA_SYNC、REQUEST_IGNORE_BATTERY_OPTIMIZATIONS；
无存储权限。服务 `exported=false` + `foregroundServiceType=dataSync`；
Activity 分享过滤器含 DEFAULT 类别。

## 验证方式与结果（实际运行）

- `flutter pub get --offline` 成功（离线依赖齐全，未联网）。
- `flutter analyze --no-pub`：**No issues found**。
- `flutter test --no-pub`（全量）：**54 passed, 1 skipped**
  （skip 为既有真服务器测试）；新增
  `client/test/android_platform_test.dart` 14 项全过：
  载荷解析/路由/进度/电池决策、安全存储通道与旧凭证迁移、
  通知与点击回传、保活引用计数与进度去重、SAF 解析、
  分享缓冲与冷启动消费、DownloadSink 发布/中止、集成
  启动顺序与电池通道。
- Kotlin 静态类型检查（不打包、不走 Gradle）：用本机现成
  kotlin-compiler-embeddable 2.3.20 对全部 6 个 .kt 文件
  以 android-36 android.jar + flutter.jar 为 classpath 编译
  到 /tmp（R 与 LifecycleOwner 用 /tmp 桩补齐，桩不进仓库）：
  **零错误零警告**。这只证明类型/API 引用成立，
  不等于 Gradle 构建通过。
- Manifest 与两个备份规则 XML 经 XML 解析校验通过；
  通道方法/事件对照脚本结果无缺失（见上表）。

## 未验证项（如实标注）

- **APK/AAB 未打包**（按 Lin 要求，未运行 flutter build /
  gradle 构建，未处理本机 Java/Gradle 代理）。
- **真机未验证**：分享入口、SAF、前台保活、通知权限、
  MediaStore 发布、电池引导均未在 REDMI K80 Ultra 上跑过。
- **Kotlin 未经 Gradle 编译**：仅上述 embeddable 编译器
  静态类型检查；Gradle 插件/资源链接/R 生成/混淆均未验。
- 已知限制：见 e 节（无自动后台续传、incoming 30 天清理、
  前台通知单任务展示）；SAF 选择器打开期间 Activity 被
  系统回收时 Dart 侧 pickFiles 可能悬挂（极端情况）；
  分享/SAF 副本多占一份磁盘空间（发送成功即删）。

## 真机验收清单（打包后在 K80 Ultra 上逐项验）

1. 安装打开，绑定服务器（确认 release 网络通、token 进
   Keystore，杀进程重开仍绑定）。
2. 相册/文件管理器分享单文件、多文件、纯文本到 RelayDrop，
   冷启动与运行中各一次，未绑定状态分享一次（绑定后带入）。
3. 发送页 SAF 选择文件发送成功；大文件发送中切后台、
   锁屏，进度通知持续、传输不中断；通知「取消」可取消。
4. 电脑发文件到手机：新文件通知到达、点开进收件箱；
   接收后文件出现在「下载/RelayDrop」，同名再收自动
   加后缀不覆盖；拒收/断网重试表现正常。
5. 拒绝通知权限后发送/接收仍可用；电池优化引导弹窗、
   设置页入口与状态显示正确。
6. 传输中划掉最近任务、杀进程后重开：上传提示续传、
   下载 .part 续下，不假装还在传。
7. 系统备份/换机迁移不带走绑定（重装后需重新绑定）。

## 改动文件清单

新增：
- client/lib/platform/android/{android_channel,android_files,
  android_integration,android_notifier,android_platform,
  android_secure_storage}.dart
- client/android/.../IncomingFiles.kt、DownloadPublisher.kt
- client/android/app/src/main/res/xml/{backup_rules,
  data_extraction_rules}.xml
- client/test/android_platform_test.dart
- HANDOFF-T08.md（本报告）

修改：
- client/android/app/src/main/AndroidManifest.xml
- client/android/.../MainActivity.kt（通道宿主全量接线）
- client/android/.../RelayDropNotifications.kt、
  SecureKeyValueStore.kt、TransferForegroundService.kt
  （此前未跟踪的已有文件，审查修正后纳入）
- client/lib/app/providers.dart（Android 注入与传输接线）
- client/lib/app/app.dart（启动 Android 集成）
- client/lib/features/settings/settings_page.dart
  （Android 段，见 f 节说明）
