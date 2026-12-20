import '../domain/entities/entities.dart';
import '../domain/repositories/realtime_source.dart';

/// Хранилище «живой» модели устройств, которое читает UI.
///
/// * [LiveDeviceStore] — в памяти (мок-режим, тесты);
/// * `DriftDeviceStore` — drift (Lab 12): единственный источник для UI,
///   переживает перезапуск и работает без сети.
///
/// Источники данных (REST, WS/MQTT, BLE) только ПИШУТ сюда.
abstract interface class DeviceStore {
  bool get hasData;
  DateTime? get syncedAt;
  Device? current(String id);
  List<Device> get devices;

  /// Полный список с сервера.
  void replaceAll(List<Device> devices, {DateTime? syncedAt});
  void upsert(Device d);
  void onFetchFailed(Object error);
  void apply(RealtimeEvent e);
  void setActuator(String id, bool on);

  Stream<DevicesSnapshot> watch();
  Stream<Device> watchOne(String id);

  /// Live-точки для графика (инкрементально, не из БД).
  Stream<TelemetryPoint> points(String deviceId);

  Future<void> dispose();
}
