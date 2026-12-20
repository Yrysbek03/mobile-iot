import 'dart:async';
import 'dart:collection';

/// Дедупликатор с ОГРАНИЧЕННЫМ окном (LRU по порядку вставки).
/// Память: O(capacity) независимо от времени работы — через 30 дней
/// в памяти по-прежнему не больше [capacity] ключей.
class Deduplicator<K> {
  Deduplicator({this.capacity = 4096}) : assert(capacity > 0);

  final int capacity;
  final LinkedHashSet<K> _seen = LinkedHashSet<K>();

  int get size => _seen.length;

  /// true — ключ новый (и запоминается), false — дубликат.
  bool isNew(K key) {
    if (_seen.contains(key)) return false;
    _seen.add(key);
    if (_seen.length > capacity) {
      _seen.remove(_seen.first);
    }
    return true;
  }

  void clear() => _seen.clear();
}

/// StreamTransformer, пропускающий только первые вхождения ключа
/// в пределах окна [window]. Состояние создаётся на каждый bind.
StreamTransformer<T, T> dedupe<T>(
  Object Function(T value) keyOf, {
  int window = 4096,
  void Function(T duplicate)? onDuplicate,
}) {
  return StreamTransformer<T, T>.fromBind((source) {
    final d = Deduplicator<Object>(capacity: window);
    return source.where((v) {
      final isNew = d.isNew(keyOf(v));
      if (!isNew) onDuplicate?.call(v);
      return isNew;
    });
  });
}
