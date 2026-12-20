import 'app_prefs.dart';

/// Final: локальный кеш (drift: устройства, команды, очередь, курсор sync) принадлежит одному
/// пользователю. Вызывается ДО перехода в Authenticated.
///
/// * тот же пользователь — ничего (offline-first: кеш и неотправленная очередь сохраняются);
/// * другой пользователь (прежний не нажал «Выйти», сессия истекла) — [clear] и смена владельца;
/// * владелец не записан (установка до правки): сессия восстановлена при запуске — кеш этого же
///   пользователя, принять; явный вход — неизвестно чей кеш, стереть.
///
/// Возвращает true, если кеш стёрт.
Future<bool> ensureCacheOwner(
  AppPrefs prefs,
  String userId, {
  required bool restored,
  required Future<void> Function() clear,
}) async {
  final owner = prefs.cacheOwner;
  if (owner == userId) return false;
  final wipe = owner != null || !restored;
  if (wipe) await clear();
  await prefs.setCacheOwner(userId);
  return wipe;
}
