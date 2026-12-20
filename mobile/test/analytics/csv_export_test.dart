import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/analytics/domain/csv_export.dart';
import 'package:mobile/features/analytics/domain/series.dart';

TelemetrySeries series({String deviceId = 'dev-000', String unit = '°C'}) => TelemetrySeries(
      deviceId: deviceId,
      metric: 'temperature',
      unit: unit,
      from: DateTime.utc(2026, 11, 10, 12),
      to: DateTime.utc(2026, 11, 10, 13),
      bucket: SeriesBucket.m15,
      source: 'telemetry_15m',
      points: [
        SeriesPoint(ts: DateTime.utc(2026, 11, 10, 12), min: 21.5, max: 22.75, avg: 22.123456789, count: 90),
        SeriesPoint(ts: DateTime.utc(2026, 11, 10, 12, 15), min: -0.5, max: 1000, avg: 0, count: 1),
      ],
      stats: SeriesStats.empty,
      fetchedAt: DateTime.utc(2026, 11, 10, 13),
    );

void main() {
  const tz = Duration(hours: 5); // Астана, UTC+5

  test('заголовки и строка: UTC + локальное время, точка как десятичный разделитель', () {
    final csv = CsvExport.build(series(), localOffset: tz, withBom: false);
    final lines = csv.split('\r\n');
    expect(lines[0], 'ts_utc,ts_local,device_id,metric,unit,bucket,min,avg,max,count');
    expect(lines[1],
        '2026-11-10T12:00:00Z,2026-11-10T17:00:00+05:00,dev-000,temperature,°C,15m,21.5,22.123457,22.75,90');
    expect(lines[2],
        '2026-11-10T12:15:00Z,2026-11-10T17:15:00+05:00,dev-000,temperature,°C,15m,-0.5,0,1000,1');
    expect(lines.last, isEmpty); // файл заканчивается CRLF
  });

  test('в числах нет запятых и экспоненты — число полей в каждой строке одинаково', () {
    final csv = CsvExport.build(series(), localOffset: tz, withBom: false);
    for (final line in csv.trim().split('\r\n')) {
      expect(line.split(',').length, CsvExport.header.length, reason: line);
    }
    expect(CsvExport.number(1e21), isNot(contains('e')));
    expect(CsvExport.number(0.1 + 0.2), '0.3');
    expect(CsvExport.number(-0.0), '0');
    expect(CsvExport.number(double.nan), '');
  });

  test('поля с запятой и кавычкой экранируются по RFC 4180', () {
    expect(CsvExport.escape('Гостиная, 2 этаж'), '"Гостиная, 2 этаж"');
    expect(CsvExport.escape('датчик "A"'), '"датчик ""A"""');
    expect(CsvExport.escape('dev-000'), 'dev-000');
    final csv = CsvExport.build(series(deviceId: 'a,b'), localOffset: tz, withBom: false);
    expect(csv, contains(',"a,b",'));
  });

  test('BOM для Excel и отрицательное смещение часового пояса', () {
    expect(CsvExport.build(series(), localOffset: tz).startsWith(CsvExport.bom), isTrue);
    expect(
      CsvExport.localIso(DateTime.utc(2026, 11, 10, 2, 30), offset: const Duration(hours: -3, minutes: -30)),
      '2026-11-09T23:00:00-03:30',
    );
  });

  test('имя файла: устройство, метрика, период (UTC), бакет', () {
    expect(CsvExport.fileName(series()),
        'dev-000_temperature_20261110T1200Z_20261110T1300Z_15m.csv');
  });
}
