import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/di/providers.dart';
import '../../../../core/errors/app_failure.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../../core/widgets/connection_indicator.dart';
import '../../../../core/widgets/state_views.dart';
import '../../../ble/data/ble_telemetry_source.dart';
import '../../../provisioning/presentation/provisioning_controller.dart';
import '../../domain/entities/entities.dart';
import '../controllers/devices_providers.dart';
import '../../../sync/presentation/sync_providers.dart';
import '../../../sync/presentation/sync_widgets.dart';
import '../widgets/device_card.dart';
import '../widgets/grid_helpers.dart';

class DeviceListScreen extends ConsumerWidget {
  const DeviceListScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Устройства'),
        actions: [
          IconButton(
            key: const ValueKey('open-ble'),
            tooltip: 'Локальное подключение (BLE)',
            icon: const Icon(Icons.bluetooth),
            onPressed: () => context.go('/settings/ble'),
          ),
          const ConnectionIndicator(),
        ],
      ),
      body: const Column(
        children: [
          PendingProvisioningBanner(),
          _SearchAndFilter(),
          Expanded(child: _DevicesBody()),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('add-device'),
        onPressed: () => context.go('/devices/add'),
        icon: const Icon(Icons.qr_code_scanner),
        label: const Text('Добавить'),
      ),
    );
  }
}

/// Lab 10: приложение закрыли посреди добавления — предложить доделать claim.
class PendingProvisioningBanner extends ConsumerWidget {
  const PendingProvisioningBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = ref.watch(pendingProvisioningProvider).valueOrNull;
    if (p == null) return const SizedBox.shrink();
    return MaterialBanner(
      key: const ValueKey('pending-provisioning'),
      leading: const Icon(Icons.hourglass_bottom),
      content: const Text('Добавление устройства не завершено: Wi-Fi передан, '
          'осталось привязать устройство к аккаунту.'),
      actions: [
        TextButton(
          onPressed: () async {
            await ref.read(pendingProvisioningStoreProvider).clear();
            ref.invalidate(pendingProvisioningProvider);
          },
          child: const Text('Отменить'),
        ),
        TextButton(
          onPressed: () => context.go('/devices/add?resume=1'),
          child: const Text('Завершить'),
        ),
      ],
    );
  }
}

class _SearchAndFilter extends ConsumerWidget {
  const _SearchAndFilter();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = ref.watch(statusFilterProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Column(
        children: [
          TextField(
            key: const ValueKey('search-field'),
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: 'Поиск по имени или id',
              isDense: true,
            ),
            onChanged: (v) => ref.read(searchQueryProvider.notifier).state = v,
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final s in DeviceStatus.values)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: FilterChip(
                      avatar: Icon(statusIcon(s), size: 16, color: context.statusColors.of(s)),
                      label: Text(statusLabel(s)),
                      selected: selected.contains(s),
                      onSelected: (on) {
                        final next = {...selected};
                        on ? next.add(s) : next.remove(s);
                        ref.read(statusFilterProvider.notifier).state = next;
                      },
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DevicesBody extends ConsumerWidget {
  const _DevicesBody();

  Future<void> _refresh(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(deviceRepositoryProvider).refresh();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(asFailure(e).userMessage)));
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(devicesProvider);
    final query = ref.watch(searchQueryProvider);
    final filter = ref.watch(statusFilterProvider);

    final Widget content = async.when(
      skipLoadingOnRefresh: true,
      loading: () => const DeviceGridSkeleton(key: ValueKey('state-loading')),
      error: (e, _) => ErrorView(
        error: e,
        onRetry: () => _refresh(context, ref),
      ),
      data: (snap) {
        final visible = applyFilter(snap.devices, query, filter);
        final Widget list;
        if (snap.devices.isEmpty) {
          list = _ScrollableCenter(
            child: EmptyView(
              title: 'Устройств пока нет',
              hint: 'Добавьте устройство или потяните вниз, чтобы обновить.',
              action: OutlinedButton.icon(
                onPressed: () => _refresh(context, ref),
                icon: const Icon(Icons.refresh),
                label: const Text('Обновить'),
              ),
            ),
          );
        } else if (visible.isEmpty) {
          list = _ScrollableCenter(
            child: EmptyView(
              icon: Icons.filter_alt_off,
              title: 'Ничего не найдено',
              hint: 'Измените запрос или сбросьте фильтр статусов.',
              action: TextButton(
                onPressed: () {
                  ref.read(statusFilterProvider.notifier).state = {};
                  ref.read(searchQueryProvider.notifier).state = '';
                },
                child: const Text('Сбросить фильтр'),
              ),
            ),
          );
        } else {
          list = _DeviceGrid(devices: visible);
        }
        return Column(
          key: const ValueKey('state-data'),
          children: [
            if (snap.fromCache && !ref.watch(serverUnreachableProvider))
              OfflineBanner(
                message: 'Нет связи с сервером. Показаны сохранённые данные'
                    '${snap.syncedAt == null ? '' : ' от ${TimeOfDay.fromDateTime(snap.syncedAt!.toLocal()).format(context)}'}.',
              ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => _refresh(context, ref),
                child: list,
              ),
            ),
          ],
        );
      },
    );

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 250),
      child: content,
    );
  }
}

class _ScrollableCenter extends StatelessWidget {
  const _ScrollableCenter({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, c) => SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: c.maxHeight),
            child: child,
          ),
        ),
      );
}

class _DeviceGrid extends ConsumerWidget {
  const _DeviceGrid({required this.devices});
  final List<Device> devices;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final now = DateTime.now();
    final stale = ref.watch(serverUnreachableProvider);
    return LayoutBuilder(
      builder: (context, c) => GridView.builder(
        key: const ValueKey('device-grid'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(12),
        cacheExtent: 0, // строим только видимое -> точная подписка по видимости
        gridDelegate: deviceGridDelegate(context, c.maxWidth),
        itemCount: devices.length,
        itemBuilder: (context, i) {
          final d = devices[i];
          return VisibilityReporter(
            key: ValueKey('vis-${d.id}'),
            deviceId: d.id,
            child: AppearAnimation(
              index: i,
              // Индикатор источника данных лежит ПОВЕРХ карточки: сам
              // DeviceCard для BLE не менялся (Lab 8, архитектурная интеграция).
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DeviceCard(
                    key: ValueKey('card-${d.id}'),
                    device: d,
                    now: now,
                    stale: stale,
                    status: OutboxStatusLine(deviceId: d.id, compact: true),
                    onTap: () => context.go('/devices/${d.id}'),
                  ),
                  const Positioned(top: 6, right: 6, child: DataSourceBadge()),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Откуда пришли данные карточки: облако или локальный BLE-канал.
class DataSourceBadge extends ConsumerWidget {
  const DataSourceBadge({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final local = ref.watch(realtimeSourceProvider) is BleTelemetrySource;
    final c = Theme.of(context).colorScheme;
    final label = local ? 'Источник: локально, Bluetooth' : 'Источник: облако';
    return IgnorePointer(
      child: Tooltip(
        message: label,
        child: Semantics(
          label: label,
          child: Icon(
            local ? Icons.bluetooth : Icons.cloud_outlined,
            key: ValueKey(local ? 'source-local' : 'source-cloud'),
            size: 14,
            color: local ? c.primary : c.outline,
          ),
        ),
      ),
    );
  }
}
