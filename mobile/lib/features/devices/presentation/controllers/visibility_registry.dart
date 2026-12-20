import 'dart:async';

/// Подписка по видимости (Lab 7). Карточки регистрируются при построении
/// (GridView.builder строит только видимые + небольшой запас), экран детали —
/// как «фокус»: пока он открыт, подписка ТОЛЬКО на одно устройство.
class VisibilityRegistry {
  VisibilityRegistry(this._apply, {this.debounce = const Duration(milliseconds: 300)});

  final void Function(Set<String> ids) _apply;
  final Duration debounce;
  final Map<String, int> _list = {};
  final Map<String, int> _focus = {};
  Timer? _timer;
  Set<String> _lastApplied = const {};

  Set<String> get current =>
      _focus.isNotEmpty ? _focus.keys.toSet() : _list.keys.toSet();

  void showInList(String id) => _inc(_list, id);
  void hideFromList(String id) => _dec(_list, id);
  void focus(String id) => _inc(_focus, id);
  void unfocus(String id) => _dec(_focus, id);

  void _inc(Map<String, int> m, String id) {
    m[id] = (m[id] ?? 0) + 1;
    _schedule();
  }

  void _dec(Map<String, int> m, String id) {
    final v = (m[id] ?? 0) - 1;
    if (v <= 0) {
      m.remove(id);
    } else {
      m[id] = v;
    }
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(debounce, () {
      final next = current;
      if (next.length == _lastApplied.length && next.containsAll(_lastApplied)) return;
      _lastApplied = next;
      _apply(next);
    });
  }

  void dispose() => _timer?.cancel();
}
