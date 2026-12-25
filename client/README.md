# client — Flutter App（组装层）

T01 仅放 `pubspec.yaml` 占位与本说明；Flutter 工程初始化、路由、主题装配、
依赖注入（composition root）与 features 页面由 **T04** 完成，平台实现由 T08/T09 注入。

规划布局（见 AGENT.md）：

```
lib/
├── app/        # 路由、主题装配、依赖注入（composition root）
└── features/   # devices / send / inbox / settings 页面
```

依赖规则：features → core_domain → 接口；核心层（packages/core_*）
禁止 import Flutter UI 与平台插件；业务代码禁止 `if (isAndroid)` 式分支。
