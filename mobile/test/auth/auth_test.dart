import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/core/network/auth_interceptor.dart';
import 'package:mobile/core/network/interceptors.dart';
import 'package:mobile/core/router/app_router.dart';
import 'package:mobile/features/auth/data/auth_remote_datasource.dart';
import 'package:mobile/features/auth/data/auth_repository_impl.dart';
import 'package:mobile/features/auth/data/token_store.dart';
import 'package:mobile/features/auth/domain/auth_entities.dart';

import '../helpers.dart';

class MemoryStorage implements SecureKeyValue {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

/// Сервер: валиден только токен "new"; refresh занимает 50 мс.
({Dio dio, AuthInterceptor auth, List<String> log}) setup({
  Future<String?> Function()? refresh,
  void Function()? onExpired,
}) {
  var access = 'old';
  final log = <String>[];
  final adapter = FakeAdapter((o) async {
    final h = '${o.headers['Authorization']}';
    log.add(h);
    return h == 'Bearer new' ? jsonBody(200, {'ok': true}) : jsonBody(401, {'detail': 'expired'});
  });
  final dio = createDio(baseUrl: 'http://test', adapter: adapter);
  late final AuthInterceptor auth;
  auth = AuthInterceptor(
    dio: dio,
    readAccess: () => access,
    refreshTokens: refresh ??
        () async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          access = 'new';
          return 'new';
        },
    onSessionExpired: onExpired ?? () {},
  );
  dio.interceptors.add(auth);
  return (dio: dio, auth: auth, log: log);
}

void main() {
  group('AuthInterceptor', () {
    test('одиночный 401 -> refresh -> повтор с новым токеном', () async {
      final s = setup();
      final r = await s.dio.get('/devices');
      expect(r.statusCode, 200);
      expect(s.auth.refreshCalls, 1);
      expect(s.log, ['Bearer old', 'Bearer new']);
    });

    test('5 параллельных 401 -> РОВНО ОДИН refresh (мьютекс), все успешны', () async {
      final s = setup();
      final results = await Future.wait(List.generate(5, (i) => s.dio.get('/devices/$i')));
      expect(results.every((r) => r.statusCode == 200), isTrue);
      expect(s.auth.refreshCalls, 1);
      expect(s.log.where((h) => h == 'Bearer new'), hasLength(5));
    });

    test('refresh не удался -> onSessionExpired, ошибка 401 наружу, без цикла', () async {
      var expired = 0;
      final s = setup(refresh: () async => null, onExpired: () => expired++);
      await expectLater(s.dio.get('/devices'), throwsA(isA<DioException>()));
      expect(expired, 1);
      expect(s.log, hasLength(1));
    });
  });

  group('TokenStore', () {
    test('access только в памяти, refresh — в secure storage; clear чистит всё', () async {
      final mem = MemoryStorage();
      final store = TokenStore(mem);
      await store.saveTokens(access: 'A1', refresh: 'R1');
      expect(store.accessToken, 'A1');
      expect(mem.data.values, ['R1']); // access на диск не попал
      expect(await TokenStore(mem).readRefresh(), 'R1'); // переживает рестарт
      await store.clear();
      expect(store.accessToken, isNull);
      expect(mem.data, isEmpty);
    });

    test('ротация: новый refresh заменяет старый', () async {
      final mem = MemoryStorage();
      final store = TokenStore(mem);
      await store.saveTokens(access: 'A1', refresh: 'R1');
      await store.saveTokens(access: 'A2', refresh: 'R2');
      expect(await store.readRefresh(), 'R2');
      expect(mem.data.values, ['R2']);
    });
  });

  test('reuse detection: сервер отверг refresh (401) -> локальная сессия очищена', () async {
    final mem = MemoryStorage()..data[TokenStore.refreshKey] = 'R-stolen';
    final authDio = createDio(
      baseUrl: 'http://test',
      adapter: FakeAdapter((o) async => jsonBody(401, {'detail': 'refresh token reuse detected'})),
    );
    final repo = AuthRepositoryImpl(remote: AuthRemoteDataSource(authDio), tokens: TokenStore(mem));
    expect(await repo.refreshTokens(), isNull);
    expect(mem.data, isEmpty);
  });

  group('Lab 12: холодный старт без сети', () {
    Dio offlineDio() => createDio(
          baseUrl: 'http://test',
          adapter: FakeAdapter((o) async => throw DioException.connectionError(
              requestOptions: o, reason: 'offline')),
        );

    test('есть refresh и профиль → вход офлайн с последним профилем (не разлогин)', () async {
      final mem = MemoryStorage()
        ..data[TokenStore.refreshKey] = 'R1'
        ..data[TokenStore.userKey] = '{"id":"u1","email":"demo@miot.local","role":"owner"}';
      final repo = AuthRepositoryImpl(remote: AuthRemoteDataSource(offlineDio()), tokens: TokenStore(mem));
      final u = await repo.restoreSession();
      expect((u?.id, u?.email, u?.role), ('u1', 'demo@miot.local', UserRole.owner));
      expect(mem.data[TokenStore.refreshKey], 'R1', reason: 'сеть — не повод стирать сессию');
    });

    test('профиля нет (первый вход) → ошибка сети наружу', () async {
      final mem = MemoryStorage()..data[TokenStore.refreshKey] = 'R1';
      final repo = AuthRepositoryImpl(remote: AuthRemoteDataSource(offlineDio()), tokens: TokenStore(mem));
      await expectLater(repo.restoreSession(), throwsA(isA<NetworkFailure>()));
    });
  });

  group('guard (authRedirect)', () {
    const user = User(id: 'u', email: 'e', role: UserRole.viewer);

    test('неавторизован -> /login с сохранением цели', () {
      expect(authRedirect(const Unauthenticated(), Uri.parse('/devices/d1')),
          '/login?from=${Uri.encodeComponent('/devices/d1')}');
      expect(authRedirect(const Unauthenticated(), Uri.parse('/login')), isNull);
    });

    test('неизвестно -> splash; авторизован на /login -> from или /devices', () {
      expect(authRedirect(const AuthUnknown(), Uri.parse('/devices')), startsWith('/splash'));
      expect(authRedirect(const Authenticated(user), Uri.parse('/login')), '/devices');
      expect(
          authRedirect(const Authenticated(user),
              Uri.parse('/login?from=${Uri.encodeComponent('/devices/d1')}')),
          '/devices/d1');
      expect(authRedirect(const Authenticated(user), Uri.parse('/devices/d1')), isNull);
    });

    test('deep link myiot://device/d1 -> /devices/d1', () {
      expect(authRedirect(const Authenticated(user), Uri.parse('myiot://device/d1')), '/devices/d1');
    });
  });
}
