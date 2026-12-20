import 'package:flutter/material.dart';

import '../../../../core/widgets/formatters.dart';
import '../../domain/entities/entities.dart';
import 'command_button.dart';
import 'status_badge.dart';

IconData deviceTypeIcon(DeviceType t) => switch (t) {
      DeviceType.climate => Icons.thermostat,
      DeviceType.airQuality => Icons.air,
      DeviceType.energy => Icons.bolt,
      DeviceType.relay => Icons.toggle_on_outlined,
      DeviceType.sensor => Icons.sensors,
      DeviceType.unknown => Icons.device_unknown,
    };

/// Карточка устройства. StatelessWidget: всё состояние приходит снаружи
/// (device + now), карточка лишь отображает его — проще тестировать,
/// дешевле перестраивать, можно делать const.
class DeviceCard extends StatelessWidget {
  const DeviceCard({
    super.key,
    required this.device,
    required this.now,
    this.onTap,
    this.maxMetrics = 3,
    this.stale = false,
    this.status,
  });

  /// Строка над временем — статус очереди (Lab 12, п. 9). Слот, а не
  /// провайдер внутри: карточка остаётся чистым StatelessWidget.
  final Widget? status;

  /// Нет связи с сервером: статус показан как «Было: …» (Lab 12).
  final bool stale;

  final Device device;
  final DateTime now;
  final VoidCallback? onTap;
  final int maxMetrics;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final metrics = device.readings.values.take(maxMetrics).toList();
    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: t.colorScheme.outlineVariant),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(deviceTypeIcon(device.type), color: t.colorScheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      device.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: t.textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              StatusBadge(status: device.status, stale: stale),
              const SizedBox(height: 8),
              // Показания занимают оставшееся место; лишние строки обрезаются,
              // а не ломают вёрстку (overflow), — строка с временем и реле
              // всегда видна.
              Expanded(
                child: SingleChildScrollView(
                  physics: const NeverScrollableScrollPhysics(),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                    if (metrics.isEmpty)
                      Text('Нет показаний: $noData', style: t.textTheme.bodySmall),
                    for (final r in metrics)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                metricLabel(r.metric),
                                overflow: TextOverflow.ellipsis,
                                style: t.textTheme.bodySmall,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                formatValue(r.value, unit: r.unit),
                                key: ValueKey('value-${device.id}-${r.metric}'),
                                overflow: TextOverflow.ellipsis,
                                style: t.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // Lab 12, п. 9: статус последней команды/настройки из очереди
              ?status,
              Row(
                children: [
                  Icon(Icons.schedule, size: 14, color: t.colorScheme.outline),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      formatAge(device.lastSeen, now),
                      overflow: TextOverflow.ellipsis,
                      style: t.textTheme.labelSmall,
                    ),
                  ),
                  if (device.hasActuator)
                    CommandButton(
                      deviceId: device.id,
                      isOn: device.actuatorOn ?? false,
                      compact: true,
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
