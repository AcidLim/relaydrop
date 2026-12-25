/// 绑定流程页：服务器地址/账号/密码/设备名，含明文 HTTP 警告。
///
/// T04 为假流程：校验表单后只更新本地绑定状态，不发请求、不保存密码
/// （真流程：先 GET server-info，再 POST auth/bind，见协议 §2/§3.1）。
library;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';

class BindingPage extends ConsumerStatefulWidget {
  const BindingPage({super.key});

  @override
  ConsumerState<BindingPage> createState() => _BindingPageState();
}

class _BindingPageState extends ConsumerState<BindingPage> {
  final _formKey = GlobalKey<FormState>();
  final _serverController =
      TextEditingController(text: 'https://relay.example.com');
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _deviceNameController = TextEditingController(text: 'REDMI K80 Ultra');
  bool _obscurePassword = true;

  @override
  void initState() {
    super.initState();
    _serverController.addListener(_onServerChanged);
  }

  @override
  void dispose() {
    _serverController.removeListener(_onServerChanged);
    _serverController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _deviceNameController.dispose();
    super.dispose();
  }

  void _onServerChanged() => setState(() {});

  /// 明文 HTTP 且不是本机地址时警告（AGENT.md §7：内网/Tailscale 场景
  /// 允许，但必须显式提示）。
  bool get _showHttpWarning {
    final uri = Uri.tryParse(_serverController.text.trim());
    if (uri == null || uri.scheme != 'http') return false;
    const localHosts = {'localhost', '127.0.0.1', '::1'};
    return !localHosts.contains(uri.host);
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    ref.read(bindingProvider.notifier).bind(
          serverUrl: _serverController.text.trim(),
          username: _usernameController.text.trim(),
          deviceName: _deviceNameController.text.trim(),
        );
    // 密码只在绑定时用一次，提交后立即清空，永不落盘。
    _passwordController.clear();
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('绑定成功（演示，未调用服务器）')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('绑定设备')),
      body: Center(
        child: ConstrainedBox(
          constraints:
              const BoxConstraints(maxWidth: RdBreakpoints.contentMaxWidth),
          child: Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.all(RdSpacing.md),
              children: [
                Text(
                  '填写自托管服务器地址与账号，把本机绑定到账号。'
                  '绑定后同账号的设备互相可见。',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: RdSpacing.lg),
                TextFormField(
                  controller: _serverController,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'https://relay.example.com',
                    prefixIcon: Icon(Icons.dns_outlined),
                  ),
                  validator: (value) {
                    final text = value?.trim() ?? '';
                    final uri = Uri.tryParse(text);
                    if (uri == null ||
                        !uri.hasScheme ||
                        (uri.scheme != 'http' && uri.scheme != 'https') ||
                        uri.host.isEmpty) {
                      return '请输入 http(s):// 开头的服务器地址';
                    }
                    return null;
                  },
                ),
                if (_showHttpWarning) ...[
                  const SizedBox(height: RdSpacing.sm),
                  const WarningBanner(
                    message: '这是明文 HTTP 连接：账号密码与文件内容在传输中'
                        '不加密。仅建议在可信内网或 Tailscale 等隧道中使用。',
                  ),
                ],
                const SizedBox(height: RdSpacing.md),
                TextFormField(
                  controller: _usernameController,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '账号',
                    prefixIcon: Icon(Icons.person_outline),
                  ),
                  validator: (value) =>
                      (value?.trim().isEmpty ?? true) ? '请输入账号' : null,
                ),
                const SizedBox(height: RdSpacing.md),
                TextFormField(
                  controller: _passwordController,
                  obscureText: _obscurePassword,
                  decoration: InputDecoration(
                    labelText: '密码',
                    helperText: '密码只在绑定时使用一次，不会保存在本机',
                    prefixIcon: const Icon(Icons.lock_outline),
                    suffixIcon: IconButton(
                      tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
                      icon: Icon(
                        _obscurePassword
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                      onPressed: () {
                        setState(() => _obscurePassword = !_obscurePassword);
                      },
                    ),
                  ),
                  validator: (value) =>
                      (value?.isEmpty ?? true) ? '请输入密码' : null,
                ),
                const SizedBox(height: RdSpacing.md),
                TextFormField(
                  controller: _deviceNameController,
                  decoration: const InputDecoration(
                    labelText: '设备名',
                    helperText: '其他设备上看到的名字，1–64 字符',
                    prefixIcon: Icon(Icons.devices_outlined),
                  ),
                  validator: (value) {
                    final text = value?.trim() ?? '';
                    if (text.isEmpty || text.length > 64) {
                      return '设备名需为 1–64 字符';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: RdSpacing.lg),
                RdPrimaryButton(
                  label: '绑定',
                  icon: Icons.link_outlined,
                  expanded: true,
                  onPressed: _submit,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
