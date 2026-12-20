import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:rxdart/rxdart.dart';

import '../../../core/db/app_database.dart';
import '../../../core/errors/app_failure.dart';
import '../../../core/streams/throttle.dart';
import '../../devices/data/device_store.dart';
import '../../devices/domain/entities/entities.dart';
import '../../devices/domain/repositories/realtime_source.dart';
import 'telemetry_cache_store.dart';

/// Lab 12, п. 3: single source of truth для UI — таблица `cached_devices`.
///
/// UI читает только `watch()` drift; REST/WS/MQTT/BLE вызывают методы записи.
/// Зеркало в памяти нужно для синхронных `current()` внутри репозитория
/// (сравнить ts точки с последним показанием) — UI его не видит.
///
/// Запись пачками ([flushDelay]): поток WS 5 устройств × 3 метрики не должен
/// давать транзакцию на каждую точку — одна транзакция на окно.
class DriftDeviceStore implements DeviceStore {
  DriftDeviceStore(
    this._db, {
    this.scope = 'cloud',
    this.uiThrottle = const Duration(milliseconds: 250),
    this.throttleEnabled = true,
    this.flushDelay = const Duration(milliseconds: 300),
    TelemetryCacheStore? telemetry,
  }) : telemetry = telemetry ?? TelemetryCacheStore(_db) {
    _ready = _load();
  }

  final AppDatabase _db;
  final String scope;
  final Duration uiThrottle;
  final bool throttleEnabled;
  final Duration flushDelay;
  final TelemetryCacheStore telemetry;

  final LinkedHashMap<String, Device> _mirror = LinkedHashMap();
  final Map<String, int> _positions = {};
  final _meta = BehaviorSubject<_Meta>.seeded(const _Meta());
  final _points = StreamController<TelemetryPoint>.broadcast();
  final Set<String> _dirty = {};
  final List<TelemetryPoint> _pendingPoints = [];
  Timer? _flushTimer;
  Future<void> _chain = Future.value();
  late final Future<void> _ready;
  bool _replacedBeforeLoad = false;
  bool _closed = false;

  String get _stateKey => 'devices:$scope';

  /// Завершилась начальная загрузка кеша с диска.
  Future<void> get ready => _ready;

  Future<void> _load() async {
    final rows = await (_db.select(_db.cachedDevices)
          ..where((r) => r.scope.equals(scope))
          ..orderBy([(r) => OrderingTerm.asc(r.id)]))
        .get();
    final st = await (_db.select(_db.syncState)..where((r) => r.key.equals(_stateKey)))
        .getSingleOrNull();
    if (_replacedBeforeLoad) return; // сервер ответил раньше, чем прочитался диск
    for (final r in rows) {
      _mirror[r.id] = _toDevice(r);
      _positions[r.id] = r.position;
    }
    final at = st?.lastSyncAtMs;
    if (at != null && _meta.value.syncedAt == null) {
      _meta.add(_meta.value.copyWith(syncedAt: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true)));
    }
  }

  // ------------------------------------------------------------------ чтение

  @override
  bool get hasData => _mirror.isNotEmpty || _meta.value.syncedAt != null;

  @override
  DateTime? get syncedAt => _meta.value.syncedAt;

  @override
  Device? current(String id) => _mirror[id];

  @override
  List<Device> get devices => List.unmodifiable(_mirror.values);

  @override
  Stream<DevicesSnapshot> watch() {
    final rows = (_db.select(_db.cachedDevices)
          ..where((r) => r.scope.equals(scope))
          ..orderBy([(r) => OrderingTerm.asc(r.id)]))
        .watch();
    // сначала дочитать курсор/время синхронизации — иначе первый кадр без «обновлено X назад»
    final s = Stream.fromFuture(_ready.catchError((Object _) {}))
        .asyncExpand((_) => Rx.combineLatest2<List<CachedDeviceRow>, _Meta, (List<CachedDeviceRow>, _Meta)>(
            rows, _meta.stream, (r, m) => (r, m)))
        // пустая таблица до первого ответа сервера — это «загрузка», а не «нет устройств»
        .where((t) => t.$1.isNotEmpty || t.$2.syncedAt != null || t.$2.error != null)
        .map((t) {
      final (rows, meta) = t;
      if (rows.isEmpty && meta.error != null && meta.syncedAt == null) throw meta.error!;
      return DevicesSnapshot(
        devices: List.unmodifiable(rows.map(_toDevice)),
        fromCache: meta.fromCache,
        syncedAt: meta.syncedAt,
      );
    });
    return throttleEnabled ? s.transform(throttleLatest(uiThrottle)) : s;
  }

  @override
  Stream<Device> watchOne(String id) {
    final s = (_db.select(_db.cachedDevices)..where((r) => r.scope.equals(scope) & r.id.equals(id)))
        .watchSingleOrNull()
        .where((r) => r != null)
        .map((r) => _toDevice(r!))
        .distinct();
    return throttleEnabled ? s.transform(throttleLatest<Device>(uiThrottle)) : s;
  }

  @override
  Stream<TelemetryPoint> points(String deviceId) =>
      _points.stream.where((p) => p.deviceId == deviceId);

  // ------------------------------------------------------------------ запись

  @override
  void replaceAll(List<Device> devices, {DateTime? syncedAt}) =>
      mergeFromServer(devices, full: true, syncedAt: syncedAt);

  /// Данные сервера. [full] — полный список (кого нет — удалён/передан);
  /// иначе — только изменившиеся. Сервер авторитетен для состояния (реле,
  /// статус), но показания, которых в ответе нет, сохраняются из кеша.
  /// [keepNameFor] — устройства с неотправленным переименованием: имя
  /// пользователя не «откатывается», пока правка в очереди.
  void mergeFromServer(
    List<Device> devices, {
    required bool full,
    DateTime? syncedAt,
    Set<String> keepNameFor = const {},
  }) {
    if (_closed) return;
    _replacedBeforeLoad = true;
    final at = (syncedAt ?? clock.now()).toUtc();
    final fresh = <String, Device>{};
    for (final d in devices.where((d) => d.id.isNotEmpty)) {
      fresh[d.id] = _merge(_mirror[d.id], d, keepName: keepNameFor.contains(d.id));
    }
    final removed = full ? _mirror.keys.where((id) => !fresh.containsKey(id)).toList() : const <String>[];
    if (full) {
      _mirror.clear();
      _positions.clear();
      var i = 0;
      for (final e in fresh.entries) {
        _mirror[e.key] = e.value;
        _positions[e.key] = i++;
      }
    } else {
      for (final e in fresh.entries) {
        _positions.putIfAbsent(e.key, () => _positions.length);
        _mirror[e.key] = e.value;
      }
    }
    _meta.add(_Meta(fromCache: false, syncedAt: at));
    final snapshot = {for (final id in fresh.keys) id: _mirror[id]!};
    final pos = Map.of(_positions);
    _enqueue(() => _db.transaction(() async {
          if (full) {
            await (_db.delete(_db.cachedDevices)
                  ..where((r) => r.scope.equals(scope) & r.id.isNotIn(snapshot.keys.toList())))
                .go();
          } else if (removed.isNotEmpty) {
            await (_db.delete(_db.cachedDevices)..where((r) => r.scope.equals(scope) & r.id.isIn(removed)))
                .go();
          }
          for (final d in snapshot.values) {
            await _db.into(_db.cachedDevices).insertOnConflictUpdate(_toRow(d, pos[d.id] ?? 0));
          }
          await _db.into(_db.syncState).insertOnConflictUpdate(SyncStateCompanion(
                key: Value(_stateKey),
                lastSyncAtMs: Value(at.millisecondsSinceEpoch),
                lastAttemptAtMs: Value(at.millisecondsSinceEpoch),
                lastError: const Value(null),
              ));
        }));
  }

  /// Сервер ответил, но устройства не изменились (pull по курсору без
  /// изменений) — данные всё равно актуальны: снять «показаны сохранённые».
  void markFresh(DateTime at) {
    if (_closed) return;
    final t = at.toUtc();
    _meta.add(_Meta(fromCache: false, syncedAt: t));
    _enqueue(() => _db.into(_db.syncState).insertOnConflictUpdate(SyncStateCompanion(
          key: Value(_stateKey),
          lastSyncAtMs: Value(t.millisecondsSinceEpoch),
          lastAttemptAtMs: Value(t.millisecondsSinceEpoch),
          lastError: const Value(null),
        )));
  }

  static Device _merge(Device? old, Device fresh, {required bool keepName}) {
    if (old == null) return fresh;
    final readings = {...old.readings};
    fresh.readings.forEach((k, v) {
      final prev = readings[k];
      if (prev?.ts == null || v.ts == null || !v.ts!.isBefore(prev!.ts!)) readings[k] = v;
    });
    return fresh.copyWith(
      name: keepName ? old.name : fresh.name,
      readings: readings,
      lastSeen: _later(old.lastSeen, fresh.lastSeen),
    );
  }

  @override
  void upsert(Device d) {
    if (_closed || d.id.isEmpty) return;
    _positions.putIfAbsent(d.id, () => _positions.length);
    _mirror[d.id] = d;
    _markDirty(d.id);
  }

  @override
  void onFetchFailed(Object error) {
    if (_closed) return;
    // есть кеш — показываем его с баннером «нет соединения», а не экран ошибки
    _meta.add(_meta.value.copyWith(fromCache: true, error: asFailure(error)));
    final at = clock.now().toUtc().millisecondsSinceEpoch;
    final msg = asFailure(error).userMessage;
    _enqueue(() => _db.into(_db.syncState).insertOnConflictUpdate(SyncStateCompanion(
          key: Value(_stateKey),
          lastAttemptAtMs: Value(at),
          lastError: Value(msg),
        )));
  }

  @override
  void apply(RealtimeEvent e) {
    if (_closed) return;
    switch (e) {
      case TelemetryEvent(:final point):
        if (!_points.isClosed) _points.add(point);
        _pendingPoints.add(point); // в кеш — даже поздние точки (график по ts)
        final d = _mirror[point.deviceId];
        if (d == null) {
          _scheduleFlush();
          return;
        }
        final prev = d.readings[point.metric];
        if (prev?.ts != null && !point.ts.isAfter(prev!.ts!)) {
          _scheduleFlush(); // точка из буфера: карточку не «откатываем»
          return;
        }
        _mirror[d.id] = d.copyWith(
          lastSeen: _later(d.lastSeen, point.ts),
          status: DeviceStatus.online,
          readings: {
            ...d.readings,
            point.metric: MetricReading(metric: point.metric, value: point.value, unit: point.unit, ts: point.ts),
          },
        );
        _markDirty(d.id);
      case StatusEvent(:final deviceId, :final status, :final ts, :final relayOn):
        final d = _mirror[deviceId];
        if (d == null) return;
        _mirror[deviceId] = d.copyWith(
          status: status,
          lastSeen: _later(d.lastSeen, ts),
          actuatorOn: relayOn ?? d.actuatorOn,
        );
        _markDirty(deviceId);
    }
  }

  @override
  void setActuator(String id, bool on) {
    final d = _mirror[id];
    if (d == null || !d.hasActuator) return;
    upsert(d.copyWith(actuatorOn: on));
  }

  void _markDirty(String id) {
    _dirty.add(id);
    _scheduleFlush();
  }

  void _scheduleFlush() {
    if (_closed) return;
    _flushTimer ??= Timer(flushDelay, () {
      _flushTimer = null;
      unawaited(flush());
    });
  }

  /// Записать накопленное сейчас (sync, dispose, тесты).
  Future<void> flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    final ids = _dirty.toList();
    _dirty.clear();
    final rows = [
      for (final id in ids)
        if (_mirror[id] != null) _toRow(_mirror[id]!, _positions[id] ?? 0),
    ];
    final pts = List.of(_pendingPoints);
    _pendingPoints.clear();
    if (rows.isEmpty && pts.isEmpty) return _chain;
    return _enqueue(() async {
      if (rows.isNotEmpty) {
        await _db.batch((b) {
          for (final r in rows) {
            b.insert(_db.cachedDevices, r, mode: InsertMode.insertOrReplace);
          }
        });
      }
      if (pts.isNotEmpty) await telemetry.insertBatch(pts);
    });
  }

  /// Все записи — строго по очереди и после загрузки кеша.
  Future<void> _enqueue(Future<void> Function() op) {
    final next = _chain.then((_) => _ready).then((_) => op()).catchError((Object _) {});
    _chain = next;
    return next;
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    await flush();
    _closed = true;
    // начальная загрузка могла ещё не выполниться — не оставлять запрос к закрытой БД
    await _ready.catchError((Object _) {});
    await _chain;
    await _meta.close();
    await _points.close();
  }

  // ------------------------------------------------------------------ mapping

  CachedDeviceRow _toRow(Device d, int position) => CachedDeviceRow(
        scope: scope,
        id: d.id,
        name: d.name,
        type: d.type.name,
        status: d.status.name,
        lastSeenMs: d.lastSeen?.millisecondsSinceEpoch,
        actuatorOn: d.actuatorOn,
        readingsJson: jsonEncode({
          for (final r in d.readings.values)
            r.metric: {'v': r.value, 'u': r.unit, 't': r.ts?.millisecondsSinceEpoch},
        }),
        position: position,
      );

  static Device _toDevice(CachedDeviceRow r) {
    final raw = jsonDecode(r.readingsJson);
    final readings = <String, MetricReading>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v is! Map) return;
        final t = v['t'];
        readings['$k'] = MetricReading(
          metric: '$k',
          value: (v['v'] as num?)?.toDouble(),
          unit: '${v['u'] ?? ''}',
          ts: t is int ? DateTime.fromMillisecondsSinceEpoch(t, isUtc: true) : null,
        );
      });
    }
    return Device(
      id: r.id,
      name: r.name,
      type: DeviceType.values.asNameMap()[r.type] ?? DeviceType.unknown,
      status: DeviceStatus.values.asNameMap()[r.status] ?? DeviceStatus.unknown,
      lastSeen: r.lastSeenMs == null ? null : DateTime.fromMillisecondsSinceEpoch(r.lastSeenMs!, isUtc: true),
      readings: readings,
      actuatorOn: r.actuatorOn,
    );
  }

  static DateTime? _later(DateTime? a, DateTime? b) {
    if (a == null) return b;
    if (b == null) return a;
    return b.isAfter(a) ? b : a;
  }
}

class _Meta {
  const _Meta({this.fromCache = true, this.syncedAt, this.error});

  /// true — показаны сохранённые данные (сервер ещё не ответил или недоступен).
  final bool fromCache;
  final DateTime? syncedAt;
  final AppFailure? error;

  _Meta copyWith({bool? fromCache, DateTime? syncedAt, AppFailure? error}) => _Meta(
        fromCache: fromCache ?? this.fromCache,
        syncedAt: syncedAt ?? this.syncedAt,
        error: error ?? this.error,
      );
}
