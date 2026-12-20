@Tags(['e2e'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/security/pins.dart';
import 'package:mobile/core/security/tls_pinning.dart';

/// Lab 11, п. 14–16: атака mitmproxy на сетевой стек приложения (тот же
/// PinningPolicy, что в providers.dart). Запуск: ./run.sh mitm — поднимает
/// mitmdump и пишет его журнал в docs/lab11/mitm/. Каждый запрос помечен
/// заголовком X-Scenario: в журнале mitmdump видно, что досталось атакующему.
final env = Platform.environment;
final enabled = env['MITM_E2E'] == '1';
final proxy = env['MITM_PROXY'] ?? '127.0.0.1:8081';
final mitmCaPem = enabled ? File(env['MITM_CA']!).readAsStringSync() : '';
const http = 'http://localhost:8000/api/v1';
const https = 'https://localhost:8443/api/v1';
const creds = {'email': 'demo@miot.local', 'password': 'demo12345'};

void log(String s) {
  // ignore: avoid_print
  print(s);
}

/// Клиент, который доверяет CA атакующего: так ведёт себя приложение,
/// принимающее пользовательские CA (Android debug, «user CA» в системе).
HttpClient trustingAttacker() {
  final ctx = SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(utf8.encode(apiCaPem))
    ..setTrustedCertificatesBytes(utf8.encode(mitmCaPem));
  return HttpClient(context: ctx)..findProxy = (_) => 'PROXY $proxy';
}

Future<String> attack(String scenario, Dio d) async {
  final h = {'X-Scenario': scenario};
  try {
    final token = (await d.post<Map<String, dynamic>>('/auth/login', data: creds, options: Options(headers: h)))
        .data!['access_token'] as String;
    final auth = {...h, 'Authorization': 'Bearer $token'};
    final r = await d.get<Map<String, dynamic>>('/devices', options: Options(headers: auth));
    await d.post<dynamic>('/devices/dev-000/commands',
        data: {'type': 'relay', 'params': {'on': true}, 'client_ts': DateTime.now().toUtc().toIso8601String()},
        options: Options(headers: auth, validateStatus: (_) => true));
    final out = 'ПЕРЕХВАЧЕНО: login 200, устройств ${r.data!['total']}, команда отправлена';
    log('[$scenario] $out');
    return out;
  } on DioException catch (e) {
    final inner = e.error;
    final out = 'ОТКАЗ: ${e.type.name}${inner == null ? '' : ' — ${'$inner'.split('\n').first}'}';
    log('[$scenario] $out');
    return out;
  }
}

void main() {
  final skip = enabled ? false : 'нужен mitmdump: ./run.sh mitm';
  final mismatches = <PinMismatch>[];

  test('A. HTTP без TLS — всё видно', () async {
    final d = Dio(BaseOptions(baseUrl: http))
      ..httpClientAdapter =
          IOHttpClientAdapter(createHttpClient: () => HttpClient()..findProxy = (_) => 'PROXY $proxy');
    expect(await attack('A-http', d), startsWith('ПЕРЕХВАЧЕНО'));
  }, skip: skip);

  test('B. HTTPS без пина, CA атакующего доверен — всё видно', () async {
    final d = Dio(BaseOptions(baseUrl: https))
      ..httpClientAdapter = IOHttpClientAdapter(createHttpClient: trustingAttacker);
    expect(await attack('B-https-no-pin', d), startsWith('ПЕРЕХВАЧЕНО'));
  }, skip: skip);

  test('C. пин в validateCertificate (после запроса) — ответ отклонён, но запрос УЖЕ у атакующего',
      () async {
    final d = Dio(BaseOptions(baseUrl: https))
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: trustingAttacker,
        validateCertificate: (cert, _, _) => cert != null && apiPins.contains(spkiSha256Base64(cert.der)),
      );
    expect(await attack('C-pin-after-request', d), contains('badCertificate'));
  }, skip: skip);

  test('D. пин в рукопожатии (приложение) — ни одного байта атакующему', () async {
    final d = Dio(BaseOptions(baseUrl: https))
      ..httpClientAdapter =
          PinningPolicy(pins: apiPins, hosts: {'localhost'}, proxy: proxy, onMismatch: mismatches.add).adapter();
    expect(await attack('D-pin-in-handshake', d), contains('ОТКАЗ'));
    expect(mismatches, isNotEmpty);
    log('[D] pin_mismatch: host=${mismatches.first.host}, увиденный пин ${mismatches.first.seenPin}; '
        'ожидались ${apiPins.join(' | ')}');
  }, skip: skip);

  test('D2. WebSocket тем же клиентом — тоже отказ в рукопожатии', () async {
    final before = mismatches.length;
    final c = PinningPolicy(pins: apiPins, proxy: proxy, onMismatch: mismatches.add).createClient();
    Object? err;
    try {
      await WebSocket.connect('wss://localhost:8443/ws/telemetry', customClient: c);
    } catch (e) {
      err = e;
    }
    log('[D2 wss] ОТКАЗ: ${'$err'.split('\n').first}');
    expect(err, isNotNull);
    expect(mismatches.length, greaterThan(before));
  }, skip: skip);

  test('E. без атакующего: пин совпал, pin_mismatch доставлен на backend', () async {
    final d = Dio(BaseOptions(baseUrl: https))
      ..httpClientAdapter = PinningPolicy(pins: apiPins, hosts: {'localhost'}).adapter();
    final token = (await d.post<Map<String, dynamic>>('/auth/login', data: creds)).data!['access_token'];
    d.options.headers['Authorization'] = 'Bearer $token';
    final q = SecurityEventQueue()..pending.addAll(mismatches);
    final sent = await q.flush(d);
    log('[E] прямое HTTPS-соединение: пин совпал; отправлено событий pin_mismatch: $sent');
    expect(sent, mismatches.length);
  }, skip: skip);

  test('запасной пин: сервер на запасном ключе принимается без обновления приложения', () async {
    // сертификат на backup-ключе выпускает ./run.sh mitm (certs/api/backup.crt) и
    // поднимает его на :8444 — имитация ротации
    final port = int.tryParse(env['BACKUP_PORT'] ?? '');
    if (port == null) return markTestSkipped('BACKUP_PORT не задан');
    final d = Dio(BaseOptions(baseUrl: 'https://localhost:$port/api/v1'))
      ..httpClientAdapter = PinningPolicy(pins: apiPins).adapter();
    final r = await d.get<dynamic>('https://localhost:$port/');
    log('[ротация] сервер на запасном ключе: HTTP ${r.statusCode} — приложение работает');
    expect(r.statusCode, 200);
  }, skip: skip);

  test('пин, вычисленный из сертификата сервера, = основной пин', () async {
    final s = await SecureSocket.connect('localhost', 8443, onBadCertificate: (_) => true);
    final pin = spkiSha256Base64(s.peerCertificate!.der);
    s.destroy();
    log('пин сервера: $pin (основной в приложении: ${apiPins.first})');
    expect(pin, apiPins.first);
  }, skip: skip);
}
