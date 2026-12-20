import 'package:freezed_annotation/freezed_annotation.dart';

part 'device.freezed.dart';

/// Статус устройства. Неизвестное значение с сервера -> [unknown]
/// (forward compatibility, Lab 4).
enum DeviceStatus {
  online,
  stale,
  offline,
  unknown;

  static DeviceStatus fromWire(Object? raw) {
    if (raw is! String) return DeviceStatus.unknown;
    switch (raw.trim().toLowerCase()) {
      case 'online':
        return DeviceStatus.online;
      case 'stale':
        return DeviceStatus.stale;
      case 'offline':
        return DeviceStatus.offline;
      default:
        return DeviceStatus.unknown;
    }
  }
}

enum DeviceType {
  climate,
  airQuality,
  energy,
  relay,
  sensor,
  unknown;

  static DeviceType fromWire(Object? raw) {
    if (raw is! String) return DeviceType.unknown;
    final v = raw.trim().toLowerCase().replaceAll('-', '_');
    switch (v) {
      case 'climate':
      case 'env':
      case 'environment':
      case 'thermostat':
      case 'temperature':
        return DeviceType.climate;
      case 'air_quality':
      case 'airquality':
      case 'co2':
        return DeviceType.airQuality;
      case 'energy':
      case 'meter':
      case 'power':
        return DeviceType.energy;
      case 'relay':
      case 'switch':
      case 'actuator':
        return DeviceType.relay;
      case 'sensor':
        return DeviceType.sensor;
      default:
        return DeviceType.unknown;
    }
  }
}

@freezed
abstract class MetricReading with _$MetricReading {
  const factory MetricReading({
    required String metric,
    /// null = данных нет (UI показывает «—», а не 0).
    double? value,
    @Default('') String unit,
    DateTime? ts,
  }) = _MetricReading;
}

@freezed
abstract class Device with _$Device {
  @Assert('id.length > 0', 'Device.id must not be empty')
  const factory Device({
    required String id,
    required String name,
    @Default(DeviceType.unknown) DeviceType type,
    @Default(DeviceStatus.unknown) DeviceStatus status,
    DateTime? lastSeen,
    @Default(<String, MetricReading>{}) Map<String, MetricReading> readings,
    /// null — у устройства нет актуатора.
    bool? actuatorOn,
  }) = _Device;

  const Device._();

  bool get hasActuator => actuatorOn != null;

  /// Возраст данных относительно [now].
  Duration? dataAge(DateTime now) =>
      lastSeen == null ? null : now.toUtc().difference(lastSeen!.toUtc());
}
