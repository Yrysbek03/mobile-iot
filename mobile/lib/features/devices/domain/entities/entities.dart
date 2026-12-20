import 'package:freezed_annotation/freezed_annotation.dart';

import '../../../../domain/entities/device.dart';
import '../../../../domain/entities/telemetry_point.dart';

export '../../../../domain/entities/alert.dart';
export '../../../../domain/entities/device.dart';
export '../../../../domain/entities/device_command.dart';
export '../../../../domain/entities/telemetry_point.dart';

part 'entities.freezed.dart';

/// Снимок списка устройств. [fromCache] = true — сеть недоступна,
/// показываем последние известные данные (состояние offline).
@freezed
abstract class DevicesSnapshot with _$DevicesSnapshot {
  const factory DevicesSnapshot({
    required List<Device> devices,
    @Default(false) bool fromCache,
    DateTime? syncedAt,
  }) = _DevicesSnapshot;
}

@freezed
abstract class DeviceSettings with _$DeviceSettings {
  @Assert('telemetryIntervalSec >= 1', 'interval >= 1 s')
  const factory DeviceSettings({
    required String name,
    @Default(10) int telemetryIntervalSec,
    double? lowThreshold,
    double? highThreshold,
  }) = _DeviceSettings;
}

enum TelemetryAgg { raw, avg, min, max }

@freezed
abstract class TelemetryQuery with _$TelemetryQuery {
  const factory TelemetryQuery({
    required String deviceId,
    required String metric,
    required DateTime from,
    required DateTime to,
    @Default(TelemetryAgg.raw) TelemetryAgg agg,
    /// размер корзины агрегации, например '1m', '1h'
    String? bucket,
    /// keyset-курсор: непрозрачная строка от сервера
    String? cursor,
    @Default(100) int limit,
  }) = _TelemetryQuery;
}

@freezed
abstract class TelemetryPage with _$TelemetryPage {
  const factory TelemetryPage({
    required List<TelemetryPoint> items,
    String? nextCursor,
  }) = _TelemetryPage;

  const TelemetryPage._();
  bool get hasMore => nextCursor != null;
}
