import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'series_cache.dart';

part 'drift_series_cache.g.dart';

/// Таблица кеша рядов аналитики (Lab 9). Ключ — device+metric+from+to+bucket.
@DataClassName('SeriesCacheRow')
class SeriesCacheEntries extends Table {
  TextColumn get cacheKey => text()();
  TextColumn get deviceId => text()();
  TextColumn get payload => text()();

  /// unix-мс, UTC: когда ряд получен с сервера.
  IntColumn get fetchedAtMs => integer()();
  BoolColumn get complete => boolean().withDefault(const Constant(false))();

  @override
  Set<Column<Object>> get primaryKey => {cacheKey};
}

@DriftDatabase(tables: [SeriesCacheEntries])
class AnalyticsDatabase extends _$AnalyticsDatabase {
  AnalyticsDatabase(super.e);

  /// Файл в каталоге приложения; открывается в фоновом изоляте, чтобы
  /// разбор больших рядов не мешал отрисовке.
  factory AnalyticsDatabase.open() => AnalyticsDatabase(LazyDatabase(() async {
        final dir = await getApplicationSupportDirectory();
        return NativeDatabase.createInBackground(File(p.join(dir.path, 'analytics_cache.sqlite')));
      }));

  factory AnalyticsDatabase.memory() => AnalyticsDatabase(NativeDatabase.memory());

  @override
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await customStatement(
              'CREATE INDEX IF NOT EXISTS ix_series_cache_device ON series_cache_entries (device_id)');
        },
        // это кеш: при смене схемы проще пересоздать, чем мигрировать
        onUpgrade: (m, from, to) async {
          await m.deleteTable(seriesCacheEntries.actualTableName);
          await m.createAll();
        },
      );
}

class DriftSeriesCacheStore implements SeriesCacheStore {
  DriftSeriesCacheStore(this._db);
  final AnalyticsDatabase _db;

  @override
  Future<CachedSeries?> read(String key) async {
    final row = await (_db.select(_db.seriesCacheEntries)..where((t) => t.cacheKey.equals(key)))
        .getSingleOrNull();
    if (row == null) return null;
    return CachedSeries(
      key: row.cacheKey,
      deviceId: row.deviceId,
      payload: row.payload,
      fetchedAt: DateTime.fromMillisecondsSinceEpoch(row.fetchedAtMs, isUtc: true),
      complete: row.complete,
    );
  }

  @override
  Future<void> write(CachedSeries e) => _db.into(_db.seriesCacheEntries).insertOnConflictUpdate(
        SeriesCacheEntriesCompanion.insert(
          cacheKey: e.key,
          deviceId: e.deviceId,
          payload: e.payload,
          fetchedAtMs: e.fetchedAt.toUtc().millisecondsSinceEpoch,
          complete: Value(e.complete),
        ),
      );

  @override
  Future<void> deleteDevice(String deviceId) =>
      (_db.delete(_db.seriesCacheEntries)..where((t) => t.deviceId.equals(deviceId))).go();

  @override
  Future<int> prune({required DateTime olderThan, int keep = 200}) async {
    final t = _db.seriesCacheEntries;
    var removed = await (_db.delete(t)
          ..where((r) =>
              r.complete.equals(false) &
              r.fetchedAtMs.isSmallerThanValue(olderThan.toUtc().millisecondsSinceEpoch)))
        .go();
    removed += await _db.customUpdate(
      'DELETE FROM series_cache_entries WHERE cache_key NOT IN '
      '(SELECT cache_key FROM series_cache_entries ORDER BY fetched_at_ms DESC LIMIT ?)',
      variables: [Variable.withInt(keep)],
      updates: {t},
      updateKind: UpdateKind.delete,
    );
    return removed;
  }
}
