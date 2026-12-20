import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/devices/data/datasources/mqtt_telemetry_source.dart';
import 'package:mobile/features/devices/data/datasources/mqtt_transport.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';

/// Фейковый брокер: записывает подписки/публикации, позволяет «прислать» сообщение.
class FakeTransport implements MqttTransport {
  final subs = <String, int>{};
  final published = <(String, String, int)>[];
  final _msgs = StreamController<MqttIncoming>.broadcast();
  void Function()? _onDisc;
  bool connected = false;
  int connects = 0;
  Object? failWith;
  String? lastClientId;

  @override
  Future<void> connect({required String clientId, String? username, String? password, Duration keepAlive = const Duration(seconds: 60)}) async {
    connects++;
    lastClientId = clientId;
    final f = failWith;
    if (f != null) throw f;
    connected = true;
  }

  @override
  void subscribe(String topic, int qos) => subs[topic] = qos;

  @override
  void publish(String topic, String payload, {int qos = 1, bool retain = false}) =>
      published.add((topic, payload, qos));

  @override
  Stream<MqttIncoming> get messages => _msgs.stream;

  @override
  set onDisconnected(void Function()? cb) => _onDisc = cb;

  @override
  bool get isConnected => connected;

  @override
  void disconnect() => connected = false;

  void deliver(String topic, String payload, {bool retained = false}) =>
      _msgs.add(MqttIncoming(topic, payload, retained: retained));

  void dropConnection() {
    connected = false;
    _onDisc?.call();
  }
}

MqttTelemetrySource make(FakeTransport t) => MqttTelemetrySource(
      transport: t,
      clientId: 'mobile-u1-abc123',
      tenant: 't1',
      commandTimeout: const Duration(seconds: 15),
    );

const base = 'tenants/t1/devices';

void main() {
  test('подключение: уникальный clientId, подписки с правильными QoS', () async {
    final t = FakeTransport();
    final s = make(t);
    await s.start();
    expect(s.currentStatus, ConnectionStatus.connected);
    expect(t.lastClientId, 'mobile-u1-abc123');
    expect(t.subs, {
      '$base/+/telemetry': 0,
      '$base/+/status': 1,
      '$base/+/commands/res': 1,
    });
    await s.dispose();
  });

  test('телеметрия: device_id из топика, multi-metric payload, битый payload не рвёт поток', () async {
    final t = FakeTransport();
    final s = make(t);
    final got = <TelemetryPoint>[];
    s.events.listen((e) {
      if (e is TelemetryEvent) got.add(e.point);
    });
    await s.start();
    final ts = DateTime.now().toUtc().toIso8601String();
    t.deliver('$base/d7/telemetry', '{oops');
    t.deliver('$base/d7/telemetry', jsonEncode({'ts': ts, 'temperature': 21.5, 'humidity': 40}));
    t.deliver('$base/d8/telemetry',
        jsonEncode({'metric': 'co2', 'value': 650, 'unit': 'ppm', 'ts': ts}));
    await Future<void>.delayed(Duration.zero);
    expect(got.map((p) => '${p.deviceId}:${p.metric}'),
        ['d7:temperature', 'd7:humidity', 'd8:co2']);
    expect(s.parseErrors, 1);
    await s.dispose();
  });

  test('retained status / LWT "offline" -> StatusEvent offline', () async {
    final t = FakeTransport();
    final s = make(t);
    final statuses = <StatusEvent>[];
    s.events.listen((e) {
      if (e is StatusEvent) statuses.add(e);
    });
    await s.start();
    t.deliver('$base/d1/status', '{"status":"offline"}', retained: true);
    t.deliver('$base/d2/status', 'online');
    await Future<void>.delayed(Duration.zero);
    expect(statuses.map((e) => '${e.deviceId}:${e.status.name}'), ['d1:offline', 'd2:online']);
    await s.dispose();
  });

  test('формат симулятора курса: {"online":true,"relay":false} и unit "C"/"lux"', () async {
    final t = FakeTransport();
    final s = make(t);
    final ev = <RealtimeEvent>[];
    s.events.listen(ev.add);
    await s.start();
    final ts = DateTime.now().toUtc().toIso8601String();
    t.deliver('$base/dev-000/status', '{"online": true, "relay": false, "ts": "$ts"}', retained: true);
    t.deliver('$base/dev-000/status', '{"online": false}');
    t.deliver('$base/dev-000/telemetry',
        '{"device_id": "dev-000", "metric": "temperature", "value": 21.55, "unit": "C", "ts": "$ts"}');
    t.deliver('$base/dev-000/telemetry',
        '{"device_id": "dev-000", "metric": "light", "value": 343.0, "unit": "lux", "ts": "$ts"}');
    t.deliver('$base/dev-000/config/reported', '{"telemetry_interval": 10}');
    await Future<void>.delayed(Duration.zero);
    final st = ev.whereType<StatusEvent>().toList();
    expect(st.map((e) => e.status), [DeviceStatus.online, DeviceStatus.offline]);
    expect(st.first.relayOn, isFalse);
    final pts = ev.whereType<TelemetryEvent>().map((e) => e.point.metric).toList();
    expect(pts, ['temperature', 'illuminance']);
    expect(s.parseErrors, 0);
    await s.dispose();
  });

  test('команда: публикация с command_id (QoS1) -> sent -> acked по ответу', () async {
    final t = FakeTransport();
    final s = make(t);
    await s.start();
    final cmd = DeviceCommand(
        commandId: 'cmd-1', deviceId: 'd5', name: 'set_power', params: {'on': true}, createdAt: DateTime.now());
    final phases = <CommandPhase>[];
    final done = s.send(cmd).listen((u) => phases.add(u.phase)).asFuture<void>();
    await Future<void>.delayed(Duration.zero);
    final (topic, payload, qos) = t.published.single;
    expect(topic, '$base/d5/commands/req');
    expect(qos, 1);
    expect(jsonDecode(payload)['command_id'], 'cmd-1');

    // чужой ответ игнорируется
    t.deliver('$base/d5/commands/res', '{"command_id":"other","status":"ok"}');
    t.deliver('$base/d5/commands/res', '{"command_id":"cmd-1","status":"ok"}');
    await done;
    expect(phases, [CommandPhase.sending, CommandPhase.sent, CommandPhase.acked]);
    expect(s.commandLatency.count, 1);
    await s.dispose();
  });

  test('нет ответа 15 с -> timeout (а не «выполнено»)', () {
    fakeAsync((async) {
      final t = FakeTransport();
      final s = make(t);
      s.start();
      async.flushMicrotasks();
      final phases = <CommandPhase>[];
      s
          .send(DeviceCommand(
              commandId: 'cmd-2', deviceId: 'd4', name: 'set_power', createdAt: DateTime.now()))
          .listen((u) => phases.add(u.phase));
      async.elapse(const Duration(seconds: 14));
      expect(phases.last, CommandPhase.sent);
      async.elapse(const Duration(seconds: 2));
      expect(phases.last, CommandPhase.timeout);
      expect(phases, isNot(contains(CommandPhase.acked)));
      // запоздавший ответ после таймаута игнорируется
      t.deliver('$base/d4/commands/res', '{"command_id":"cmd-2","status":"ok"}');
      async.flushMicrotasks();
      expect(phases.last, CommandPhase.timeout);
      s.dispose();
      async.flushMicrotasks();
    });
  });

  test('обрыв -> backoff -> реконнект; неверный пароль -> без бесконечных попыток', () {
    fakeAsync((async) {
      final t = FakeTransport();
      final s = make(t);
      final states = <ConnectionStatus>[];
      s.status.listen(states.add);
      s.start();
      async.flushMicrotasks();
      t.dropConnection();
      async.flushMicrotasks();
      expect(s.currentStatus, ConnectionStatus.backoff);
      async.elapse(const Duration(seconds: 2)); // первый backoff <= 1 с
      expect(s.currentStatus, ConnectionStatus.connected);
      expect(t.connects, 2);

      t.failWith = const MqttConnectFailure('badUsernameOrPassword', 'Неверный логин или пароль MQTT', fatal: true);
      t.dropConnection();
      async.elapse(const Duration(minutes: 5));
      expect(s.currentStatus, ConnectionStatus.disconnected);
      expect(t.connects, 3); // одна попытка, дальше не долбим брокер
      expect(s.lastError, contains('Неверный'));
      s.dispose();
      async.flushMicrotasks();
    });
  });
}
