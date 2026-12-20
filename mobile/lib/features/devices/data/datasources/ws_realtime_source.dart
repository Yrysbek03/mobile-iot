import 'dart:io';
import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../../../core/metrics/latency_recorder.dart';
import '../../../../core/network/backoff.dart';
import '../../../../core/streams/dedupe.dart';
import '../../../../domain/telemetry/telemetry_parser.dart';
import '../../domain/entities/entities.dart';
import '../../domain/repositories/realtime_source.dart';

// ------------------------------------------------------------------ transport

abstract interface class WsConnection {
  Stream<String> get messages;
  void send(String text);
  Future<void> close([int? code]);
}

typedef WsConnector = Future<WsConnection> Function(Uri uri);

class WebSocketChannelConnection implements WsConnection {
  WebSocketChannelConnection._(this._ch);
  final WebSocketChannel _ch;

  /// [client] — HttpClient с доверием только к CA стенда (Lab 11). Хука
  /// проверки сертификата у WebSocket нет, поэтому здесь защита — доверенный
  /// корень, а SPKI-пин проверяется на REST того же хоста.
  static Future<WsConnection> connect(Uri uri, {HttpClient? client}) async {
    final ch = client == null ? WebSocketChannel.connect(uri) : IOWebSocketChannel.connect(uri, customClient: client);
    await ch.ready.timeout(const Duration(seconds: 10));
    return WebSocketChannelConnection._(ch);
  }

  @override
  Stream<String> get messages =>
      _ch.stream.map((e) => e is String ? e : utf8.decode(e as List<int>));

  @override
  void send(String text) => _ch.sink.add(text);

  @override
  Future<void> close([int? code]) async => _ch.sink.close(code);
}

/// Догрузка пропущенного: GET /telemetry?since=<lastTs>.
typedef CatchUpFetcher = Future<List<TelemetryPoint>> Function(
    String deviceId, DateTime since);

// ------------------------------------------------------------------ client

/// Realtime-клиент backend-WebSocket (Lab 7).
///
/// Автомат: disconnected -> connecting -> catchingUp -> connected
///          (ошибка) -> backoff -> connecting ...; после N неудач — polling.
/// Протокол:  -> {"op":"auth","token":...}   (токен НЕ в URL: не попадает в логи прокси)
///            -> {"op":"subscribe"|"unsubscribe","device_ids":[...]}
///            <- {"type":"telemetry", device_id, metric, value, unit, ts, server_ts}
///            <- {"type":"status", device_id, status, ts}
///            <- {"type":"ping"}  -> {"op":"pong"}
class WsRealtimeSource implements RealtimeSource {
  WsRealtimeSource({
    required this.uri,
    required this.connector,
    required this.readToken,
    this.catchUp,
    this.poll,
    Backoff? backoff,
    LatencyRecorder? transportLatency,
    LatencyRecorder? endToEndLatency,
    this.heartbeatTimeout = const Duration(seconds: 45),
    this.pollingAfterFailures = 3,
    this.pollInterval = const Duration(seconds: 30),
    this.maxSubscriptions = 50,
    this.catchUpWindow = const Duration(minutes: 30),
    DateTime Function()? clock,
    TelemetryParser? parser,
  })  : _backoff = backoff ?? Backoff(base: const Duration(seconds: 1), max: const Duration(seconds: 30)),
        transportLatency = transportLatency ?? LatencyRecorder(),
        endToEndLatency = endToEndLatency ?? LatencyRecorder(),
        _clock = clock ?? DateTime.now,
        // парсер живёт по тем же часам, что и источник: иначе тест с фиксированной
        // датой начинает падать, когда эта дата становится старше maxAge (30 дней)
        _parser = parser ?? TelemetryParser(clock: clock);

  final Uri uri;
  final WsConnector connector;
  final String? Function() readToken;
  final CatchUpFetcher? catchUp;
  final Future<void> Function()? poll;
  final Duration heartbeatTimeout;
  final int pollingAfterFailures;
  final Duration pollInterval;
  final int maxSubscriptions;
  final Duration catchUpWindow;
  final LatencyRecorder transportLatency;
  final LatencyRecorder endToEndLatency;

  final Backoff _backoff;
  final DateTime Function() _clock;
  final TelemetryParser _parser;
  final _dedup = Deduplicator<String>(capacity: 8192);

  final _events = StreamController<RealtimeEvent>.broadcast();
  final _status = StreamController<ConnectionStatus>.broadcast();
  ConnectionStatus _current = ConnectionStatus.disconnected;

  WsConnection? _conn;
  StreamSubscription<String>? _sub;
  Timer? _watchdog;
  Timer? _reconnectTimer;
  Timer? _pollTimer;
  bool _wanted = false;
  bool _buffering = false;
  int _failures = 0;
  int _generation = 0; // защищает от событий «старого» соединения
  final List<_Live> _buffer = [];
  Set<String> _interest = {};
  final Map<String, DateTime> _lastTs = {};
  String? _lastError;

  @override
  final RealtimeStats stats = RealtimeStats();

  @override
  Stream<RealtimeEvent> get events => _events.stream;
  @override
  Stream<ConnectionStatus> get status => _status.stream;
  @override
  ConnectionStatus get currentStatus => _current;
  @override
  String? get lastError => _lastError;
  Set<String> get interest => Set.unmodifiable(_interest);
  bool get isPolling => _pollTimer != null;

  void _set(ConnectionStatus s) {
    if (_current == s) return;
    _current = s;
    if (!_status.isClosed) _status.add(s);
  }

  // ---------------------------------------------------------------- lifecycle

  @override
  Future<void> start() async {
    if (_wanted) return;
    _wanted = true;
    await _connect();
  }

  @override
  Future<void> stop() async {
    _wanted = false;
    _generation++;
    _reconnectTimer?.cancel();
    _watchdog?.cancel();
    _stopPolling();
    await _closeConn();
    _buffer.clear();
    _set(ConnectionStatus.disconnected);
  }

  Future<void> _closeConn() async {
    final sub = _sub;
    final conn = _conn;
    _sub = null;
    _conn = null;
    // не await: готовый Future отмены живёт в корневой зоне и «зависает» в fake_async
    unawaited(sub?.cancel());
    await conn?.close(1000);
  }

  Future<void> _connect() async {
    if (!_wanted) return;
    final gen = ++_generation;
    _reconnectTimer?.cancel();
    if (!isPolling) _set(ConnectionStatus.connecting);
    try {
      final conn = await connector(uri);
      if (gen != _generation || !_wanted) {
        await conn.close(1000);
        return;
      }
      _conn = conn;
      _buffering = true;
      _buffer.clear();
      _sub = conn.messages.listen(
        (m) => _onRaw(m, gen),
        onError: (Object e) => _onClosed(gen, 'ошибка сокета: $e'),
        onDone: () => _onClosed(gen, 'соединение закрыто сервером'),
      );
      _resetWatchdog(gen);
      conn.send(jsonEncode({'op': 'auth', 'token': readToken()}));
      if (_interest.isNotEmpty) _sendSubscribe('subscribe', _interest);

      // catch-up: live уже буферизуется, догружаем пропущенное по REST
      _set(ConnectionStatus.catchingUp);
      await _catchUp(gen);
      if (gen != _generation) return;

      _buffering = false;
      final pending = List<_Live>.of(_buffer);
      _buffer.clear();
      for (final l in pending) {
        _emitPoint(l.point, l.serverTs); // дубли на стыке отсекает _dedup
      }
      _failures = 0;
      _backoff.reset();
      _stopPolling();
      _lastError = null;
      stats.connectedSince = _clock().toUtc();
      _set(ConnectionStatus.connected);
    } catch (e) {
      if (gen != _generation) return;
      _onClosed(gen, 'не удалось подключиться: $e');
    }
  }

  Future<void> _catchUp(int gen) async {
    final fetch = catchUp;
    if (fetch == null) return;
    final now = _clock().toUtc();
    for (final id in _interest) {
      if (gen != _generation) return;
      final last = _lastTs[id];
      if (last == null) continue; // текущее значение уже есть в REST-снимке
      final since = now.difference(last) > catchUpWindow ? now.subtract(catchUpWindow) : last;
      try {
        final points = await fetch(id, since);
        for (final p in points) {
          _emitPoint(p, null);
        }
      } catch (e) {
        _lastError = 'catch-up $id: $e';
      }
    }
  }

  void _onClosed(int gen, String reason) {
    if (gen != _generation) return;
    _watchdog?.cancel();
    unawaited(_closeConn());
    _buffering = false;
    if (!_wanted) {
      _set(ConnectionStatus.disconnected);
      return;
    }
    _lastError = reason;
    _failures++;
    stats.reconnects++;
    if (_failures >= pollingAfterFailures) _startPolling();
    final delay = _backoff.next();
    if (!isPolling) _set(ConnectionStatus.backoff);
    _generation++;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, _connect);
  }

  // ---------------------------------------------------------------- heartbeat

  /// Свой heartbeat: TCP keep-alive срабатывает через минуты/часы и не видит
  /// «полуоткрытых» соединений (NAT, смена сети). Сервер шлёт ping раз в 20 с;
  /// тишина 45 с = соединение мёртвое.
  void _resetWatchdog(int gen) {
    _watchdog?.cancel();
    _watchdog = Timer(heartbeatTimeout, () => _onClosed(gen, 'нет heartbeat ${heartbeatTimeout.inSeconds} с'));
  }

  // ---------------------------------------------------------------- polling

  void _startPolling() {
    if (_pollTimer != null || poll == null) return;
    _set(ConnectionStatus.polling);
    unawaited(_safePoll());
    _pollTimer = Timer.periodic(pollInterval, (_) => _safePoll());
  }

  Future<void> _safePoll() async {
    try {
      await poll?.call();
    } catch (_) {
      // polling — best effort
    }
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  // ---------------------------------------------------------------- subscriptions

  @override
  void setInterest(Set<String> deviceIds) {
    final next = deviceIds.take(maxSubscriptions).toSet();
    final added = next.difference(_interest);
    final removed = _interest.difference(next);
    _interest = next;
    if (_conn == null) return;
    if (removed.isNotEmpty) _sendSubscribe('unsubscribe', removed);
    if (added.isNotEmpty) _sendSubscribe('subscribe', added);
  }

  void _sendSubscribe(String op, Set<String> ids) {
    try {
      _conn?.send(jsonEncode({'op': op, 'device_ids': ids.toList()..sort()}));
    } catch (e) {
      _lastError = '$op: $e';
    }
  }

  // ---------------------------------------------------------------- incoming

  void _onRaw(String text, int gen) {
    if (gen != _generation) return;
    _resetWatchdog(gen);
    stats
      ..messagesReceived += 1
      ..bytesReceived += text.length
      ..lastMessageAt = _clock().toUtc();
    final Object? msg;
    try {
      msg = jsonDecode(text);
    } on FormatException {
      return; // битое сообщение не рвёт соединение
    }
    if (msg is! Map) return;
    switch (msg['type']) {
      case 'ping':
        _conn?.send(jsonEncode({'op': 'pong', 'ts': msg['ts']}));
      case 'telemetry':
        final r = _parser.parseObject(msg);
        if (r is! ParseOk) return;
        final serverTs = TelemetryParser.parseTimestamp(msg['server_ts']);
        if (_buffering) {
          _buffer.add(_Live(r.point, serverTs));
        } else {
          _emitPoint(r.point, serverTs);
        }
      case 'status':
        final id = msg['device_id'];
        if (id is String) {
          _events.add(StatusEvent(
            id,
            DeviceStatus.fromWire(msg['status']),
            TelemetryParser.parseTimestamp(msg['ts']) ?? _clock().toUtc(),
          ));
        }
      case 'error':
        _lastError = '${msg['code'] ?? ''} ${msg['message'] ?? ''}'.trim();
      default:
        break;
    }
  }

  void _emitPoint(TelemetryPoint p, DateTime? serverTs) {
    if (!_dedup.isNew(p.dedupeKey)) {
      stats.duplicatesDropped++;
      return;
    }
    final prev = _lastTs[p.deviceId];
    if (prev == null || p.ts.isAfter(prev)) _lastTs[p.deviceId] = p.ts;
    final now = _clock().toUtc();
    if (serverTs != null) transportLatency.add(now.difference(serverTs));
    if (serverTs != null) endToEndLatency.add(now.difference(p.ts));
    if (!_events.isClosed) _events.add(TelemetryEvent(p, serverTs: serverTs));
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _events.close();
    await _status.close();
  }
}

class _Live {
  const _Live(this.point, this.serverTs);
  final TelemetryPoint point;
  final DateTime? serverTs;
}
