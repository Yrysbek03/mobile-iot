import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/di/providers.dart';
import '../../../../core/errors/app_failure.dart';
import '../../../../core/widgets/connection_indicator.dart';
import '../../../../core/widgets/formatters.dart';
import '../../../../core/widgets/state_views.dart';
import '../../domain/entities/entities.dart';
import '../controllers/devices_providers.dart';
import '../controllers/visibility_registry.dart';
import '../../../sync/presentation/sync_providers.dart';
import '../../../sync/presentation/sync_widgets.dart';
import '../widgets/command_button.dart';
import '../widgets/live_chart.dart';
import '../widgets/status_badge.dart';

/// Через маршрут передаётся ТОЛЬКО id (а не объект): deep link и
/// восстановление процесса работают, данные всегда свежие из репозитория.
class DeviceDetailScreen extends ConsumerStatefulWidget {
  const DeviceDetailScreen({super.key, required this.deviceId});
  final String deviceId;

  @override
  ConsumerState<DeviceDetailScreen> createState() => _DeviceDetailScreenState();
}

class _DeviceDetailScreenState extends ConsumerState<DeviceDetailScreen> {
  late final VisibilityRegistry _registry = ref.read(visibilityRegistryProvider);

  @override
  void initState() {
    super.initState();
    _registry.focus(widget.deviceId); // подписка только на это устройство
  }

  @override
  void dispose() {
    _registry.unfocus(widget.deviceId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(deviceByIdProvider(widget.deviceId));
    final title = async.valueOrNull?.name ?? 'Устройство';
    return Scaffold(
      appBar: AppBar(
        title: Text(title, overflow: TextOverflow.ellipsis),
        actions: [
          const ConnectionIndicator(),
          if (async.hasValue)
            IconButton(
              tooltip: 'Настройки устройства',
              icon: const Icon(Icons.tune),
              onPressed: () => context.go('/devices/${widget.deviceId}/settings'),
            ),
        ],
      ),
      body: async.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) {
          if (e is NotFoundFailure) {
            return EmptyView(
              icon: Icons.search_off,
              title: 'Устройство «${widget.deviceId}» не найдено',
              hint: 'Возможно, оно удалено или у вас нет к нему доступа.',
              action: FilledButton(
                onPressed: () => context.go('/devices'),
                child: const Text('К списку устройств'),
              ),
            );
          }
          return ErrorView(
            error: e,
            onRetry: () => ref.invalidate(deviceByIdProvider(widget.deviceId)),
          );
        },
        data: (d) => _DetailBody(device: d),
      ),
    );
  }
}

class _DetailBody extends ConsumerWidget {
  const _DetailBody({required this.device});
  final Device device;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context);
    final readings = device.readings.values.toList();
    final chartMetric = readings.isNotEmpty ? readings.first.metric : 'temperature';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            StatusBadge(status: device.status, large: true, stale: ref.watch(serverUnreachableProvider)),
            Text('Обновлено: ${formatAge(device.lastSeen, DateTime.now())}',
                style: t.textTheme.bodyMedium),
          ],
        ),
        const SizedBox(height: 16),
        if (readings.isEmpty)
          Text('Показаний нет ($noData)', style: t.textTheme.bodyLarge)
        else
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final r in readings)
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 140, maxWidth: 260),
                  child: Card(
                    elevation: 0,
                    color: t.colorScheme.surfaceContainerHighest,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(metricLabel(r.metric), style: t.textTheme.labelLarge),
                          const SizedBox(height: 4),
                          Text(
                            formatValue(r.value, unit: r.unit),
                            style: t.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        const SizedBox(height: 16),
        if (device.hasActuator) ...[
          Text('Управление', style: t.textTheme.titleMedium),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: CommandButton(deviceId: device.id, isOn: device.actuatorOn ?? false),
          ),
          const SizedBox(height: 8),
        ],
        // Lab 12, п. 9: последняя команда/настройка из очереди с «Отменить/Повторить»
        OutboxStatusLine(deviceId: device.id),
        const SizedBox(height: 8),
        LiveChart(deviceId: device.id, metric: chartMetric),
        const SizedBox(height: 16),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.tonalIcon(
              key: const ValueKey('open-analytics'),
              onPressed: () => context.go('/devices/${device.id}/analytics'),
              icon: const Icon(Icons.insights),
              label: const Text('Аналитика'),
            ),
            OutlinedButton.icon(
              onPressed: () => context.go('/devices/${device.id}/history'),
              icon: const Icon(Icons.history),
              label: const Text('История'),
            ),
            OutlinedButton.icon(
              onPressed: () => context.go('/devices/${device.id}/settings'),
              icon: const Icon(Icons.settings),
              label: const Text('Настройки'),
            ),
          ],
        ),
      ],
    );
  }
}
