/// 设备卡片：在线状态、平台图标、本机标记。
///
/// 只接收原始字段，不依赖协议模型；图标/文案映射由 features 层完成。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

class DeviceCard extends StatelessWidget {
  const DeviceCard({
    super.key,
    required this.name,
    required this.platformIcon,
    required this.platformLabel,
    required this.online,
    this.isSelf = false,
    this.lastSeenLabel,
    this.selected = false,
    this.onTap,
    this.trailing,
  });

  final String name;
  final IconData platformIcon;
  final String platformLabel;
  final bool online;
  final bool isSelf;

  /// 如「5 分钟前在线」；在线时可为 null（展示「在线」）。
  final String? lastSeenLabel;

  /// 发送页选目标设备时的选中态。
  final bool selected;

  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final statusText = online ? '在线' : (lastSeenLabel ?? '离线');
    return Card(
      color: selected ? scheme.secondaryContainer : null,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(RdRadius.md),
        child: Padding(
          padding: const EdgeInsets.all(RdSpacing.md),
          child: Row(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  CircleAvatar(
                    backgroundColor: scheme.surfaceContainerHighest,
                    foregroundColor: scheme.onSurfaceVariant,
                    child: Icon(platformIcon),
                  ),
                  Positioned(
                    right: -1,
                    bottom: -1,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: online ? RdColors.online : RdColors.offline,
                        shape: BoxShape.circle,
                        border: Border.all(color: scheme.surface, width: 2),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: RdSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            name,
                            style: theme.textTheme.titleMedium,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isSelf) ...[
                          const SizedBox(width: RdSpacing.sm),
                          Chip(
                            label: const Text('本机'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            labelStyle: theme.textTheme.labelSmall,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: RdSpacing.xs),
                    Text(
                      '$platformLabel · $statusText',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      ),
    );
  }
}
