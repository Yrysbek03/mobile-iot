import 'dart:async';
import 'dart:collection';

import '../../../core/errors/app_failure.dart';
import '../../devices/data/device_store.dart';
import '../../devices/data/live_device_store.dart';
import '../../devices/domain/entities/entities.dart';
import '../../devices/domain/repositories/device_repository.dart';
import '../../devices/domain/repositories/realtime_source.dart';
import '../domain/gatt_profile.dart';
import 'ble_telemetry_source.dart';

/// Репозиторий режима «Локально»: тот же контракт [DeviceRepository], но
/// данные приходят только по BLE — интернет и backend не нужны совсем
/// (эксперимент 12c: Wi-Fi и мобильная сеть выключены).
///
/// История здесь — кольцевой буфер текущей сессии: по BLE устройство не
/// хранит архив, а в облако мы в этом режиме не ходим.
class BleLocalDeviceRepository implements DeviceRepository {
  BleLocalDeviceRepository({
    required BleTelemetrySource source,
    DeviceStore? store,
    this.historyCapacity = 3600,
  })  : _source = source,
        _store = store ?? LiveDeviceStore() {
    _store.replaceAll(const []);
    _infoSub = source.deviceInfo.listen(_onInfo);
    _eventSub = source.events.listen(_onEvent);
  }

  final BleTelemetrySource _source;
  final DeviceStore _store;
  final int historyCapacity;
  final Map<String, ListQueue<TelemetryPoint>> _history = {};
  final Map<String, String> _names = {};
  StreamSubscription<BleDeviceInfo?>? _infoSub;
  StreamSubscription<RealtimeEvent>? _eventSub;

  void _onInfo(BleDeviceInfo? info) {
    if (info == null) {
      _store.replaceAll(const []);
      return;
    }
    final cur = _store.current(info.serial);
    final device = (cur ??
            Device(
              id: info.serial,
              name: _names[info.serial] ?? info.name,
              type: DeviceType.climate,
              status: DeviceStatus.online,
              actuatorOn: false, // у профиля есть характеристика Command (реле)
            ))
        .copyWith(lastSeen: DateTime.now().toUtc());
    if (cur == null) {
      _store.replaceAll([device]);
    } else {
      _store.upsert(device);
    }
  }

  void _onEvent(RealtimeEvent e) {
    if (e is TelemetryEvent) {
      final q = _history.putIfAbsent(e.point.seriesKey, ListQueue.new)..addLast(e.point);
      if (q.length > historyCapacity) q.removeFirst();
    }
    _store.apply(e);
  }

  @override
  Stream<DevicesSnapshot> watchDevices() => _store.watch();

  @override
  Future<void> refresh() async {
    // «Обновить» в локальном режиме = переподключиться, если связи нет.
    if (_source.currentStatus == ConnectionStatus.disconnected && _source.hasDevice) {
      await _source.stop();
      await _source.start();
    }
  }

  @override
  Stream<Device> watchDevice(String id) {
    if (_store.current(id) == null) {
      return Stream.error(NotFoundFailure(debugMessage: 'ble device $id'));
    }
    return _store.watchOne(id);
  }

  @override
  Stream<TelemetryPoint> watchTelemetry(String deviceId) => _store.points(deviceId);

  @override
  Future<DeviceSettings> getSettings(String id) async {
    final d = _store.current(id);
    if (d == null) throw NotFoundFailure(debugMessage: id);
    return DeviceSettings(name: d.name);
  }

  @override
  Future<void> saveSettings(String id, DeviceSettings settings) async {
    // Локально меняется только отображаемое имя; интервал и пороги задаются
    // через облако (config/desired) — устройство должно их подтвердить.
    final d = _store.current(id);
    if (d == null) throw NotFoundFailure(debugMessage: id);
    _names[id] = settings.name;
    _store.upsert(d.copyWith(name: settings.name));
  }

  @override
  Future<TelemetryPage> getTelemetry(TelemetryQuery q) async {
    final all = _history['${q.deviceId}|${q.metric}'] ?? ListQueue<TelemetryPoint>();
    final upper = q.cursor != null ? DateTime.parse(q.cursor!) : q.to.toUtc();
    final items = all
        .where((p) => p.ts.isBefore(upper) && !p.ts.isBefore(q.from.toUtc()))
        .toList()
        .reversed
        .take(q.limit + 1)
        .toList();
    final hasMore = items.length > q.limit;
    final page = hasMore ? items.sublist(0, q.limit) : items;
    return TelemetryPage(
      items: page,
      nextCursor: hasMore ? page.last.ts.toIso8601String() : null,
    );
  }

  @override
  Stream<CommandUpdate> sendCommand(DeviceCommand command) => _source.send(command).map((u) {
        if (u.phase == CommandPhase.acked) {
          final on = command.params['on'];
          if (on is bool) _store.setActuator(command.deviceId, on);
        }
        return u;
      });

  @override
  Future<void> dispose() async {
    await _infoSub?.cancel();
    await _eventSub?.cancel();
    await _store.dispose();
  }
}
