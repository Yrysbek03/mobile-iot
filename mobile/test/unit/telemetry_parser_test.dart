import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/domain/entities/telemetry_point.dart';
import 'package:mobile/domain/telemetry/telemetry_parser.dart';

final now = DateTime.utc(2026, 10, 1, 12);
final parser = TelemetryParser(clock: () => now);

String rec({
  Object? deviceId = 'd1',
  Object? metric = 'temperature',
  Object? value = 21.5,
  Object? unit = '°C',
  Object? ts = '2026-10-01T11:59:00Z',
}) =>
    jsonEncode({
      if (deviceId != null) 'device_id': deviceId,
      if (metric != null) 'metric': metric,
      if (value != null) 'value': value,
      if (unit != null) 'unit': unit,
      if (ts != null) 'ts': ts,
    });

RejectReason? reasonOf(ParseResult r) => r is ParseRejected ? r.reason : null;

void main() {
  group('TelemetryParser — 10 проверок', () {
    test('валидная запись принимается, время в UTC', () {
      final r = parser.parseLine(rec());
      expect(r, isA<ParseOk>());
      final p = (r as ParseOk).point;
      expect(p.deviceId, 'd1');
      expect(p.value, 21.5);
      expect(p.ts.isUtc, isTrue);
    });

    test('1. тип: битый JSON', () {
      expect(reasonOf(parser.parseLine('{"device_id":"d1","metric":')),
          RejectReason.invalidJson);
    });

    test('1. тип: не объект и value-строка', () {
      expect(reasonOf(parser.parseLine('[1,2,3]')), RejectReason.notAnObject);
      expect(reasonOf(parser.parseLine(rec(value: '21.5'))),
          RejectReason.typeMismatch);
    });

    test('2. общий диапазон: 1e300', () {
      expect(reasonOf(parser.parseLine(rec(value: 1e300))),
          RejectReason.outOfGenericRange);
    });

    test('3. isFinite: голый NaN и Infinity в JSON', () {
      const nan =
          '{"device_id":"d1","metric":"temperature","value":NaN,"unit":"°C","ts":"2026-10-01T11:59:00Z"}';
      const inf =
          '{"device_id":"d1","metric":"temperature","value":-Infinity,"unit":"°C","ts":"2026-10-01T11:59:00Z"}';
      expect(reasonOf(parser.parseLine(nan)), RejectReason.nonFinite);
      expect(reasonOf(parser.parseLine(inf)), RejectReason.nonFinite);
    });

    test('4. дата не парсится', () {
      expect(reasonOf(parser.parseLine(rec(ts: 'yesterday'))),
          RejectReason.badTimestamp);
      expect(reasonOf(parser.parseLine(rec(ts: null))), RejectReason.badTimestamp);
    });

    test('5. время из будущего (> 5 мин) отбрасывается, 4 мин — допустимо', () {
      expect(reasonOf(parser.parseLine(rec(ts: '2026-10-01T12:06:00Z'))),
          RejectReason.futureTimestamp);
      expect(parser.parseLine(rec(ts: '2026-10-01T12:04:00Z')), isA<ParseOk>());
    });

    test('6. слишком старое (> 30 дней)', () {
      expect(reasonOf(parser.parseLine(rec(ts: '2026-08-01T00:00:00Z'))),
          RejectReason.tooOld);
    });

    test('7. пустой device_id', () {
      expect(reasonOf(parser.parseLine(rec(deviceId: '  '))),
          RejectReason.emptyDeviceId);
      expect(reasonOf(parser.parseLine(rec(deviceId: null))),
          RejectReason.emptyDeviceId);
    });

    test('8. неизвестная метрика', () {
      expect(reasonOf(parser.parseLine(rec(metric: 'flux_capacitor'))),
          RejectReason.unknownMetric);
    });

    test('9. физический диапазон: отрицательная влажность', () {
      expect(reasonOf(parser.parseLine(rec(metric: 'humidity', unit: '%', value: -3))),
          RejectReason.outOfPhysicalRange);
    });

    test('10. единица: отсутствует / не та', () {
      expect(reasonOf(parser.parseLine(rec(unit: null))), RejectReason.missingUnit);
      expect(reasonOf(parser.parseLine(rec(unit: 'kg'))), RejectReason.unitMismatch);
    });

    test('время без зоны трактуется как UTC; epoch-секунды и мс', () {
      final a = parser.parseLine(rec(ts: '2026-10-01T11:00:00')) as ParseOk;
      expect(a.point.ts, DateTime.utc(2026, 10, 1, 11));
      final sec = now.millisecondsSinceEpoch ~/ 1000 - 60;
      final b = parser.parseLine(rec(ts: sec)) as ParseOk;
      final c = parser.parseLine(rec(ts: sec * 1000)) as ParseOk;
      expect(b.point.ts, c.point.ts);
    });

    test('строка mosquitto_sub -v ("topic {json}") разбирается', () {
      final r = parser.parseLine('tenants/t1/devices/d1/telemetry ${rec()}');
      expect(r, isA<ParseOk>());
    });

    test('TelemetryPoint.tryParse делегирует парсеру', () {
      expect(TelemetryPoint.tryParse(rec(), now: now), isA<ParseOk>());
    });

    test('expandTelemetryPayload: плоский multi-metric payload', () {
      final recs = expandTelemetryPayload(
          {'ts': '2026-10-01T11:59:00Z', 'temperature': 21, 'humidity': 40, 'rssi': -60});
      expect(recs.map((e) => e['metric']), containsAll(['temperature', 'humidity']));
      expect(recs, hasLength(2));
    });
  });

  test('property-based: парсер НИКОГДА не бросает исключение', () {
    final rnd = Random(2026);
    Object? randomJson(int depth) {
      switch (rnd.nextInt(depth > 2 ? 5 : 7)) {
        case 0:
          return null;
        case 1:
          return rnd.nextBool();
        case 2:
          return (rnd.nextDouble() - 0.5) * pow(10.0, rnd.nextInt(320));
        case 3:
          return String.fromCharCodes(
              List.generate(rnd.nextInt(12), (_) => 32 + rnd.nextInt(1000)));
        case 4:
          return rnd.nextInt(1 << 31) * (rnd.nextBool() ? 1 : -1);
        case 5:
          return List.generate(rnd.nextInt(4), (_) => randomJson(depth + 1));
        default:
          final keys = ['device_id', 'metric', 'value', 'unit', 'ts', 'x'];
          return {
            for (final k in keys)
              if (rnd.nextBool()) k: randomJson(depth + 1),
          };
      }
    }

    for (var i = 0; i < 5000; i++) {
      final obj = randomJson(0);
      String line;
      try {
        line = jsonEncode(obj);
      } catch (_) {
        line = '$obj';
      }
      if (rnd.nextInt(4) == 0 && line.isNotEmpty) {
        line = line.substring(0, rnd.nextInt(line.length)); // обрезка
      }
      expect(() => parser.parseLine(line), returnsNormally, reason: line);
      expect(() => parser.parseObject(obj), returnsNormally);
    }
  });
}
