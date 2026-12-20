/// Автомат состояний BLE-подключения (Lab 8, п. 13 — тестируется отдельно).
///
/// ```text
///            start                 permissionsGranted/adapterOn
///  idle ───────────► checking ─────────────────────────────► connecting
///                      │  │                                     │ connected
///      permissionDenied│  │adapterOff                            ▼
///                      ▼  ▼                                 discovering
///            needPermission  adapterOff                         │ servicesDiscovered
///                                                               ▼
///   failed ◄── retriesExhausted ── reconnecting ◄─ linkLost ─ subscribing ─► ready
///                                      │  ▲                                    │
///                              retry   │  └────────── linkLost ────────────────┘
///                                      ▼
///                                  connecting
/// ```
/// Любое состояние по `stop` -> idle.
enum BleLinkState {
  idle,
  checking,
  needPermission,
  adapterOff,
  connecting,
  discovering,
  subscribing,
  ready,
  reconnecting,
  failed,
}

enum BleLinkEvent {
  start,
  permissionDenied,
  adapterOff,
  preconditionsOk,
  connected,
  servicesDiscovered,
  subscribed,
  linkLost,
  attemptFailed,
  retry,
  retriesExhausted,
  stop,
}

class BleLinkFsm {
  BleLinkFsm({void Function(BleLinkState from, BleLinkState to, BleLinkEvent by)? onTransition})
      : _onTransition = onTransition;

  final void Function(BleLinkState from, BleLinkState to, BleLinkEvent by)? _onTransition;
  BleLinkState _state = BleLinkState.idle;

  BleLinkState get state => _state;

  /// Таблица переходов. null — событие в этом состоянии недопустимо.
  static BleLinkState? next(BleLinkState s, BleLinkEvent e) {
    if (e == BleLinkEvent.stop) return BleLinkState.idle;
    switch (s) {
      case BleLinkState.idle:
      case BleLinkState.failed:
      case BleLinkState.needPermission:
      case BleLinkState.adapterOff:
        return e == BleLinkEvent.start ? BleLinkState.checking : null;
      case BleLinkState.checking:
        return switch (e) {
          BleLinkEvent.permissionDenied => BleLinkState.needPermission,
          BleLinkEvent.adapterOff => BleLinkState.adapterOff,
          BleLinkEvent.preconditionsOk => BleLinkState.connecting,
          _ => null,
        };
      case BleLinkState.connecting:
        return switch (e) {
          BleLinkEvent.connected => BleLinkState.discovering,
          BleLinkEvent.attemptFailed || BleLinkEvent.linkLost => BleLinkState.reconnecting,
          BleLinkEvent.adapterOff => BleLinkState.adapterOff,
          BleLinkEvent.retriesExhausted => BleLinkState.failed,
          _ => null,
        };
      case BleLinkState.discovering:
        return switch (e) {
          BleLinkEvent.servicesDiscovered => BleLinkState.subscribing,
          BleLinkEvent.attemptFailed || BleLinkEvent.linkLost => BleLinkState.reconnecting,
          BleLinkEvent.retriesExhausted => BleLinkState.failed,
          _ => null,
        };
      case BleLinkState.subscribing:
        return switch (e) {
          BleLinkEvent.subscribed => BleLinkState.ready,
          BleLinkEvent.attemptFailed || BleLinkEvent.linkLost => BleLinkState.reconnecting,
          BleLinkEvent.retriesExhausted => BleLinkState.failed,
          _ => null,
        };
      case BleLinkState.ready:
        return switch (e) {
          BleLinkEvent.linkLost => BleLinkState.reconnecting,
          BleLinkEvent.adapterOff => BleLinkState.adapterOff,
          _ => null,
        };
      case BleLinkState.reconnecting:
        return switch (e) {
          BleLinkEvent.retry => BleLinkState.connecting,
          BleLinkEvent.retriesExhausted => BleLinkState.failed,
          BleLinkEvent.adapterOff => BleLinkState.adapterOff,
          _ => null,
        };
    }
  }

  /// true — переход выполнен; false — событие проигнорировано (например,
  /// запоздавший колбэк от уже закрытого соединения).
  bool dispatch(BleLinkEvent e) {
    final to = next(_state, e);
    if (to == null) return false;
    final from = _state;
    _state = to;
    if (from != to) _onTransition?.call(from, to, e);
    return true;
  }
}
