/// 主按钮：全宽可选、加载态禁用重复点击。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

class RdPrimaryButton extends StatelessWidget {
  const RdPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.loading = false,
    this.expanded = false,
  });

  final String label;

  /// null 表示禁用。
  final VoidCallback? onPressed;

  final IconData? icon;

  /// 加载中：显示转圈并禁用点击。
  final bool loading;

  /// 是否撑满可用宽度。
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final button = FilledButton.icon(
      onPressed: loading ? null : onPressed,
      icon: loading
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : (icon == null ? const SizedBox.shrink() : Icon(icon)),
      label: Text(label),
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 48),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(RdRadius.sm),
        ),
      ),
    );
    return expanded ? SizedBox(width: double.infinity, child: button) : button;
  }
}
