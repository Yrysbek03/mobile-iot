import 'dart:async';
import 'dart:collection';

import 'package:rxdart/rxdart.dart';

import '../../../core/errors/app_failure.dart';
import '../../../core/streams/throttle.dart';
import '../domain/entities/entities.dart';
import '../domain/repositories/realtime_source.dart';
import 'device_store.dart';

/// Общая «живая» модель списка устройств для мок- и реального репозитория:
/// хранит последний снимок, применяет realtime-события, отдаёт потоки.
class LiveDeviceStore implements DeviceStore {
  LiveDeviceStore({
    this.uiThrottle = const Duration(milliseconds: 250), // 4 Гц для карточек
    this.throttleEnabled = true,
  });

  final Duration uiThrottle;
  final bool throttleEnabled;

  final _subject = BehaviorSubject<DevicesSnapshot>();
  final _points = StreamController<TelemetryPoint>.broadcast();
  final LinkedHashMap<String, Device> _byId = LinkedHashMap();
  bool _fromCache = false;
  DateTime? _syncedAt;

  @override
  bool get hasData => _subject.hasValue;
  @override
  DateTime? get syncedAt => _syncedAt;
  @override
  Device? current(String id) => _byId[id];
  @override
  List<Device> get devices => List.unmodifiable(_byId.values);

  @override
  void replaceAll(List<Device> devices, {DateTime? syncedAt}) {
    _byId
      ..clear()
      ..addEntries(devices.where((d) => d.id.isNotEmpty).map((d) => MapEntry(d.id, d)));
    _fromCache = false;
    _syncedAt = syncedAt ?? DateTime.now().toUtc();
    _emit();
  }

  @override
  void upsert(Device d) {
    _byId[d.id] = d;
    _emit();
  }

  /// Сеть недоступна: если есть кеш — показываем его с баннером offline,
  /// иначе — ошибка.
  @override
  void onFetchFailed(Object error) {
    final f = asFailure(error);
    if (_byId.isNotEmpty && f is NetworkFailure) {
      _fromCache = true;
      _emit();
    } else if (!_subject.isClosed) {
      _subject.addError(f);
    }
  }

  @override
  void apply(RealtimeEvent e) {
    switch (e) {
      case TelemetryEvent(:final point):
        final d = _byId[point.deviceId];
        if (d == null) return;
        final prev = d.readings[point.metric];
        if (prev?.ts != null && !point.ts.isAfter(prev!.ts!)) {
          if (!_points.isClosed) _points.add(point); // для графика порядок неважен
          return;
        }
        _byId[d.id] = d.copyWith(
          lastSeen: _later(d.lastSeen, point.ts),
          status: DeviceStatus.online,
          readings: {
            ...d.readings,
            point.metric: MetricReading(
              metric: point.metric,
              value: point.value,
              unit: point.unit,
              ts: point.ts,
            ),
          },
        );
        if (!_points.isClosed) _points.add(point);
        _emit();
      case StatusEvent(:final deviceId, :final status, :final ts, :final relayOn):
        final d = _byId[deviceId];
        if (d == null) return;
        _byId[deviceId] = d.copyWith(
          status: status,
          lastSeen: _later(d.lastSeen, ts),
          actuatorOn: relayOn ?? d.actuatorOn,
        );
        _emit();
    }
  }

  @override
  void setActuator(String id, bool on) {
    final d = _byId[id];
    if (d == null || !d.hasActuator) return;
    upsert(d.copyWith(actuatorOn: on));
  }

  @override
  Stream<DevicesSnapshot> watch() {
    final s = _subject.stream;
    return throttleEnabled ? s.transform(throttleLatest(uiThrottle)) : s;
  }

  @override
  Stream<Device> watchOne(String id) => _subject.stream
      .map((snap) => _byId[id])
      .whereType<Device>()
      .distinct()
      .transform(throttleEnabled ? throttleLatest<Device>(uiThrottle) : _identity<Device>());

  @override
  Stream<TelemetryPoint> points(String deviceId) =>
      _points.stream.where((p) => p.deviceId == deviceId);

  void _emit() {
    if (_subject.isClosed) return;
    _subject.add(DevicesSnapshot(
      devices: List.unmodifiable(_byId.values),
      fromCache: _fromCache,
      syncedAt: _syncedAt,
    ));
  }

  static DateTime? _later(DateTime? a, DateTime b) =>
      a == null || b.isAfter(a) ? b : a;

  static StreamTransformer<T, T> _identity<T>() =>
      StreamTransformer<T, T>.fromBind((s) => s);

  @override
  Future<void> dispose() async {
    await _subject.close();
    await _points.close();
  }
}
