// Общая обвязка integration-тестов Lab 12: стенд, вход, «кабель» сети.
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/config/env.dart';
import 'package:mobile/core/db/app_database.dart';
import 'package:mobile/core/network/interceptors.dart';
import 'package:mobile/core/security/pins.dart';
import 'package:mobile/core/security/tls_pinning.dart';
import 'package:mobile/features/auth/data/auth_remote_datasource.dart';
import 'package:mobile/features/sync/data/drift_device_store.dart';
import 'package:mobile/features/sync/data/drift_sync_local.dart';
import 'package:mobile/features/sync/data/outbox_store.dart';
import 'package:mobile/features/sync/data/sync_api.dart';
import 'package:mobile/features/sync/data/sync_engine.dart';
import 'package:mobile/features/sync/domain/outbox.dart';

/// «Кабель»: выключен — запрос падает как при отсутствии сети.
class CableAdapter implements HttpClientAdapter {
  CableAdapter(this._inner);
  final HttpClientAdapter _inner;
  bool connected = true;
  int dropped = 0;
  int requests = 0;
  int bytesIn = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? cancel) async {
    if (!connected) {
      dropped++;
      throw DioException.connectionError(requestOptions: o, reason: 'нет сети (CableAdapter)');
    }
    requests++;
    final r = await _inner.fetch(o, body, cancel);
    // считаем байты ответа (тело после TLS, без заголовков)
    return ResponseBody(
      r.stream.map((c) {
        bytesIn += c.length;
        return c;
      }),
      r.statusCode,
      headers: r.headers,
      statusMessage: r.statusMessage,
      isRedirect: r.isRedirect,
      redirects: r.redirects,
    );
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

const demoEmail = 'demo@miot.local';
const demoPassword = 'demo12345';

late Dio rest; // прямой клиент — «другой пользователь/сервер», без кабеля

Dio pinnedDio() {
  final pinning = Env.tlsApi ? PinningPolicy(pins: apiPins, hosts: {Uri.parse(Env.apiBaseUrl).host}) : null;
  return createDio(baseUrl: Env.apiBaseUrl + Env.apiPrefix, adapter: pinning?.adapter());
}

Future<String> login() async =>
    (await AuthRemoteDataSource(pinnedDio()).login(demoEmail, demoPassword)).access;

class Rig {
  Rig._(this.cable, this.db, this.store, this.engine, this.local, this.outbox);

  static Future<Rig> create(String token) async {
    final dio = pinnedDio();
    dio.options.headers['Authorization'] = 'Bearer $token';
    final cable = CableAdapter(dio.httpClientAdapter);
    dio.httpClientAdapter = cable;
    final db = AppDatabase.memory();
    final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
    final local = DriftSyncLocal(db, store);
    final outbox = OutboxStore(db);
    final engine = SyncEngine(remote: SyncApi(dio), outbox: outbox, local: local, autoSchedule: false);
    return Rig._(cable, db, store, engine, local, outbox);
  }

  final CableAdapter cable;
  final AppDatabase db;
  final DriftDeviceStore store;
  final SyncEngine engine;
  final DriftSyncLocal local;
  final OutboxStore outbox;

  /// Синхронизировать, пока запись не придёт в одно из [want] (ack идёт через pull).
  Future<OutboxEntry> syncUntil(String id, Set<OutboxStatus> want, {Duration timeout = const Duration(seconds: 25)}) async {
    final sw = Stopwatch()..start();
    while (true) {
      await engine.sync(reason: 'it', now: true);
      final e = (await outbox.byId(id))!;
      if (want.contains(e.status)) return e;
      if (sw.elapsed > timeout) fail('за $timeout запись $id не дошла до $want, сейчас ${e.status} (${e.lastError})');
      await Future<void>.delayed(const Duration(milliseconds: 700));
    }
  }

  Future<void> dispose() async {
    await engine.dispose();
    await store.dispose();
    await db.close();
  }
}

