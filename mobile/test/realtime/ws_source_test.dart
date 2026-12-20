import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/network/backoff.dart';
import 'package:mobile/features/devices/data/datasources/ws_realtime_source.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';

class FakeWs implements WsConnection {
  final incoming = StreamController<String>();
  final sent = <Map<String, dynamic>>[];
  bool closed = false;

  @override
  Stream<String> get messages => incoming.stream;

  @override
  void send(String text) => sent.add(jsonDecode(text) as Map<String, dynamic>);

  @override
  Future<void> close([int? code]) async {
    closed = true;
  }

  void push(Map<String, Object?> m) => incoming.add(jsonEncode(m));
  void serverClose() => incoming.close();
}

final t0 = DateTime.utc(2026, 10, 1, 12);

Map<String, Object?> tele(String id, int sec, double v) => {
      'type': 'telemetry',
      'device_id': id,
      'metric': 'temperature',
      'value': v,
      'unit': '°C',
      'ts': t0.add(Duration(seconds: sec)).toIso8601String(),
      'server_ts': t0.add(Duration(seconds: sec, milliseconds: 20)).toIso8601String(),
    };

TelemetryPoint pt(String id, int sec, double v) => TelemetryPoint(
    deviceId: id, metric: 'temperature', value: v, unit: '°C', ts: t0.add(Duration(seconds: sec)));

void main() {
  test('автомат: connecting -> catchingUp -> connected; auth первым, потом subscribe', () {
    fakeAsync((async) {
      final conns = <FakeWs>[];
      final src = WsRealtimeSource(
        uri: Uri.parse('ws://test/ws/telemetry'),
        connector: (_) async => (conns..add(FakeWs())).last,
        readToken: () => 'T',
        clock: () => t0,
      );
      final states = <ConnectionStatus>[];
      src.status.listen(states.add);
      src.setInterest({'d1', 'd2'});
      src.start();
      async.flushMicrotasks();
      expect(states, [ConnectionStatus.connecting, ConnectionStatus.catchingUp, ConnectionStatus.connected]);
      expect(conns.single.sent.first, {'op': 'auth', 'token': 'T'});
      expect(conns.single.sent[1], {'op': 'subscribe', 'device_ids': ['d1', 'd2']});
      src.dispose();
      async.flushMicrotasks();
    });
  });

  test('ping -> pong; подписка по видимости: diff и лимит 50', () {
    fakeAsync((async) {
      final ws = FakeWs();
      final src = WsRealtimeSource(
        uri: Uri.parse('ws://x'),
        connector: (_) async => ws,
        readToken: () => 'T',
        clock: () => t0,
      );
      src.setInterest({'a', 'b'});
      src.start();
      async.flushMicrotasks();
      ws.push({'type': 'ping', 'ts': 1});
      async.flushMicrotasks();
      expect(ws.sent.last['op'], 'pong');

      src.setInterest({'b', 'c'});
      expect(ws.sent.reversed.take(2).map((m) => m['op']).toSet(), {'subscribe', 'unsubscribe'});
      src.setInterest({for (var i = 0; i < 80; i++) 'd$i'});
      expect(src.interest.length, 50);
      src.dispose();
      async.flushMicrotasks();
    });
  });

  test('catch-up после разрыва: нет дыр и нет дублей на стыке', () {
    fakeAsync((async) {
      final conns = <FakeWs>[];
      final src = WsRealtimeSource(
        uri: Uri.parse('ws://x'),
        connector: (_) async => (conns..add(FakeWs())).last,
        readToken: () => 'T',
        clock: () => t0.add(const Duration(minutes: 1)),
        backoff: Backoff(base: const Duration(milliseconds: 100), random: Random(1)),
        // REST отдаёт точки 10..30 с (часть из них придёт и по live)
        catchUp: (id, since) async {
          await Future<void>.delayed(const Duration(milliseconds: 500)); // REST «медленный»
          return [
            for (var s = 10; s <= 30; s += 10)
              if (t0.add(Duration(seconds: s)).isAfter(since)) pt(id, s, s.toDouble()),
          ];
        },
      );
      final got = <int>[];
      src.events.listen((e) {
        if (e is TelemetryEvent) got.add(e.point.ts.difference(t0).inSeconds);
      });
      src.setInterest({'d1'});
      src.start();
      async.flushMicrotasks();
      conns[0].push(tele('d1', 0, 0));
      async.flushMicrotasks();

      conns[0].serverClose(); // разрыв; пока нас не было, были точки 10, 20, 30
      async.elapse(const Duration(milliseconds: 300));
      expect(conns, hasLength(2));
      expect(src.currentStatus, ConnectionStatus.catchingUp);
      // во время catch-up live уже прислал 30 и 40 (буферизуются; 30 — дубль с REST)
      conns[1].push(tele('d1', 30, 30));
      conns[1].push(tele('d1', 40, 40));
      async.elapse(const Duration(seconds: 1));

      expect(got, [0, 10, 20, 30, 40]); // без дыр и без дублей
      expect(src.stats.duplicatesDropped, greaterThanOrEqualTo(1));
      expect(src.currentStatus, ConnectionStatus.connected);
      src.dispose();
      async.flushMicrotasks();
    });
  });

  test('heartbeat watchdog: 45 с тишины -> переподключение с backoff', () {
    fakeAsync((async) {
      final conns = <FakeWs>[];
      final src = WsRealtimeSource(
        uri: Uri.parse('ws://x'),
        connector: (_) async => (conns..add(FakeWs())).last,
        readToken: () => 'T',
        backoff: Backoff(base: const Duration(seconds: 1), random: Random(2)),
      );
      final states = <ConnectionStatus>[];
      src.status.listen(states.add);
      src.start();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 44));
      expect(conns, hasLength(1));
      async.elapse(const Duration(seconds: 2));
      expect(states, contains(ConnectionStatus.backoff));
      expect(conns.first.closed, isTrue);
      async.elapse(const Duration(seconds: 2));
      expect(conns, hasLength(2));
      src.dispose();
      async.flushMicrotasks();
    });
  });

  test('после 3 неудач -> polling раз в 30 с (graceful degradation)', () {
    fakeAsync((async) {
      var polls = 0;
      final src = WsRealtimeSource(
        uri: Uri.parse('ws://x'),
        connector: (_) async => throw Exception('refused'),
        readToken: () => 'T',
        poll: () async => polls++,
        backoff: Backoff(base: const Duration(milliseconds: 100), max: const Duration(seconds: 1), random: Random(3)),
      );
      src.start();
      async.elapse(const Duration(seconds: 5));
      expect(src.currentStatus, ConnectionStatus.polling);
      expect(polls, greaterThanOrEqualTo(1));
      final before = polls;
      async.elapse(const Duration(seconds: 61));
      expect(polls - before, 2);
      src.dispose();
      async.flushMicrotasks();
    });
  });

  test('Backoff: экспонента с full jitter, верхняя граница соблюдается', () {
    final b = Backoff(base: const Duration(milliseconds: 500), max: const Duration(seconds: 30), random: Random(4));
    expect(b.ceilingFor(0), const Duration(milliseconds: 500));
    expect(b.ceilingFor(3), const Duration(seconds: 4));
    expect(b.ceilingFor(20), const Duration(seconds: 30));
    for (var i = 0; i < 50; i++) {
      final ceil = b.ceilingFor(b.attempt);
      expect(b.next(), lessThanOrEqualTo(ceil));
    }
  });
}
