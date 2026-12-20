// Lab 12, шаг 13a: размер локальной БД после 24 ч потока симулятора.
//
// Метод: фикстура ровно на сутки потока стенда — 5 устройств × 3 метрики,
// раз в 10 с (8640 тиков × 15 = 129 600 точек), пачками по тику, как пишет
// DriftDeviceStore. Время подменено (clock), поэтому лимит 7 дней считается
// от «текущего» момента фикстуры. Файл SQLite на диске (WAL, как в приложении).
// Два варианта: с лимитом (2000 точек на ряд, 7 дней) и без лимита.
//
//   flutter test test/bench --dart-define=BENCH=true     (./run.sh db-size)
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/db/app_database.dart';
import 'package:mobile/domain/entities/telemetry_point.dart';
import 'package:mobile/features/sync/data/telemetry_cache_store.dart';

const bench = bool.fromEnvironment('BENCH');
const devices = 5;
const metrics = ['temperature', 'humidity', 'illuminance'];
const units = ['°C', '%', 'lx'];
const step = Duration(seconds: 10);
const ticks = 24 * 3600 ~/ 10; // 8640

int sizeOf(String path) => [path, '$path-wal', '$path-shm']
    .map(File.new)
    .where((f) => f.existsSync())
    .fold(0, (s, f) => s + f.lengthSync());

String kb(int b) => '${(b / 1024).toStringAsFixed(0)} КБ';

Future<String> run({required bool limited}) async {
  final dir = Directory.systemTemp.createTempSync('lab12_db_');
  final path = '${dir.path}/alerts.sqlite';
  final db = AppDatabase.file(File(path));
  final store = limited
      ? TelemetryCacheStore(db)
      : TelemetryCacheStore(db, maxPerSeries: 1 << 30, maxAge: const Duration(days: 36500));
  final start = DateTime.utc(2026, 12, 1);
  final lat = <int>[];
  for (var i = 0; i < ticks; i++) {
    final now = start.add(step * i);
    final batch = [
      for (var d = 0; d < devices; d++)
        for (var m = 0; m < metrics.length; m++)
          TelemetryPoint(
              deviceId: 'dev-00$d', metric: metrics[m], value: 20 + m + (i % 97) / 10, unit: units[m], ts: now),
    ];
    final sw = Stopwatch()..start();
    await withClock(Clock.fixed(now), () => store.insertBatch(batch));
    lat.add(sw.elapsedMicroseconds);
  }
  final rows = await store.count();
  // лимит держит размер: ровно устройства × метрики × 2000, а не время работы
  if (limited) expect(rows, devices * metrics.length * 2000);
  final live = sizeOf(path);
  await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
  final checkpointed = sizeOf(path);
  await db.customStatement('VACUUM');
  await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
  final vacuumed = sizeOf(path);
  final perRow = await db.customSelect('SELECT page_count * page_size AS b FROM pragma_page_count(), pragma_page_size()')
      .getSingle();
  await db.close();
  dir.deleteSync(recursive: true);
  lat.sort();
  double ms(int us) => us / 1000;
  return '${limited ? 'С лимитом (2000/ряд, 7 дн)' : 'Без лимита             '}: '
      'строк ${rows.toString().padLeft(6)}; файл+WAL сразу ${kb(live)}, после checkpoint ${kb(checkpointed)}, '
      'после VACUUM ${kb(vacuumed)} (${(vacuumed / rows).toStringAsFixed(1)} Б/строку; страниц ${perRow.read<int>('b') ~/ 4096}); '
      'вставка пачки 15 точек + очистка: p50 ${ms(lat[lat.length ~/ 2]).toStringAsFixed(2)} мс, '
      'p95 ${ms(lat[lat.length * 95 ~/ 100]).toStringAsFixed(2)} мс, max ${ms(lat.last).toStringAsFixed(1)} мс';
}

void main() {
  test('24 ч потока 5×3 раз в 10 с: размер БД с лимитом и без', () async {
    // ignore: avoid_print
    print('Фикстура: $devices устройств × ${metrics.length} метрики × $ticks тиков = ${devices * metrics.length * ticks} точек');
    for (final limited in [true, false]) {
      final line = await run(limited: limited);
      // ignore: avoid_print
      print(line);
    }
  }, skip: !bench, timeout: const Timeout(Duration(minutes: 30)));
}
