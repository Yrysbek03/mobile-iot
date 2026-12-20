import '../entities/entities.dart';

/// Контракт доступа к устройствам. UI зависит ТОЛЬКО от него, поэтому
/// замена мока на REST/MQTT/WS не трогает виджеты (Lab 3 -> Lab 4/6/7).
abstract interface class DeviceRepository {
  /// Список устройств (с live-обновлениями, если есть realtime-источник).
  Stream<DevicesSnapshot> watchDevices();

  /// Перечитать список (pull-to-refresh).
  Future<void> refresh();

  /// Одно устройство. Ошибка NotFoundFailure, если его нет.
  Stream<Device> watchDevice(String id);

  /// Live-точки телеметрии одного устройства (для графика).
  Stream<TelemetryPoint> watchTelemetry(String deviceId);

  Future<DeviceSettings> getSettings(String id);
  Future<void> saveSettings(String id, DeviceSettings settings);

  /// История с keyset-пагинацией.
  Future<TelemetryPage> getTelemetry(TelemetryQuery query);

  /// Команда актуатору: поток фаз sending -> sent -> acked/failed.
  /// Таймаут применяет вызывающая сторона (контроллер UI).
  Stream<CommandUpdate> sendCommand(DeviceCommand command);

  Future<void> dispose();
}
