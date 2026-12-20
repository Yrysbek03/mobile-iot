import 'package:flutter/material.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/entities/entities.dart';

/// Статус = цвет + иконка + текст (не только цвет: дальтонизм, ч/б экран,
/// скринридер).
class StatusBadge extends StatelessWidget {
  const StatusBadge({super.key, required this.status, this.large = false, this.stale = false});

  final DeviceStatus status;
  final bool large;

  /// Lab 12: нет связи с сервером — статус из кеша мог устареть. Не врать
  /// «В сети»: серый цвет и «Было: …».
  final bool stale;

  @override
  Widget build(BuildContext context) {
    final color = stale ? Theme.of(context).colorScheme.outline : context.statusColors.of(status);
    final label = stale ? 'Было: ${statusLabel(status).toLowerCase()}' : statusLabel(status);
    return Semantics(
      label: 'Статус: $label',
      excludeSemantics: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: large ? 12 : 8, vertical: large ? 6 : 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: color.withValues(alpha: 0.6)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(stale ? Icons.history : statusIcon(status), size: large ? 20 : 14, color: color),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: (large
                        ? Theme.of(context).textTheme.labelLarge
                        : Theme.of(context).textTheme.labelSmall)
                    ?.copyWith(color: color, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
