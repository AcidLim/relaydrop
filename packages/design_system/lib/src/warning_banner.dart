/// 警告横幅（如明文 HTTP 连接警告）。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

class WarningBanner extends StatelessWidget {
  const WarningBanner({super.key, required this.message, this.icon});

  final String message;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(RdSpacing.md),
      decoration: BoxDecoration(
        color: RdColors.warning.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(RdRadius.sm),
        border: Border.all(color: RdColors.warning.withValues(alpha: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon ?? Icons.warning_amber_outlined, color: RdColors.warning),
          const SizedBox(width: RdSpacing.sm),
          Expanded(child: Text(message, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}
