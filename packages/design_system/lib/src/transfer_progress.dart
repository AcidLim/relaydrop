/// 传输进度条：百分比 + 说明文案。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

class TransferProgressBar extends StatelessWidget {
  const TransferProgressBar({
    super.key,
    required this.progress,
    this.label,
    this.detailLabel,
  });

  /// 0.0–1.0；null 表示不确定进度（转圈式线性条）。
  final double? progress;

  /// 主文案，如「正在发送到 天选6 Pro」。
  final String? label;

  /// 副文案，如「3.2 MB / 10 MB」。
  final String? detailLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = progress?.clamp(0.0, 1.0);
    final percent = value == null
        ? null
        : '${(value * 100).toStringAsFixed(0)}%';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (label != null || percent != null)
          Row(
            children: [
              Expanded(
                child: Text(
                  label ?? '',
                  style: theme.textTheme.bodyMedium,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (percent != null)
                Text(percent, style: theme.textTheme.bodyMedium),
            ],
          ),
        const SizedBox(height: RdSpacing.sm),
        ClipRRect(
          borderRadius: BorderRadius.circular(RdRadius.pill),
          child: LinearProgressIndicator(value: value, minHeight: 8),
        ),
        if (detailLabel != null) ...[
          const SizedBox(height: RdSpacing.xs),
          Text(
            detailLabel!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}
