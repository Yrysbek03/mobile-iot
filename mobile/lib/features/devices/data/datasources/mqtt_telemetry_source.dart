import 'dart:async';
import 'dart:convert';

import '../../../../core/metrics/latency_recorder.dart';
import '../../../../core/network/backoff.dart';
import '../../../../domain/telemetry/telemetry_parser.dart';
import '../../domain/entities/entities.dart';
import '../../domain/repositories/realtime_source.dart';
import 'mqtt_transport.dart';

/// MQTT-источник live-данных + канал команд (Lab 6).
///
/// Топики:
///   tenants/{t}/devices/+/telemetry      QoS 0 (поток, потеря не критична)
///   tenants/{t}/devices/+/status         QoS 1, retained + LWT устройства
///   tenants/{t}/devices/{id}/commands/req  QoS 1 (публикуем)
///   tenants/{t}/devices/+/commands/res     QoS 1 (подтверждения по command_id)
class MqttTelemetrySource implements RealtimeSource, CommandGateway {
  MqttTelemetrySource({
    required MqttTransport transport,
    required this.clientId,
    required this.tenant,
    this.username,
    this.password,
    this.keepAlive = const Duration(seconds: 60),
    this.commandTimeout = const Duration(seconds: 15),
    Backoff? backoff,
    TelemetryParser? parser,
    LatencyRecorder? commandLatency,
  })  : _t = transport,
        _backoff = backoff ?? Backoff(base: const Duration(seconds: 1), max: const Duration(seconds: 60)),
        _parser = parser ?? TelemetryParser(),
        commandLatency = commandLatency ?? LatencyRecorder() {
    _t.onDisconnected = _handleDisconnected;
  }

  /// mobile-{userId}-{installId}: УНИКАЛЕН для каждой установки, иначе
  /// два клиента с одним id бесконечно «выбивают» друг друга.
  final String clientId;
  final String tenant;
  final String? username;
  final String? password;
  final Duration keepAlive;
  final Duration commandTimeout;
  final LatencyRecorder commandLatency;

  final MqttTransport _t;
  final Backoff _backoff;
  final TelemetryParser _parser;

  final _events = StreamController<RealtimeEvent>.broadcast();
  final _status = StreamController<ConnectionStatus>.broadcast();
  final Map<String, _PendingCommand> _pending = {};
  ConnectionStatus _current = ConnectionStatus.disconnected;
  StreamSubscription<MqttIncoming>? _msgSub;
  Timer? _reconnectTimer;
  bool _wanted = false;
  bool _connecting = false;
  String? _lastError;
  int parseErrors = 0;

  @override
  final RealtimeStats stats = RealtimeStats();

  @override
  String? get lastError => _lastError;
  @override
  Stream<RealtimeEvent> get events => _events.stream;
  @override
  Stream<ConnectionStatus> get status => _status.stream;
  @override
  ConnectionStatus get currentStatus => _current;

  String get _base => 'tenants/$tenant/devices';

  void _set(ConnectionStatus s) {
    if (_current == s) return;
    _current = s;
    if (!_status.isClosed) _status.add(s);
  }

  @override
  Future<void> start() async {
    _wanted = true;
    if (_current == ConnectionStatus.connected || _connecting) return;
    await _connect();
  }

  Future<void> _connect() async {
    if (!_wanted || _connecting) return;
    _connecting = true;
    _reconnectTimer?.cancel();
    _set(ConnectionStatus.connecting);
    try {
      await _t.connect(
        clientId: clientId,
        username: username,
        password: password,
        keepAlive: keepAlive,
      );
      if (!_wanted) {
        _t.disconnect();
        _set(ConnectionStatus.disconnected);
        return;
      }
      unawaited(_msgSub?.cancel());
      _msgSub = _t.messages.listen(_onMessage);
      _t.subscribe('$_base/+/telemetry', 0);
      _t.subscribe('$_base/+/status', 1);
      _t.subscribe('$_base/+/commands/res', 1);
      _backoff.reset();
      _lastError = null;
      stats.connectedSince = DateTime.now().toUtc();
      _set(ConnectionStatus.connected);
    } on MqttConnectFailure catch (e) {
      _lastError = e.message;
      if (e.fatal) {
        _wanted = false;
        _set(ConnectionStatus.disconnected);
      } else {
        _scheduleReconnect();
      }
    } catch (e) {
      _lastError = '$e';
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  void _handleDisconnected() {
    if (!_wanted) {
      _set(ConnectionStatus.disconnected);
      return;
    }
    _lastError ??= 'Соединение с брокером потеряно';
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (!_wanted) return;
    _reconnectTimer?.cancel();
    final delay = _backoff.next();
    stats.reconnects++;
    _set(ConnectionStatus.backoff);
    _reconnectTimer = Timer(delay, _connect);
  }

  @override
  Future<void> stop() async {
    _wanted = false;
    _reconnectTimer?.cancel();
    unawaited(_msgSub?.cancel());
    _msgSub = null;
    _t.disconnect();
    _set(ConnectionStatus.disconnected);
  }

  @override
  void setInterest(Set<String> deviceIds) {
    // MQTT-подписка wildcard по tenant: брокер уже ограничивает ACL.
  }

  // ------------------------------------------------------------ incoming

  void _onMessage(MqttIncoming m) {
    // Ошибка разбора одного сообщения НЕ должна ронять подписку.
    try {
      stats
        ..messagesReceived += 1
        ..bytesReceived += m.payload.length
        ..lastMessageAt = DateTime.now().toUtc();
      final parts = m.topic.split('/');
      if (parts.length < 5 || parts[0] != 'tenants' || parts[2] != 'devices') return;
      final deviceId = parts[3];
      final kind = parts.sublist(4).join('/');
      switch (kind) {
        case 'telemetry':
          _onTelemetry(deviceId, m.payload);
        case 'status':
          _onStatus(deviceId, m.payload);
        case 'commands/res':
          _onCommandResult(m.payload);
      }
    } catch (e) {
      parseErrors++;
      _lastError = 'Ошибка разбора сообщения: $e';
    }
  }

  void _onTelemetry(String deviceId, String payload) {
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      parseErrors++;
      return;
    }
    for (final rec in expandTelemetryPayload(decoded)) {
      final r = _parser.parseObject(rec, deviceIdOverride: deviceId);
      if (r is ParseOk) {
        _events.add(TelemetryEvent(r.point));
      } else {
        parseErrors++;
      }
    }
  }

  /// Форматы status (retained / LWT):
  ///   {"online": true, "relay": false, "ts": "..."}   — симулятор шаблона курса
  ///   {"status": "offline"}  или просто  offline       — LWT / lab_device.py
  void _onStatus(String deviceId, String payload) {
    _events.add(parseStatusPayload(deviceId, payload));
  }

  void _onCommandResult(String payload) {
    final d = jsonDecode(payload);
    if (d is! Map) return;
    final id = d['command_id'];
    if (id is! String) return;
    final p = _pending.remove(id);
    if (p == null) return; // чужой или запоздавший ответ (после таймаута)
    final s = '${d['status']}'.toLowerCase();
    final ok = s == 'ok' || s == 'acked' || s == 'done' || s == 'success';
    commandLatency.add(DateTime.now().difference(p.sentAt));
    p.finish(CommandUpdate(
      commandId: id,
      phase: ok ? CommandPhase.acked : CommandPhase.failed,
      message: d['message']?.toString() ?? d['error']?.toString(),
    ));
  }

  // ------------------------------------------------------------ commands

  @override
  Stream<CommandUpdate> send(DeviceCommand c) {
    final controller = StreamController<CommandUpdate>();
    controller.add(CommandUpdate(commandId: c.commandId, phase: CommandPhase.sending));
    if (_current != ConnectionStatus.connected || !_t.isConnected) {
      controller
        ..add(CommandUpdate(
          commandId: c.commandId,
          phase: CommandPhase.failed,
          message: 'Нет соединения с брокером',
        ))
        ..close();
      return controller.stream;
    }
    final pending = _PendingCommand(controller, DateTime.now());
    _pending[c.commandId] = pending;
    try {
      _t.publish('$_base/${c.deviceId}/commands/req', jsonEncode(c.toWire()), qos: 1);
    } catch (e) {
      _pending.remove(c.commandId);
      pending.finish(CommandUpdate(
          commandId: c.commandId, phase: CommandPhase.failed, message: '$e'));
      return controller.stream;
    }
    // «sent» = ушло в брокер. Это ещё НЕ «выполнено» — ждём ack от устройства.
    controller.add(CommandUpdate(commandId: c.commandId, phase: CommandPhase.sent));
    pending.timer = Timer(commandTimeout, () {
      if (_pending.remove(c.commandId) != null) {
        pending.finish(CommandUpdate(
          commandId: c.commandId,
          phase: CommandPhase.timeout,
          message: 'Устройство не подтвердило команду за ${commandTimeout.inSeconds} с',
        ));
      }
    });
    return controller.stream;
  }

  @override
  Future<void> dispose() async {
    await stop();
    for (final p in _pending.values) {
      p.timer?.cancel();
      await p.controller.close();
    }
    _pending.clear();
    await _events.close();
    await _status.close();
  }
}

class _PendingCommand {
  _PendingCommand(this.controller, this.sentAt);
  final StreamController<CommandUpdate> controller;
  final DateTime sentAt;
  Timer? timer;

  void finish(CommandUpdate u) {
    timer?.cancel();
    if (controller.isClosed) return;
    controller
      ..add(u)
      ..close();
  }
}

StatusEvent parseStatusPayload(String deviceId, String payload) {
  Object? raw = payload.trim();
  var ts = DateTime.now().toUtc();
  bool? relay;
  try {
    final d = jsonDecode(payload);
    if (d is Map) {
      final online = d['online'];
      if (online is bool) {
        raw = online ? 'online' : 'offline';
      } else {
        raw = d['status'] ?? d['state'];
      }
      final r = d['relay'] ?? d['relay_on'] ?? d['on'];
      if (r is bool) relay = r;
      ts = TelemetryParser.parseTimestamp(d['ts']) ?? ts;
    } else if (d is String) {
      raw = d;
    } else if (d is bool) {
      raw = d ? 'online' : 'offline';
    }
  } on FormatException {
    // plain-text "online"/"offline"
  }
  return StatusEvent(deviceId, DeviceStatus.fromWire(raw), ts, relayOn: relay);
}
