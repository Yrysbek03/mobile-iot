// Lab 2 CLI.
//
//   dart run tools/telemetry_cli.dart test/fixtures/telemetry_stream.jsonl
//   mosquitto_sub -h localhost -t 'tenants/+/devices/+/telemetry' | dart run tools/telemetry_cli.dart
//   dart run tools/telemetry_cli.dart --mqtt=localhost:1883 --topic='tenants/+/devices/+/telemetry' --user=u --pass=p
//   dart run tools/telemetry_cli.dart --bench=100000
//
// Флаги: --interval=<сек> (ожидаемый интервал, default 5), --quiet, --json,
//        --show-errors, --duration=<сек> (для живого потока).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:mobile/core/pipeline/telemetry_pipeline.dart';
import 'package:mobile/domain/telemetry/telemetry_parser.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

Future<void> main(List<String> argv) async {
  final args = _Args.parse(argv);

  if (args.options.containsKey('bench')) {
    await runBenchmark(int.tryParse(args.options['bench']!) ?? 100000);
    return;
  }

  final interval = Duration(
      milliseconds:
          ((double.tryParse(args.options['interval'] ?? '') ?? 5) * 1000).round());
  // --now=2026-10-01T12:00:00Z — «текущее время» для проверок future/tooOld
  // при прогоне исторического fixture-файла.
  // --now=auto (только для файла): «сейчас» = конец исторического потока.
  DateTime? fixedNow = TelemetryParser.parseTimestamp(args.options['now']);
  if (args.options['now'] == 'auto' && args.positional.isNotEmpty) {
    fixedNow = _autoNow(File(args.positional.first).readAsLinesSync());
    stdout.writeln('--now=auto -> ${fixedNow?.toIso8601String()}');
  }
  final now0 = fixedNow;
  final pipeline = TelemetryPipeline(
    config: PipelineConfig(expectedInterval: interval),
    parser: TelemetryParser(clock: now0 == null ? null : () => now0),
  );

  final Stream<String> lines;
  MqttServerClient? mqtt;
  if (args.options.containsKey('mqtt')) {
    final r = await _mqttLines(args);
    lines = r.$1;
    mqtt = r.$2;
  } else if (args.positional.isNotEmpty && args.positional.first != '-') {
    lines = File(args.positional.first)
        .openRead()
        .transform(utf8.decoder)
        .transform(const LineSplitter());
  } else {
    lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  }

  final sw = Stopwatch()..start();
  final done = Completer<void>();
  late final StreamSubscription<PipelineEvent> sub;

  Future<void> finish() async {
    if (done.isCompleted) return;
    await sub.cancel(); // без cancel процесс может не завершиться
    mqtt?.disconnect();
    sw.stop();
    stdout.writeln();
    if (args.flags.contains('json')) {
      stdout.writeln(const JsonEncoder.withIndent('  ')
          .convert(pipeline.metrics.toJson()));
    } else {
      stdout.write(pipeline.metrics.format());
    }
    stdout.writeln('время: ${sw.elapsedMilliseconds} мс');
    done.complete();
  }

  sub = lines.transform(pipeline.transformer).listen(
    (e) {
      switch (e) {
        case AlertEvent(:final alert):
          if (!args.flags.contains('quiet')) {
            stdout.writeln('[${alert.level.name.toUpperCase()}] '
                '${alert.ts.toIso8601String()} ${alert.deviceId}: ${alert.message}');
          }
        case GapEvent(:final gap):
          if (!args.flags.contains('quiet')) stdout.writeln('[GAP] $gap');
        case ErrorEvent(:final lineNo, :final reason, :final detail):
          if (args.flags.contains('show-errors')) {
            stderr.writeln('[REJECT line $lineNo] '
                '${reason?.name ?? 'source'} $detail');
          }
        case PointEvent():
          break;
      }
    },
    onDone: finish,
  );

  _onSignal(ProcessSignal.sigint, finish);
  final dur = int.tryParse(args.options['duration'] ?? '');
  if (dur != null) Timer(Duration(seconds: dur), finish);

  await done.future;
  exit(0);
}

/// Конец потока: 10-я с конца метка времени + 1 мин (записи «из будущего»
/// единичны и не сдвигают оценку).
DateTime? _autoNow(List<String> lines) {
  final ts = <DateTime>[];
  for (final l in lines) {
    try {
      final m = jsonDecode(l);
      final t = m is Map ? TelemetryParser.parseTimestamp(m['ts'] ?? m['timestamp']) : null;
      if (t != null) ts.add(t);
    } catch (_) {
      // битая строка — пропускаем
    }
  }
  if (ts.isEmpty) return null;
  ts.sort();
  return ts[ts.length > 10 ? ts.length - 10 : ts.length - 1].add(const Duration(minutes: 1));
}

void _onSignal(ProcessSignal s, Future<void> Function() cb) {
  try {
    s.watch().listen((_) => cb());
  } catch (_) {/* платформа не поддерживает сигнал */}
}

Future<(Stream<String>, MqttServerClient)> _mqttLines(_Args args) async {
  final hp = args.options['mqtt']!.split(':');
  final host = hp.first;
  final port = hp.length > 1 ? int.parse(hp[1]) : 1883;
  final topic = args.options['topic'] ?? 'tenants/+/devices/+/telemetry';
  final id = 'cli-$pid-${DateTime.now().millisecondsSinceEpoch}';
  final client = MqttServerClient.withPort(host, id, port)
    ..logging(on: false)
    ..keepAlivePeriod = 30;
  var msg = MqttConnectMessage().withClientIdentifier(id).startClean();
  final user = args.options['user'];
  if (user != null) msg = msg.authenticateAs(user, args.options['pass'] ?? '');
  client.connectionMessage = msg;
  await client.connect();
  client.subscribe(topic, MqttQos.atMostOnce);

  final controller = StreamController<String>();
  client.updates!.listen((messages) {
    for (final m in messages) {
      final pub = m.payload as MqttPublishMessage;
      final text = MqttPublishPayload.bytesToStringAsString(pub.payload.message);
      final parts = m.topic.split('/');
      final deviceId = parts.length >= 4 ? parts[3] : null;
      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        controller.add(text); // пусть парсер посчитает invalidJson
        continue;
      }
      for (final rec in expandTelemetryPayload(decoded)) {
        if (deviceId != null && rec['device_id'] == null) {
          rec['device_id'] = deviceId;
        }
        controller.add(jsonEncode(rec));
      }
    }
  });
  client.onDisconnected = () => controller.close();
  return (controller.stream, client);
}

// ---------------------------------------------------------------- benchmark

List<String> _syntheticLines(int n) {
  final start = DateTime.now().toUtc().subtract(const Duration(days: 1));
  return List.generate(n, (i) {
    final ts = start.add(Duration(seconds: i ~/ 8));
    final dev = 'd${i % 8}';
    final temp = 20 + (i % 100) / 10;
    return '{"device_id":"$dev","metric":"temperature","value":$temp,'
        '"unit":"°C","ts":"${ts.toIso8601String()}"}';
  });
}

int _parseBatch(List<String> lines) {
  final p = TelemetryParser();
  var ok = 0;
  for (final l in lines) {
    if (p.parseLine(l) is ParseOk) ok++;
  }
  return ok;
}

Future<void> runBenchmark(int n) async {
  final lines = _syntheticLines(n);
  stdout.writeln('Бенчмарк: $n точек (запускайте в release: dart compile exe / dart run)');

  // прогрев JIT
  _parseBatch(lines.take(5000).toList());

  final sw = Stopwatch()..start();
  final pipeline = TelemetryPipeline();
  pipeline.processAll(lines);
  stdout.writeln('1) полный конвейер, main isolate : ${sw.elapsedMilliseconds} мс');

  sw
    ..reset()
    ..start();
  final ok1 = _parseBatch(lines);
  stdout.writeln('2) только парсинг, main isolate  : ${sw.elapsedMilliseconds} мс (ok=$ok1)');

  sw
    ..reset()
    ..start();
  final ok2 = await Isolate.run(() => _parseBatch(lines));
  stdout.writeln('3) парсинг в Isolate.run         : ${sw.elapsedMilliseconds} мс (ok=$ok2)');

  const workers = 4;
  final chunk = (n / workers).ceil();
  sw
    ..reset()
    ..start();
  final parts = await Future.wait([
    for (var i = 0; i < workers; i++)
      Isolate.run(() => _parseBatch(
          lines.sublist(i * chunk, ((i + 1) * chunk).clamp(0, n)))),
  ]);
  stdout.writeln('4) парсинг в $workers изолятах        : ${sw.elapsedMilliseconds} мс '
      '(ok=${parts.fold<int>(0, (a, b) => a + b)})');
  stdout.writeln('Вывод: Isolate.run не ускоряет одну задачу (копирование данных + '
      'старт изолята), но освобождает UI-поток; выигрыш по времени даёт '
      'только параллельная обработка на нескольких ядрах.');
}

class _Args {
  _Args(this.positional, this.options, this.flags);
  final List<String> positional;
  final Map<String, String> options;
  final Set<String> flags;

  static _Args parse(List<String> argv) {
    final pos = <String>[];
    final opts = <String, String>{};
    final flags = <String>{};
    for (final a in argv) {
      if (a.startsWith('--')) {
        final i = a.indexOf('=');
        if (i > 0) {
          opts[a.substring(2, i)] = a.substring(i + 1);
        } else {
          flags.add(a.substring(2));
        }
      } else {
        pos.add(a);
      }
    }
    return _Args(pos, opts, flags);
  }
}
