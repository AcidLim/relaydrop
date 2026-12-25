# design_system

设计令牌与通用组件（Flutter 包，T04 实现）：

- 令牌：`RdColors`（种子色/在线/离线/警告）、`RdSpacing`、`RdRadius`、
  `RdBreakpoints`（窄屏底部导航 / 宽屏侧边栏的断点）
- 主题：`RdTheme.light()` / `RdTheme.dark()`（Material 3，深浅色）
- 组件：`DeviceCard`、`TransferProgressBar`、`EmptyState`、
  `RdPrimaryButton`、`WarningBanner`

组件只接收原始字段，不依赖协议模型；视觉走简洁工具风。
