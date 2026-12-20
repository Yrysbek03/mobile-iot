import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/di/providers.dart';
import '../../domain/entities/entities.dart';

/// Список устройств (StreamProvider): loading -> data | error.
final devicesProvider = StreamProvider<DevicesSnapshot>(
  (ref) => ref.watch(deviceRepositoryProvider).watchDevices(),
);

/// Одно устройство. autoDispose: при уходе с экрана подписка закрывается,
/// провайдер не живёт вечно и не держит память/сокет.
final deviceByIdProvider = StreamProvider.autoDispose.family<Device, String>(
  (ref, id) => ref.watch(deviceRepositoryProvider).watchDevice(id),
);

final deviceSettingsProvider = FutureProvider.autoDispose.family<DeviceSettings, String>(
  (ref, id) => ref.watch(deviceRepositoryProvider).getSettings(id),
);

final searchQueryProvider = StateProvider<String>((_) => '');
final statusFilterProvider = StateProvider<Set<DeviceStatus>>((_) => {});

List<Device> applyFilter(List<Device> all, String query, Set<DeviceStatus> statuses) {
  final q = query.trim().toLowerCase();
  return all.where((d) {
    final okStatus = statuses.isEmpty || statuses.contains(d.status);
    final okQuery = q.isEmpty || d.name.toLowerCase().contains(q) || d.id.toLowerCase().contains(q);
    return okStatus && okQuery;
  }).toList();
}
