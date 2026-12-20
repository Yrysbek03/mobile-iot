import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/storage/app_prefs.dart';
import 'package:mobile/core/storage/cache_owner.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Final: найдено на эмуляторе — сессия demo истекла, на том же телефоне зарегистрировался новый
/// пользователь и увидел устройства demo из локального кеша, а /sync ушёл с курсором demo.
void main() {
  late AppPrefs prefs;
  late int clears;
  Future<void> clear() async => clears++;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = AppPrefs(await SharedPreferences.getInstance());
    clears = 0;
  });

  test('вход другого пользователя без «Выйти» стирает кеш прежнего', () async {
    await prefs.setCacheOwner('demo');
    expect(await ensureCacheOwner(prefs, 'new-user', restored: false, clear: clear), isTrue);
    expect(clears, 1);
    expect(prefs.cacheOwner, 'new-user');
  });

  test('повторный вход того же пользователя кеш и очередь сохраняет (offline-first)', () async {
    await prefs.setCacheOwner('demo');
    expect(await ensureCacheOwner(prefs, 'demo', restored: false, clear: clear), isFalse);
    expect(await ensureCacheOwner(prefs, 'demo', restored: true, clear: clear), isFalse);
    expect(clears, 0);
  });

  test('владелец не записан: восстановленная сессия принимает кеш, явный вход — стирает', () async {
    expect(await ensureCacheOwner(prefs, 'demo', restored: true, clear: clear), isFalse);
    expect(prefs.cacheOwner, 'demo');
    await prefs.setCacheOwner(null);
    expect(await ensureCacheOwner(prefs, 'demo', restored: false, clear: clear), isTrue);
    expect(clears, 1);
  });
}
