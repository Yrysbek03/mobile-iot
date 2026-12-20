import 'dart:async';
import 'dart:math';

import '../../domain/entities/entities.dart';
import '../../domain/repositories/realtime_source.dart';

/// Имитация live-потока для режима USE_MOCK: раз в секунду шлёт
/// температуру/мощность для устройств из «интереса» (видимых на экране).
class MockRealtimeSource implements RealtimeSource {
  MockRealtimeSource({this.period = const Duration(seconds: 1), Random? random})
      : _random = random ?? Random();

  final Duration period;
  final Random _random;
  final _events = StreamController<RealtimeEvent>.broadcast();
  final _status = StreamController<ConnectionStatus>.broadcast();
  ConnectionStatus _current = ConnectionStatus.disconnected;
  /// «Живые» устройства мок-набора: только они шлют телеметрию.
  /// Устаревшие (d3, d7), офлайн (d4) и неизвестное (d8) молчат — иначе
  /// первая же точка переводила бы их в «В сети» и пропадали бы 4 статуса (Lab 1).
  static const liveIds = {'d1', 'd2', 'd5', 'd6'};
  Set<String> _interest = liveIds;
  Timer? _timer;

  @override
  final RealtimeStats stats = RealtimeStats();

  @override
  String? get lastError => null;

  @override
  Stream<RealtimeEvent> get events => _events.stream;

  @override
  Stream<ConnectionStatus> get status => _status.stream;

  @override
  ConnectionStatus get currentStatus => _current;

  void _set(ConnectionStatus s) {
    _current = s;
    if (!_status.isClosed) _status.add(s);
  }

  @override
  Future<void> start() async {
    if (_timer != null) return;
    _set(ConnectionStatus.connected);
    _timer = Timer.periodic(period, (_) => _tick());
  }

  void _tick() {
    final now = DateTime.now().toUtc();
    for (final id in _interest.intersection(liveIds)) {
      final metric = (id == 'd5' || id == 'd6') ? 'power' : 'temperature';
      final value = metric == 'power'
          ? 100 + _random.nextDouble() * 50
          : 21 + _random.nextDouble() * 2;
      stats
        ..messagesReceived += 1
        ..lastMessageAt = now;
      if (_events.isClosed) return;
      _events.add(TelemetryEvent(TelemetryPoint(
        deviceId: id,
        metric: metric,
        value: double.parse(value.toStringAsFixed(2)),
        unit: metric == 'power' ? 'W' : '°C',
        ts: now,
      )));
    }
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _set(ConnectionStatus.disconnected);
  }

  @override
  void setInterest(Set<String> deviceIds) {
    _interest = deviceIds;
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _events.close();
    await _status.close();
  }
}
