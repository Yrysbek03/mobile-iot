import 'dart:async';

import '../../../../core/errors/app_failure.dart';
import '../../domain/entities/entities.dart';
import '../../domain/repositories/device_repository.dart';
import '../../domain/repositories/realtime_source.dart';
import '../../../sync/data/sync_engine.dart';
import '../../../sync/domain/outbox.dart';
import '../datasources/device_remote_datasource.dart';
import '../device_store.dart';
import '../live_device_store.dart';
import '../mappers/device_mapper.dart';

/// Реальный репозиторий: REST (Lab 4) + live-источник MQTT/WS (Lab 6/7)
/// + канал команд. Виджеты из Lab 3 не меняются.
class DeviceRepositoryImpl implements DeviceRepository {
  DeviceRepositoryImpl({
    required DeviceRemoteDataSource remote,
    RealtimeSource? realtime,
    CommandGateway? commands,
    DeviceStore? store,
    SyncEngine? sync,
    this.mapper = const DeviceMapper(),
    this.telemetryMapper = const TelemetryMapper(),
  })  : _remote = remote,
        _realtime = realtime,
        _commands = commands,
        _sync = sync,
        _store = store ?? LiveDeviceStore() {
    _rtSub = realtime?.events.listen(_store.apply);
  }

  final DeviceRemoteDataSource _remote;
  final RealtimeSource? _realtime;
  final CommandGateway? _commands;
  final DeviceStore _store;

  /// Lab 12: если задан — список приходит через pull `/sync` (push → pull),
  /// команды идут через offline-очередь.
  final SyncEngine? _sync;
  final DeviceMapper mapper;
  final TelemetryMapper telemetryMapper;
  StreamSubscription<RealtimeEvent>? _rtSub;
  bool _initialLoad = false;
  Future<void>? _inflight;

  RealtimeSource? get realtime => _realtime;
  DateTime? get lastSyncAt => _store.syncedAt;

  @override
  Stream<DevicesSnapshot> watchDevices() {
    if (!_initialLoad) {
      _initialLoad = true;
      unawaited(refresh().catchError((_) {}));
    }
    return _store.watch();
  }

  @override
  Future<void> refresh() => _inflight ??= _doRefresh().whenComplete(() => _inflight = null);

  Future<void> _doRefresh() async {
    final sync = _sync;
    if (sync != null) {
      final r = await sync.sync(reason: 'refresh', now: true);
      if (!r.ok) {
        _store.onFetchFailed(r.error!);
        throw asFailure(r.error!);
      }
      final devices = _store.devices;
      if (devices.isNotEmpty && devices.every((d) => d.readings.isEmpty)) {
        unawaited(_loadLatestReadings(devices));
      }
      return;
    }
    try {
      final dtos = await _remote.listDevices();
      final now = DateTime.now();
      final devices = dtos.map((d) => mapper.toDomain(d, now: now)).toList();
      _store.replaceAll(devices);
      // Список backend курса не содержит показаний — догружаем последние
      // точки телеметрии (по устройству; ошибки не ломают список).
      if (devices.isNotEmpty && devices.every((d) => d.readings.isEmpty)) {
        unawaited(_loadLatestReadings(devices));
      }
    } catch (e) {
      _store.onFetchFailed(e);
      rethrow;
    }
  }

  Future<void> _loadLatestReadings(List<Device> devices) async {
    await Future.wait(devices.take(50).map((d) async {
      try {
        final page = await _remote.getTelemetry(id: d.id, limit: 50);
        final latest = <String, TelemetryPoint>{};
        for (final dto in page.items) {
          final p = telemetryMapper.toDomain(dto,
              deviceId: d.id, metric: dto.metric ?? 'value');
          if (p == null) continue;
          final prev = latest[p.metric];
          if (prev == null || p.ts.isAfter(prev.ts)) latest[p.metric] = p;
        }
        if (latest.isEmpty) return;
        final cur = _store.current(d.id) ?? d;
        final newest = latest.values.map((p) => p.ts).reduce((a, b) => a.isAfter(b) ? a : b);
        _store.upsert(cur.copyWith(
          readings: {
            ...cur.readings,
            for (final p in latest.values)
              if (!cur.readings.containsKey(p.metric))
                p.metric: MetricReading(metric: p.metric, value: p.value, unit: p.unit, ts: p.ts),
          },
          lastSeen: (cur.lastSeen == null || newest.isAfter(cur.lastSeen!)) ? newest : cur.lastSeen,
        ));
      } catch (_) {/* показания необязательны */}
    }));
  }

  @override
  Stream<Device> watchDevice(String id) async* {
    if (_store.current(id) == null) {
      // deep link на устройство, которого нет в кеше: спрашиваем сервер.
      // 404 -> NotFoundFailure -> экран «не найдено».
      final dto = await _remote.getDevice(id);
      if (dto.id.isEmpty) throw NotFoundFailure(debugMessage: id);
      _store.upsert(mapper.toDomain(dto));
    }
    yield* _store.watchOne(id);
  }

  @override
  Stream<TelemetryPoint> watchTelemetry(String deviceId) => _store.points(deviceId);

  @override
  Future<DeviceSettings> getSettings(String id) async {
    final dto = await _remote.getSettings(id);
    return mapper.settingsToDomain(dto, fallbackName: _store.current(id)?.name ?? id);
  }

  @override
  Future<void> saveSettings(String id, DeviceSettings s) async {
    await _remote.updateSettings(id, mapper.settingsToDto(s));
    final d = _store.current(id);
    if (d != null) _store.upsert(d.copyWith(name: s.name));
  }

  @override
  Future<TelemetryPage> getTelemetry(TelemetryQuery q) async {
    final dto = await _remote.getTelemetry(
      id: q.deviceId,
      metric: q.metric,
      from: q.from,
      to: q.to,
      agg: q.agg,
      bucket: q.bucket,
      cursor: q.cursor,
      limit: q.limit,
    );
    return telemetryMapper.pageToDomain(dto, deviceId: q.deviceId, metric: q.metric);
  }

  @override
  Stream<CommandUpdate> sendCommand(DeviceCommand command) {
    final sync = _sync;
    if (sync != null) return _viaOutbox(sync, command);
    final gw = _commands;
    if (gw == null) {
      return Stream.value(CommandUpdate(
        commandId: command.commandId,
        phase: CommandPhase.failed,
        message: 'Канал команд не настроен',
      ));
    }
    return gw.send(command).map((u) {
      if (u.phase == CommandPhase.acked) {
        final on = command.params['on'];
        if (on is bool) _store.setActuator(command.deviceId, on);
      }
      return u;
    });
  }

  /// Lab 12: команда → outbox → push. Нет сети — фаза queued («будет
  /// отправлено при появлении сети»), очередь доставит её сама.
  Stream<CommandUpdate> _viaOutbox(SyncEngine sync, DeviceCommand c) async* {
    yield CommandUpdate(commandId: c.commandId, phase: CommandPhase.sending);
    await sync.enqueueCommand(c);
    await sync.sync(reason: 'command'); // одна попытка сейчас; дальше — очередь
    await for (final e in sync.watchEntry(c.commandId)) {
      if (e == null) continue;
      final u = outboxToUpdate(e);
      if (u.phase == CommandPhase.acked) {
        final on = c.params['on'];
        if (on is bool) _store.setActuator(c.deviceId, on);
      }
      yield u;
      if (u.phase.isTerminal) return;
    }
  }

  static CommandUpdate outboxToUpdate(OutboxEntry e) => CommandUpdate(
        commandId: e.id,
        phase: switch (e.status) {
          OutboxStatus.queued => CommandPhase.queued,
          OutboxStatus.sending => CommandPhase.sending,
          OutboxStatus.sent => CommandPhase.sent,
          OutboxStatus.confirmed => CommandPhase.acked,
          OutboxStatus.expired => CommandPhase.expired,
          OutboxStatus.failed || OutboxStatus.cancelled || OutboxStatus.conflict => CommandPhase.failed,
        },
        message: e.statusText,
      );

  @override
  Future<void> dispose() async {
    await _rtSub?.cancel();
    await _store.dispose();
  }
}
