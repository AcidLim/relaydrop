# client — Flutter App（组装层）

T04 产出：Flutter 工程（Android + Linux）、自适应导航
（窄屏底部导航 / 宽屏侧边栏）、设备/发送/收件箱/设置四主页面 +
绑定页，全部假数据，不接真 API。

```
lib/
├── main.dart          # 入口（ProviderScope）
├── app/               # 主题装配、自适应导航壳、composition root（providers）
│                      # 与 platform_api 假实现（fake_platform.dart）
├── demo/              # 假数据模型（形状对齐 docs/protocol.md）与假数据集中处
├── features/          # devices / send / inbox / settings / binding 页面
└── shared/            # 格式化、平台图标映射
```

说明：

- 假数据集中在 `lib/demo/fake_data.dart`，providers 在
  `lib/app/providers.dart`；T07 接真 API 时只替换数据来源。
- `core_protocol` / `core_domain` / `core_transfer`（T05 并行开发）
  暂未启用 path 依赖，`pubspec.yaml` 中留注释，T07 启用。
- platform_api 的 Android/Linux 真实现由 T08/T09 注入 composition root。
- 依赖规则：业务代码禁止 `if (isAndroid)` 式平台分支，
  差异走接口与布局层（见 AGENT.md）。

运行（需 Flutter SDK）：

```bash
flutter pub get
flutter analyze
flutter test
flutter run -d linux   # 或 Android 设备
```
