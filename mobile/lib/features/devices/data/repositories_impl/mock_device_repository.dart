import 'dart:async';
import 'dart:math';

import '../../../../core/errors/app_failure.dart';
import '../../domain/entities/entities.dart';
import '../../domain/repositories/device_repository.dart';
import '../../domain/repositories/realtime_source.dart';
import '../datasources/mock_device_datasource.dart';
import '../device_store.dart';
import '../live_device_store.dart';
import '../mappers/device_mapper.dart';

/// Режимы мока для демонстрации всех состояний UI (Lab 3).
enum MockFailMode { none, error, offline, empty, notFound }

/// Мок-репозиторий: искусственная задержка 800 мс + настраиваемая ошибка.
class MockDeviceRepository implements DeviceRepository {
  MockDeviceRepository({
    required MockDeviceDatasource datasource,
    this.delay = const Duration(milliseconds: 800),
    this.failMode = MockFailMode.none,
    RealtimeSource? realtime,
    DeviceStore? store,
    this.mapper = const DeviceMapper(),
    Random? random,
  })  : _ds = datasource,
        _store = store ?? LiveDeviceStore(),
        _random = random ?? Random() {
    _rtSub = realtime?.events.listen(_store.apply);
  }

  final MockDeviceDatasource _ds;
  final DeviceStore _store;
  final DeviceMapper mapper;
  final Random _random;
  Duration delay;
  MockFailMode failMode;
  StreamSubscription<RealtimeEvent>? _rtSub;
  final Map<String, DeviceSettings> _settings = {};
  bool _initialLoad = false;

  @override
  Stream<DevicesSnapshot> watchDevices() {
    if (!_initialLoad) {
      _initialLoad = true;
      unawaited(refresh().catchError((_) {}));
    }
    return _store.watch();
  }

  @override
  Future<void> refresh() async {
    await Future<void>.delayed(delay);
    try {
      switch (failMode) {
        case MockFailMode.error:
          throw const ServerFailure(statusCode: 500, requestId: 'mock-req-500');
        case MockFailMode.offline:
          throw const NetworkFailure(debugMessage: 'mock offline');
        case MockFailMode.empty:
          _store.replaceAll(const []);
          return;
        case MockFailMode.none:
        case MockFailMode.notFound:
          final dtos = await _ds.loadDevices();
          final now = DateTime.now();
          _store.replaceAll(dtos.map((d) => mapper.toDomain(d, now: now)).toList());
      }
    } catch (e) {
      _store.onFetchFailed(e);
      rethrow;
    }
  }

  @override
  Stream<Device> watchDevice(String id) async* {
    if (!_store.hasData) {
      try {
        await refresh();
      } catch (_) {
        // ошибка уже отражена в потоке состояний
      }
    }
    if (failMode == MockFailMode.notFound || _store.current(id) == null) {
      throw NotFoundFailure(debugMessage: 'device $id', requestId: 'mock-404-$id');
    }
    yield* _store.watchOne(id);
  }

  @override
  Stream<TelemetryPoint> watchTelemetry(String deviceId) => _store.points(deviceId);

  @override
  Future<DeviceSettings> getSettings(String id) async {
    await Future<void>.delayed(delay ~/ 2);
    final d = _store.current(id);
    if (d == null) throw NotFoundFailure(debugMessage: id);
    return _settings[id] ?? DeviceSettings(name: d.name);
  }

  @override
  Future<void> saveSettings(String id, DeviceSettings settings) async {
    await Future<void>.delayed(delay ~/ 2);
    if (failMode == MockFailMode.error) {
      throw const ValidationFailure(fieldErrors: {'name': 'имя занято (мок)'});
    }
    _settings[id] = settings;
    final d = _store.current(id);
    if (d != null) _store.upsert(d.copyWith(name: settings.name));
  }

  @override
  Future<TelemetryPage> getTelemetry(TelemetryQuery q) async {
    await Future<void>.delayed(delay);
    if (failMode == MockFailMode.error) {
      throw const ServerFailure(statusCode: 503, requestId: 'mock-503');
    }
    // Синтетическая история: точки каждые 5 мин, по убыванию времени,
    // курсор = ts последней точки страницы (keyset).
    final end = q.cursor != null ? DateTime.parse(q.cursor!) : q.to.toUtc();
    final items = <TelemetryPoint>[];
    var t = end.subtract(const Duration(minutes: 5));
    while (items.length < q.limit && t.isAfter(q.from)) {
      items.add(TelemetryPoint(
        deviceId: q.deviceId,
        metric: q.metric,
        value: 20 + 3 * sin(t.millisecondsSinceEpoch / 3.6e6) + _random.nextDouble(),
        unit: '',
        ts: t.toUtc(),
      ));
      t = t.subtract(const Duration(minutes: 5));
    }
    return TelemetryPage(
      items: items,
      nextCursor: t.isAfter(q.from) && items.isNotEmpty
          ? items.last.ts.toIso8601String()
          : null,
    );
  }

  @override
  Stream<CommandUpdate> sendCommand(DeviceCommand c) async* {
    yield CommandUpdate(commandId: c.commandId, phase: CommandPhase.sending);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    yield CommandUpdate(commandId: c.commandId, phase: CommandPhase.sent);
    final d = _store.current(c.deviceId);
    // оффлайн-устройство не отвечает -> UI покажет timeout, а не «выполнено»
    if (d == null || d.status == DeviceStatus.offline) return;
    await Future<void>.delayed(const Duration(milliseconds: 900));
    if (failMode == MockFailMode.error) {
      yield CommandUpdate(
          commandId: c.commandId, phase: CommandPhase.failed, message: 'Реле не отвечает');
      return;
    }
    final on = c.params['on'];
    if (on is bool) _store.setActuator(c.deviceId, on);
    yield CommandUpdate(commandId: c.commandId, phase: CommandPhase.acked);
  }

  @override
  Future<void> dispose() async {
    await _rtSub?.cancel();
    await _store.dispose();
  }
}
