// Lab 12, шаг 13d: время полной синхронизации после «6 ч offline + 20 команд».
//
// Эмулятор против стенда (TLS + пиннинг, PostgreSQL, симулятор шлёт ack).
// Состояние «6 ч без сети» собирается так:
//  * pull: курсор ставится на «6 ч назад» по всем сущностям — сервер отдаёт
//    ровно то, что накопилось за 6 ч (устройства, команды, алерты);
//  * push: в очереди 20 команд relay по 4 на dev-000…004.
//    A) все 20 нажаты в последние ~90 с перед появлением сети (срок не вышел);
//    B) 10 нажаты 1–6 ч назад (срок вышел: отправлять нельзя) + 10 свежих.
// Засекается: «сеть появилась» → в очереди нет queued/sending/sent.
// 5 повторов каждого варианта. Запуск: ./run.sh sync-bench
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mobile/domain/entities/device_command.dart';
import 'package:mobile/features/sync/domain/outbox.dart';
import 'package:uuid/uuid.dart';

import 'support/rig.dart';

const reps = 5;
const devs = ['dev-000', 'dev-001', 'dev-002', 'dev-003', 'dev-004'];
const active = {OutboxStatus.queued, OutboxStatus.sending, OutboxStatus.sent};

String cursorAt(DateTime t) {
  final iso = t.toUtc().toIso8601String();
  final raw = jsonEncode({for (final k in ['alerts', 'commands', 'devices']) k: [iso, '']});
  return base64Url.encode(utf8.encode(raw)).replaceAll('=', '');
}

Future<Map<String, Object>> runOnce(String token, {required bool withExpired}) async {
  final rig = await Rig.create(token);
  try {
    await rig.engine.sync(reason: 'initial');
    rig.cable.connected = false;
    final now = DateTime.now().toUtc();
    var n = 0;
    for (var i = 0; i < 20; i++) {
      final dev = devs[i % devs.length];
      final old = withExpired && i.isOdd;
      // свежие — в последние 90 с; старые — равномерно 1…6 ч назад
      final at = old ? now.subtract(Duration(minutes: 60 + 30 * (i ~/ 2))) : now.subtract(Duration(seconds: 90 - 4 * i));
      await withClock(Clock.fixed(at), () => rig.engine.enqueueCommand(DeviceCommand(
          commandId: const Uuid().v4(), deviceId: dev, name: 'set_power', params: {'on': i.isEven}, createdAt: at)));
      n++;
    }
    await rig.local.saveCursor(cursorAt(now.subtract(const Duration(hours: 6))));
    final r0 = rig.cable.requests;
    final b0 = rig.cable.bytesIn;

    rig.cable.connected = true;
    final sw = Stopwatch()..start();
    var passes = 0, pulledDev = 0, pulledCmd = 0, pulledAl = 0, pages = 0, pushed = 0;
    int left;
    do {
      final r = await rig.engine.sync(reason: 'bench', now: true);
      passes++;
      pushed += r.pushed;
      pulledDev += r.pulledDevices;
      pulledCmd += r.pulledCommands;
      pulledAl += r.pulledAlerts;
      pages += r.pages;
      left = (await rig.outbox.watchAll().first).where((e) => active.contains(e.status)).length;
      if (left > 0) await Future<void>.delayed(const Duration(milliseconds: 300));
    } while (left > 0 && sw.elapsed < const Duration(minutes: 2));
    sw.stop();
    final all = await rig.outbox.watchAll().first;
    int count(OutboxStatus s) => all.where((e) => e.status == s).length;
    return {
      'ms': sw.elapsedMilliseconds,
      'passes': passes,
      'requests': rig.cable.requests - r0,
      'kb_in': ((rig.cable.bytesIn - b0) / 1024).round(),
      'queued': n,
      'pushed': pushed,
      'confirmed': count(OutboxStatus.confirmed),
      'expired': count(OutboxStatus.expired),
      'failed': count(OutboxStatus.failed),
      'left': left,
      'pulled': '$pulledDev/$pulledCmd/$pulledAl',
      'pages': pages,
    };
  } finally {
    await rig.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late String token;
  setUpAll(() async => token = await login());

  for (final withExpired in [false, true]) {
    final name = withExpired ? 'B: 10 просроченных (1–6 ч) + 10 свежих' : 'A: 20 свежих команд';
    testWidgets('6 ч offline, $name', (t) async {
      final ms = <int>[];
      for (var i = 0; i < reps; i++) {
        final r = await runOnce(token, withExpired: withExpired);
        // ignore: avoid_print
        print('BENCH ${withExpired ? 'B' : 'A'}#${i + 1} ${jsonEncode(r)}');
        expect(r['left'], 0);
        expect(r['failed'], 0);
        expect(r['confirmed'], withExpired ? 10 : 20);
        expect(r['expired'], withExpired ? 10 : 0);
        ms.add(r['ms']! as int);
        // лимит Lab 11 — 30 команд/мин на устройство: 4×5 за прогон, пауза между прогонами не нужна
      }
      ms.sort();
      // ignore: avoid_print
      print('BENCH ${withExpired ? 'B' : 'A'} итог: медиана ${ms[ms.length ~/ 2]} мс, min ${ms.first}, max ${ms.last} (n=$reps)');
    }, timeout: const Timeout(Duration(minutes: 15)));
  }
}
