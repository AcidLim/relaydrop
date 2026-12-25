/// 绑定流程页：服务器地址/账号/密码/设备名，接真接口。
///
/// 流程：地址校验 → 明文 HTTP 非本机时警告并要求确认 →
/// server-info 协商（服务层）→ POST auth/bind → token 存安全存储。
/// 密码只在绑定时用一次，提交后立即清空、永不落盘。
library;

import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../data/error_messages.dart';
import '../../data/relaydrop_service.dart';
import '../../platform/local_files.dart';

class BindingPage extends ConsumerStatefulWidget {
  const BindingPage({super.key});

  @override
  ConsumerState<BindingPage> createState() => _BindingPageState();
}

class _BindingPageState extends ConsumerState<BindingPage> {
  final _formKey = GlobalKey<FormState>();
  final _serverController = TextEditingController();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _deviceNameController = TextEditingController();
  bool _obscurePassword = true;
  bool _submitting = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    // 重新绑定时预填已有信息；首次绑定设备名给平台默认值。
    final binding = ref.read(sessionProvider).value?.binding;
    _serverController.text = binding?.serverUrl ?? '';
    _usernameController.text = binding?.username ?? '';
    _deviceNameController.text = binding?.deviceName ?? defaultDeviceName();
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

  /// 明文 HTTP 且不是本机地址时警告（AGENT.md §7）。
  bool get _showHttpWarning {
    final uri = Uri.tryParse(_serverController.text.trim());
    return uri != null && isInsecureRemoteUrl(uri);
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    if (_showHttpWarning) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('使用明文 HTTP 连接？'),
          content: const Text(
            '账号密码与文件内容在传输中不加密，同一网络里的人可能截获。'
            '仅建议在可信内网或 Tailscale 等隧道中使用。确定继续绑定吗？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('仍要绑定'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() {
      _submitting = true;
      _errorMessage = null;
    });
    try {
      await ref.read(sessionProvider.notifier).bind(
            serverUrl: _serverController.text.trim(),
            username: _usernameController.text.trim(),
            password: _passwordController.text,
            deviceName: _deviceNameController.text.trim(),
          );
      _passwordController.clear();
      if (!mounted) return;
      // 从设置页推入时返回；作为首页时会话状态已切换到主界面。
      if (Navigator.of(context).canPop()) Navigator.of(context).pop();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('绑定成功')));
    } catch (error) {
      if (!mounted) return;
      setState(() => _errorMessage = userMessageForError(error));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final notice = ref.watch(sessionProvider).value?.notice;
    final isRebind = ref.watch(sessionProvider).value?.isBound ?? false;
    return Scaffold(
      appBar: AppBar(title: Text(isRebind ? '重新绑定' : '绑定设备')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: RdBreakpoints.contentMaxWidth,
          ),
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
                if (notice != null) ...[
                  const SizedBox(height: RdSpacing.md),
                  WarningBanner(message: notice),
                ],
                if (_errorMessage != null) ...[
                  const SizedBox(height: RdSpacing.md),
                  WarningBanner(
                    message: _errorMessage!,
                    icon: Icons.error_outline,
                  ),
                ],
                const SizedBox(height: RdSpacing.lg),
                TextFormField(
                  controller: _serverController,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enabled: !_submitting,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'https://relay.example.com',
                    helperText: '可填域名、内网 IP 或 Tailscale 地址，可带端口',
                    prefixIcon: Icon(Icons.dns_outlined),
                  ),
                  validator: (value) {
                    try {
                      normalizeServerUrl(value ?? '');
                      return null;
                    } on FormatException catch (e) {
                      return e.message;
                    }
                  },
                ),
                if (_showHttpWarning) ...[
                  const SizedBox(height: RdSpacing.sm),
                  const WarningBanner(
                    message: '这是明文 HTTP 连接：账号密码与文件内容在传输中'
                        '不加密。仅建议在可信内网或 Tailscale 等隧道中使用，'
                        '提交时还会再确认一次。',
                  ),
                ],
                const SizedBox(height: RdSpacing.md),
                TextFormField(
                  controller: _usernameController,
                  autocorrect: false,
                  enabled: !_submitting,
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
                  enabled: !_submitting,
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
                  enabled: !_submitting,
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
                  label: _submitting ? '正在绑定…' : '绑定',
                  icon: Icons.link_outlined,
                  expanded: true,
                  loading: _submitting,
                  onPressed: _submitting ? null : _submit,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
