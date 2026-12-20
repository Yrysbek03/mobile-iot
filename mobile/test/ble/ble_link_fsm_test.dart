import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/ble/data/ble_telemetry_source.dart';
import 'package:mobile/features/ble/domain/ble_link_fsm.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';

void main() {
  BleLinkFsm run(List<BleLinkEvent> events, {List<BleLinkState>? trace}) {
    final fsm = BleLinkFsm(onTransition: (_, to, _) => trace?.add(to));
    for (final e in events) {
      fsm.dispatch(e);
    }
    return fsm;
  }

  test('счастливый путь: idle -> … -> ready', () {
    final trace = <BleLinkState>[];
    final fsm = run(const [
      BleLinkEvent.start,
      BleLinkEvent.preconditionsOk,
      BleLinkEvent.connected,
      BleLinkEvent.servicesDiscovered,
      BleLinkEvent.subscribed,
    ], trace: trace);
    expect(trace, const [
      BleLinkState.checking,
      BleLinkState.connecting,
      BleLinkState.discovering,
      BleLinkState.subscribing,
      BleLinkState.ready,
    ]);
    expect(fsm.state, BleLinkState.ready);
  });

  test('отказ в разрешении и выключенный адаптер — отдельные состояния', () {
    expect(run(const [BleLinkEvent.start, BleLinkEvent.permissionDenied]).state,
        BleLinkState.needPermission);
    expect(run(const [BleLinkEvent.start, BleLinkEvent.adapterOff]).state,
        BleLinkState.adapterOff);
    // из обоих можно начать заново
    expect(
        run(const [BleLinkEvent.start, BleLinkEvent.permissionDenied, BleLinkEvent.start]).state,
        BleLinkState.checking);
  });

  test('потеря связи в ready -> reconnecting -> retry -> connecting', () {
    final fsm = run(const [
      BleLinkEvent.start,
      BleLinkEvent.preconditionsOk,
      BleLinkEvent.connected,
      BleLinkEvent.servicesDiscovered,
      BleLinkEvent.subscribed,
      BleLinkEvent.linkLost,
    ]);
    expect(fsm.state, BleLinkState.reconnecting);
    expect(fsm.dispatch(BleLinkEvent.retry), isTrue);
    expect(fsm.state, BleLinkState.connecting);
  });

  test('неудачная попытка на любом шаге подключения -> reconnecting', () {
    for (final prefix in const [
      [BleLinkEvent.start, BleLinkEvent.preconditionsOk],
      [BleLinkEvent.start, BleLinkEvent.preconditionsOk, BleLinkEvent.connected],
      [
        BleLinkEvent.start,
        BleLinkEvent.preconditionsOk,
        BleLinkEvent.connected,
        BleLinkEvent.servicesDiscovered
      ],
    ]) {
      expect(run([...prefix, BleLinkEvent.attemptFailed]).state, BleLinkState.reconnecting);
    }
  });

  test('ретраи исчерпаны -> failed; оттуда можно стартовать снова', () {
    final fsm = run(const [
      BleLinkEvent.start,
      BleLinkEvent.preconditionsOk,
      BleLinkEvent.attemptFailed,
      BleLinkEvent.retriesExhausted,
    ]);
    expect(fsm.state, BleLinkState.failed);
    expect(fsm.dispatch(BleLinkEvent.start), isTrue);
  });

  test('недопустимые события игнорируются (запоздавшие колбэки)', () {
    final fsm = BleLinkFsm();
    expect(fsm.dispatch(BleLinkEvent.connected), isFalse);
    expect(fsm.dispatch(BleLinkEvent.subscribed), isFalse);
    expect(fsm.dispatch(BleLinkEvent.linkLost), isFalse);
    expect(fsm.state, BleLinkState.idle);
    // ready не может «подключиться ещё раз»
    final ready = run(const [
      BleLinkEvent.start,
      BleLinkEvent.preconditionsOk,
      BleLinkEvent.connected,
      BleLinkEvent.servicesDiscovered,
      BleLinkEvent.subscribed,
    ]);
    expect(ready.dispatch(BleLinkEvent.connected), isFalse);
    expect(ready.state, BleLinkState.ready);
  });

  test('stop из любого состояния возвращает в idle', () {
    for (final s in BleLinkState.values) {
      expect(BleLinkFsm.next(s, BleLinkEvent.stop), BleLinkState.idle, reason: s.name);
    }
  });

  test('состояния канала отображаются в общий ConnectionStatus (индикатор в AppBar)', () {
    expect(BleTelemetrySource.statusOf(BleLinkState.ready), ConnectionStatus.connected);
    expect(BleTelemetrySource.statusOf(BleLinkState.discovering), ConnectionStatus.connecting);
    expect(BleTelemetrySource.statusOf(BleLinkState.reconnecting), ConnectionStatus.backoff);
    expect(BleTelemetrySource.statusOf(BleLinkState.needPermission), ConnectionStatus.disconnected);
  });
}
