import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/core/network/api_error_mapper.dart';
import 'package:mobile/core/network/interceptors.dart';
import 'package:mobile/features/devices/data/datasources/device_remote_datasource.dart';
import 'package:mobile/features/devices/data/dto/device_dto.dart';
import 'package:mobile/features/devices/data/dto/telemetry_dto.dart';
import 'package:mobile/features/devices/data/mappers/device_mapper.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';

import '../helpers.dart';

Dio dioWith(FakeAdapter a, {List<Interceptor> Function(Dio)? interceptors}) {
  final dio = createDio(baseUrl: 'http://test/api/v1', adapter: a);
  if (interceptors != null) dio.interceptors.addAll(interceptors(dio));
  return dio;
}

Future<AppFailure> failureOf(Future<void> f) async {
  try {
    await f;
  } catch (e) {
    return const ApiErrorMapper().map(e);
  }
  fail('ожидалась ошибка');
}

void main() {
  group('ApiErrorMapper: 6 классов ошибок', () {
    Future<AppFailure> forStatus(int status, {Object? body, Map<String, String> headers = const {}}) {
      final dio = dioWith(FakeAdapter((_) async => jsonBody(status, body, headers: headers)));
      return failureOf(dio.get('/x'));
    }

    test('401 -> Unauthorized', () async {
      expect(await forStatus(401), isA<UnauthorizedFailure>());
    });

    test('403 -> Forbidden', () async {
      expect(await forStatus(403), isA<ForbiddenFailure>());
    });

    test('404 -> NotFound + request_id из заголовка', () async {
      final f = await forStatus(404, headers: {'x-request-id': 'req-42'});
      expect(f, isA<NotFoundFailure>());
      expect(f.requestId, 'req-42');
    });

    test('422 -> Validation с ошибками полей FastAPI', () async {
      final f = await forStatus(422, body: {
        'detail': [
          {'loc': ['query', 'limit'], 'msg': 'must be <= 1000', 'type': 'value_error'}
        ],
        'request_id': 'req-7',
      });
      expect(f, isA<ValidationFailure>());
      expect((f as ValidationFailure).fieldErrors['limit'], 'must be <= 1000');
      expect(f.requestId, 'req-7');
    });

    test('503 -> Server; 429 -> Server(rateLimited) + Retry-After', () async {
      expect(await forStatus(503), isA<ServerFailure>());
      final f = await forStatus(429, headers: {'retry-after': '7'}) as ServerFailure;
      expect(f.isRateLimited, isTrue);
      expect(f.retryAfter, const Duration(seconds: 7));
      expect(f.userMessage, contains('7 с'));
    });

    test('нет сети / таймаут -> Network', () async {
      final down = dioWith(FakeAdapter((o) async =>
          throw DioException(requestOptions: o, type: DioExceptionType.connectionError)));
      final slow = dioWith(FakeAdapter((o) async =>
          throw DioException(requestOptions: o, type: DioExceptionType.receiveTimeout)));
      final a = await failureOf(down.get('/x'));
      final b = await failureOf(slow.get('/x'));
      expect(a, isA<NetworkFailure>());
      expect((b as NetworkFailure).isTimeout, isTrue);
      expect(a.userMessage, isNot(contains('0'))); // не «Ошибка 0»
    });
  });

  group('DTO и маппинг', () {
    test('неизвестный status -> unknown (forward compatibility), id-число -> строка', () {
      final dto = DeviceDto.fromJson({
        'id': 17,
        'name': 'X',
        'status': 'maintenance',
        'readings': {'temperature': 21.5, 'humidity': {'value': null, 'unit': '%'}},
      });
      expect(dto.id, '17');
      expect(dto.status, DeviceStatusDto.unknown);
      final d = const DeviceMapper().toDomain(dto);
      expect(d.status, DeviceStatus.unknown);
      expect(d.readings['humidity']!.value, isNull); // будет «—»
      expect(d.readings['temperature']!.unit, '°C'); // из каталога
    });

    test('TelemetryPageDto: items + next_cursor; битые точки отбрасываются', () {
      final dto = TelemetryPageDto.fromJson({
        'items': [
          {'ts': '2026-10-01T10:00:00Z', 'value': 21},
          {'ts': 'garbage', 'value': 22},
          {'ts': '2026-10-01T10:05:00Z', 'value': null},
        ],
        'next_cursor': 'abc',
      });
      expect(dto.nextCursor, 'abc');
      final page = const TelemetryMapper().pageToDomain(dto, deviceId: 'd1', metric: 'temperature');
      expect(page.items, hasLength(1));
      expect(page.hasMore, isTrue);
    });
  });

  group('RetryInterceptor', () {
    test('GET: 503, 503, 200 -> успех за 3 вызова, задержки с jitter <= потолка', () async {
      var n = 0;
      final delays = <Duration>[];
      final a = FakeAdapter((_) async => ++n < 3 ? jsonBody(503, {}) : jsonBody(200, {'ok': true}));
      final dio = dioWith(a, interceptors: (d) => [
            RetryInterceptor(dio: d, sleep: (x) async => delays.add(x)),
          ]);
      final r = await dio.get('/x');
      expect(r.statusCode, 200);
      expect(a.calls, 3);
      expect(delays[0].inMilliseconds, lessThanOrEqualTo(400));
      expect(delays[1].inMilliseconds, lessThanOrEqualTo(800));
    });

    test('POST без Idempotency-Key НЕ ретраится', () async {
      final a = FakeAdapter((_) async => jsonBody(503, {}));
      final dio = dioWith(a, interceptors: (d) => [RetryInterceptor(dio: d, sleep: (_) async {})]);
      await failureOf(dio.post('/x', data: {}));
      expect(a.calls, 1);
    });

    test('4xx не ретраится', () async {
      final a = FakeAdapter((_) async => jsonBody(404, {}));
      final dio = dioWith(a, interceptors: (d) => [RetryInterceptor(dio: d, sleep: (_) async {})]);
      await failureOf(dio.get('/x'));
      expect(a.calls, 1);
    });

    test('fake_async: реальные таймеры backoff, 3 ретрая укладываются в окно', () {
      fakeAsync((async) {
        var n = 0;
        final a = FakeAdapter((_) async => ++n <= 3 ? jsonBody(502, {}) : jsonBody(200, {}));
        final dio = dioWith(a, interceptors: (d) => [RetryInterceptor(dio: d)]);
        int? status;
        dio.get('/x').then((r) => status = r.statusCode);
        async.flushMicrotasks();
        expect(status, isNull); // ждём таймер backoff
        async.elapse(const Duration(seconds: 10));
        expect(status, 200);
        expect(a.calls, 4);
      });
    });
  });

  group('CircuitBreaker', () {
    test('5 ошибок подряд -> open: запросы не уходят; через 30 с half-open', () async {
      var now = DateTime(2026);
      final breaker = CircuitBreaker(clock: () => now);
      final a = FakeAdapter((_) async => jsonBody(500, {}));
      final dio = dioWith(a, interceptors: (_) => [CircuitBreakerInterceptor(breaker)]);
      for (var i = 0; i < 5; i++) {
        await failureOf(dio.get('/x'));
      }
      expect(breaker.state, BreakerState.open);
      final f = await failureOf(dio.get('/x'));
      expect(a.calls, 5); // шестой запрос не дошёл до сети
      expect(f, isA<ServerFailure>());

      now = now.add(const Duration(seconds: 31));
      await failureOf(dio.get('/x'));
      expect(a.calls, 6); // пробный запрос
      expect(breaker.state, BreakerState.open); // снова ошибка -> open
    });
  });

  test('ETag: 304 -> данные из кеша, трафик экономится', () async {
    var n = 0;
    final a = FakeAdapter((o) async {
      n++;
      if (o.headers['If-None-Match'] == '"v1"') return jsonBody(304, null);
      return jsonBody(200, [
        {'id': 'd1', 'name': 'A', 'status': 'online'}
      ], headers: {'etag': '"v1"'});
    });
    final ds = DeviceRemoteDataSource(dioWith(a));
    final first = await ds.listDevices();
    final second = await ds.listDevices();
    expect(n, 2);
    expect(second, first);
    expect(ds.etagStats.notModified, 1);
    expect(ds.etagStats.bytesSavedEstimate, greaterThan(0));
  });

  test('логи не содержат Authorization и паролей', () {
    final h = RedactingLogInterceptor.redactHeaders({'Authorization': 'Bearer secret', 'Accept': 'x'});
    final b = RedactingLogInterceptor.redactBody({'email': 'a@b.c', 'password': 'p@ss', 'nested': {'refresh_token': 't'}});
    expect('$h$b', isNot(contains('secret')));
    expect('$b', isNot(contains('p@ss')));
    expect('$b', isNot(contains(': t')));
  });
}
