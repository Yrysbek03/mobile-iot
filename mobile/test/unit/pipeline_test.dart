import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/pipeline/telemetry_pipeline.dart';
import 'package:mobile/domain/telemetry/telemetry_parser.dart';

final now = DateTime.utc(2026, 10, 1, 12);

String line(String dev, double v, int sec, {String metric = 'temperature'}) =>
    jsonEncode({
      'device_id': dev,
      'metric': metric,
      'value': v,
      'unit': metric == 'temperature' ? '°C' : '%',
      'ts': DateTime.utc(2026, 10, 1, 11).add(Duration(seconds: sec)).toIso8601String(),
    });

TelemetryPipeline makePipeline({Duration interval = const Duration(seconds: 5), DateTime? at}) =>
    TelemetryPipeline(
      config: PipelineConfig(expectedInterval: interval),
      parser: TelemetryParser(clock: () => at ?? now),
    );

void main() {
  test('битая строка -> ErrorEvent, поток НЕ закрывается', () async {
    final p = makePipeline();
    final events = await Stream.fromIterable([
      line('d1', 21, 0),
      '{garbage',
      line('d1', 21.2, 5),
    ]).transform(p.transformer).toList();

    expect(events.whereType<PointEvent>(), hasLength(2));
    expect(events.whereType<ErrorEvent>().single.reason, RejectReason.invalidJson);
  });

  test('ошибка ИСТОЧНИКА превращается в событие, обработка продолжается', () async {
    final p = makePipeline();
    final c = StreamController<String>();
    final f = c.stream.transform(p.transformer).toList();
    c
      ..add(line('d1', 21, 0))
      ..addError(const SocketException('broken pipe'))
      ..add(line('d1', 22, 5));
    await c.close();
    final events = await f;
    expect(events.whereType<PointEvent>(), hasLength(2));
    expect(events.whereType<ErrorEvent>().single.reason, isNull);
    expect(p.metrics.sourceErrors, 1);
  });

  test('дубликаты считаются и не проходят дальше', () {
    final p = makePipeline();
    final l = line('d1', 21, 0);
    p.processAll([l, l, l, line('d1', 21, 5)]);
    expect(p.metrics.accepted, 2);
    expect(p.metrics.duplicates, 2);
  });

  test('порог с гистерезисом выдаёт raise и clear', () {
    final p = makePipeline();
    final ev = p.processAll([
      line('d1', 25, 0),
      line('d1', 31, 5),
      line('d1', 29, 10),
      line('d1', 27, 15),
    ]);
    final alerts = ev.whereType<AlertEvent>().map((e) => e.alert.kind.name).toList();
    expect(alerts, ['thresholdRaised', 'thresholdCleared']);
  });

  test('synthetic fixture: числа совпадают с эталоном генератора', () {
    final file = File('test/fixtures/telemetry_synthetic.jsonl');
    final p = makePipeline(
      interval: const Duration(seconds: 30),
      at: DateTime.utc(2026, 10, 1, 2, 39, 30),
    );
    p.processAll(file.readAsLinesSync());
    final m = p.metrics;
    // ignore: avoid_print
    print(m.format());
    expect(m.received, 5000);
    expect(m.duplicates, 47);
    expect(m.rejected[RejectReason.invalidJson], 12);
    expect(m.rejected[RejectReason.nonFinite], 8);
    expect(m.rejected[RejectReason.futureTimestamp], 5);
    expect(m.rejected[RejectReason.outOfPhysicalRange], 3);
    expect(m.accepted, 4925);
    expect(m.gaps, 2);
    expect(m.alerts, greaterThanOrEqualTo(3));
  });

  final courseFixture = File('test/fixtures/telemetry_stream.jsonl');
  test(
    'fixture курса (telemetry_stream.jsonl): 47/12/8/5/3 + разрыв 40 мин',
    () {
      final lines = courseFixture.readAsLinesSync();
      // «сейчас» = конец потока (fixture исторический)
      final ts = lines
          .map((l) {
            try {
              final m = jsonDecode(l);
              return m is Map ? TelemetryParser.parseTimestamp(m['ts']) : null;
            } catch (_) {
              return null;
            }
          })
          .whereType<DateTime>()
          .toList()
        ..sort();
      final at = ts[ts.length - 10].add(const Duration(minutes: 1));
      final p = makePipeline(at: at);
      final events = p.processAll(lines);
      // ignore: avoid_print
      print(p.metrics.format());
      expect(p.metrics.duplicates, 47);
      expect(p.metrics.rejected[RejectReason.invalidJson], 12);
      expect(p.metrics.rejected[RejectReason.nonFinite], 8);
      expect(p.metrics.rejected[RejectReason.futureTimestamp], 5);
      expect(p.metrics.rejected[RejectReason.outOfPhysicalRange], 3);
      final gaps = events.whereType<GapEvent>().map((e) => e.gap.duration);
      expect(gaps.any((d) => d >= const Duration(minutes: 39)), isTrue);
    },
    skip: courseFixture.existsSync() ? false : 'нет файла fixture курса',
  );
}
