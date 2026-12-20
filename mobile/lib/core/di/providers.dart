import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../features/auth/data/auth_remote_datasource.dart';
import '../../features/auth/data/auth_repository_impl.dart';
import '../../features/auth/data/mock_auth_repository.dart';
import '../../features/auth/data/token_store.dart';
import '../../features/auth/domain/auth_entities.dart';
import '../../features/auth/domain/auth_repository.dart';
import '../../features/auth/presentation/auth_controller.dart';
import '../../features/ble/data/ble_local_device_repository.dart';
import '../../features/ble/presentation/ble_providers.dart';
import '../../features/devices/data/datasources/device_remote_datasource.dart';
import '../../features/devices/data/datasources/mock_device_datasource.dart';
import '../../features/devices/data/datasources/mock_realtime_source.dart';
import '../../features/devices/data/datasources/mqtt_telemetry_source.dart';
import '../../features/devices/data/datasources/mqtt_transport.dart';
import '../../features/devices/data/datasources/rest_command_gateway.dart';
import '../../features/devices/data/datasources/ws_realtime_source.dart';
import '../../features/devices/data/live_device_store.dart';
import '../../features/devices/data/mappers/device_mapper.dart';
import '../../features/devices/data/repositories_impl/device_repository_impl.dart';
import '../../features/devices/data/repositories_impl/mock_device_repository.dart';
import '../../features/devices/domain/entities/entities.dart';
import '../../features/devices/domain/repositories/device_repository.dart';
import '../../features/devices/domain/repositories/realtime_source.dart';
import '../../features/devices/presentation/controllers/visibility_registry.dart';
import '../../features/sync/data/drift_device_store.dart';
import '../../features/sync/data/drift_sync_local.dart';
import '../../features/sync/data/outbox_store.dart';
import '../../features/sync/data/sync_api.dart';
import '../../features/sync/data/sync_engine.dart';
import '../config/env.dart';
import '../db/app_database.dart';
import '../metrics/latency_recorder.dart';
import '../network/auth_interceptor.dart';
import '../network/interceptors.dart';
import '../security/pins.dart';
import '../security/tls_pinning.dart';
import '../storage/app_prefs.dart';
import '../storage/cache_owner.dart';

// ------------------------------------------------------------------ prefs

final Provider<SharedPreferences> sharedPrefsProvider = Provider<SharedPreferences>(
  (_) => throw UnimplementedError('override in main()'),
);
final Provider<AppPrefs> appPrefsProvider = Provider((ref) => AppPrefs(ref.watch(sharedPrefsProvider)));

// ------------------------------------------------------------------ metrics

final Provider<LatencyRecorder> transportLatencyProvider = Provider<LatencyRecorder>((_) => LatencyRecorder());
final Provider<LatencyRecorder> e2eLatencyProvider = Provider<LatencyRecorder>((_) => LatencyRecorder());
final Provider<LatencyRecorder> commandLatencyProvider = Provider<LatencyRecorder>((_) => LatencyRecorder());

// ------------------------------------------------------------------ auth

final Provider<SecureKeyValue> secureStorageProvider = Provider<SecureKeyValue>((_) => FlutterSecureKeyValue());
final Provider<TokenStore> tokenStoreProvider = Provider((ref) => TokenStore(ref.watch(secureStorageProvider)));

// ------------------------------------------------------------------ TLS (Lab 11)

/// pin_mismatch копятся здесь и уходят на backend при первом честном соединении.
final Provider<SecurityEventQueue> securityEventsProvider = Provider((_) => SecurityEventQueue());

final Provider<PinningPolicy?> pinningProvider = Provider<PinningPolicy?>((ref) {
  if (!Env.tlsApi && Env.httpProxy.isEmpty) return null;
  final queue = ref.watch(securityEventsProvider);
  return PinningPolicy(
    pins: apiPins,
    hosts: {Uri.parse(Env.apiBaseUrl).host},
    proxy: Env.httpProxy.isEmpty ? null : Env.httpProxy,
    onMismatch: (m) {
      queue.add(m);
      debugPrint('SECURITY pin_mismatch ${m.host}: ${m.seenPin}');
    },
  );
});

/// Отдельный Dio для /auth/* — без AuthInterceptor (иначе рекурсия на refresh).
final Provider<Dio> authDioProvider = Provider<Dio>((ref) => createDio(
      baseUrl: Env.apiBaseUrl + Env.apiPrefix,
      adapter: ref.watch(pinningProvider)?.adapter(),
      interceptors: [if (kDebugMode) RedactingLogInterceptor()],
    ));

final Provider<AuthRepository> authRepositoryProvider = Provider<AuthRepository>((ref) {
  if (Env.useMock) return MockAuthRepository();
  final repo = AuthRepositoryImpl(
    remote: AuthRemoteDataSource(ref.watch(authDioProvider)),
    tokens: ref.watch(tokenStoreProvider),
  );
  ref.onDispose(repo.dispose);
  return repo;
});

/// Lab 11: что сделать перед выходом (PushService кладёт сюда отвязку токена).
final StateProvider<Future<void> Function()?> beforeSignOutProvider =
    StateProvider<Future<void> Function()?>((_) => null);

final StateNotifierProvider<AuthController, AuthState> authControllerProvider = StateNotifierProvider<AuthController, AuthState>(
  (ref) => AuthController(ref.watch(authRepositoryProvider), beforeSignOut: () {
    final push = ref.read(beforeSignOutProvider);
    return () async {
      if (push != null) await push();
      // Lab 12: кеш, очередь и курсор прежнего пользователя на телефоне не остаются
      // (его неотправленные команды не должны уйти от имени следующего)
      if (!Env.useMock) await ref.read(appDatabaseProvider).clearUserData();
      if (ref.read(authRepositoryProvider) is AuthRepositoryImpl) {
        await ref.read(appPrefsProvider).setCacheOwner(null);
      }
    };
  }, beforeSignIn: (user, {required restored}) async {
    // Final: найдено на эмуляторе — после истечения сессии demo новый пользователь видел кеш demo
    // и тянул /sync с его курсором. Владелец кеша сменился → стереть всё (кеш, очередь, курсор).
    // демо-режим и тесты с MockAuthRepository: серверного кеша нет
    if (ref.read(authRepositoryProvider) is! AuthRepositoryImpl) return;
    await ensureCacheOwner(ref.read(appPrefsProvider), user.id,
        restored: restored, clear: () => ref.read(appDatabaseProvider).clearUserData());
  }),
);

final Provider<User?> currentUserProvider = Provider<User?>((ref) {
  final s = ref.watch(authControllerProvider);
  return s is Authenticated ? s.user : null;
});

// ------------------------------------------------------------------ network

final Provider<CircuitBreaker> circuitBreakerProvider = Provider((_) => CircuitBreaker());

final Provider<Dio> apiDioProvider = Provider<Dio>((ref) {
  final dio = createDio(baseUrl: Env.apiBaseUrl + Env.apiPrefix, adapter: ref.watch(pinningProvider)?.adapter());
  final auth = ref.watch(authRepositoryProvider);
  dio.interceptors.addAll([
    if (auth is AuthRepositoryImpl)
      AuthInterceptor(
        dio: dio,
        readAccess: () => auth.accessToken,
        refreshTokens: auth.refreshTokens,
        onSessionExpired: auth.notifySessionExpired,
      ),
    CircuitBreakerInterceptor(ref.watch(circuitBreakerProvider)),
    RetryInterceptor(dio: dio),
    if (kDebugMode) RedactingLogInterceptor(),
  ]);
  return dio;
});

final Provider<DeviceRemoteDataSource> deviceRemoteProvider =
    Provider((ref) => DeviceRemoteDataSource(ref.watch(apiDioProvider)));

// ------------------------------------------------------------------ realtime

final FutureProvider<List<int>?> mqttCaProvider = FutureProvider<List<int>?>((ref) async {
  if (!Env.mqttTls) return null;
  try {
    final data = await rootBundle.load('assets/certs/ca.crt');
    return data.buffer.asUint8List();
  } catch (_) {
    return null; // будет использовано системное хранилище CA
  }
});

/// Живой источник данных; пересоздаётся при смене пользователя.
final Provider<RealtimeSource?> realtimeSourceProvider = Provider<RealtimeSource?>((ref) {
  final user = ref.watch(currentUserProvider);
  if (user == null) return null;

  // Lab 8: режим «Локально» — третий транспорт, BLE. Источник живёт в своём
  // провайдере (соединение переживает смену пользователя/вкладок).
  if (ref.watch(transportModeProvider) == TransportMode.local) {
    return ref.watch(bleTelemetrySourceProvider);
  }

  RealtimeSource? src;
  if (Env.useMock) {
    src = MockRealtimeSource();
  } else if (Env.realtime == 'mqtt') {
    final prefs = ref.watch(appPrefsProvider);
    src = MqttTelemetrySource(
      transport: MqttClientTransport(
        host: Env.mqttHost,
        port: Env.mqttTls && Env.mqttPort == 1883 ? 8883 : Env.mqttPort,
        secure: Env.mqttTls,
        caCertBytes: ref.watch(mqttCaProvider).valueOrNull,
      ),
      clientId: 'mobile-${user.id}-${prefs.installId}',
      tenant: Env.tenant,
      username: Env.mqttUser,
      password: Env.mqttPassword,
      commandLatency: ref.watch(commandLatencyProvider),
    );
  } else if (Env.realtime == 'ws') {
    final tokens = ref.watch(tokenStoreProvider);
    final remote = ref.watch(deviceRemoteProvider);
    const mapper = TelemetryMapper();
    src = WsRealtimeSource(
      uri: Uri.parse(Env.wsUrl),
      connector: (uri) => WebSocketChannelConnection.connect(uri, client: ref.read(pinningProvider)?.createClient()),
      readToken: () => tokens.accessToken,
      transportLatency: ref.watch(transportLatencyProvider),
      endToEndLatency: ref.watch(e2eLatencyProvider),
      catchUp: (id, since) async {
        final page = await remote.getTelemetry(id: id, since: since, from: since, limit: 1000);
        return page.items
            .where((d) => (d.metric ?? '').isNotEmpty)
            .map((d) => mapper.toDomain(d, deviceId: id, metric: d.metric!))
            .whereType<TelemetryPoint>()
            .toList();
      },
      poll: () => ref.read(deviceRepositoryProvider).refresh(),
    );
  }
  final created = src;
  if (created != null) {
    created.setInterest(ref.read(visibilityRegistryProvider).current);
    ref.onDispose(created.dispose);
  }
  return created;
});

final StreamProvider<ConnectionStatus> connectionStatusProvider = StreamProvider<ConnectionStatus>((ref) {
  final src = ref.watch(realtimeSourceProvider);
  if (src == null) return Stream.value(ConnectionStatus.disconnected);
  return Stream<ConnectionStatus>.multi((c) {
    c.add(src.currentStatus);
    final sub = src.status.listen(c.add, onError: c.addError);
    c.onCancel = sub.cancel;
  });
});

final Provider<VisibilityRegistry> visibilityRegistryProvider = Provider<VisibilityRegistry>((ref) {
  final reg = VisibilityRegistry((ids) => ref.read(realtimeSourceProvider)?.setInterest(ids));
  ref.onDispose(reg.dispose);
  return reg;
});

// ------------------------------------------------------------------ devices

/// Режим мока для демонстрации состояний (переключается на экране диагностики).
final StateProvider<MockFailMode> mockFailModeProvider = StateProvider<MockFailMode>((_) => MockFailMode.none);

final Provider<MockDeviceRepository> mockDeviceRepositoryProvider = Provider<MockDeviceRepository>((ref) {
  ref.watch(currentUserProvider);
  final repo = MockDeviceRepository(
    datasource: MockDeviceDatasource(() => rootBundle.loadString('assets/mock_devices.json')),
    realtime: ref.watch(realtimeSourceProvider),
    store: LiveDeviceStore(throttleEnabled: Env.throttleUi),
  );
  ref.onDispose(repo.dispose);
  return repo;
});

// ------------------------------------------------------------------ offline + sync (Lab 12)

/// Единая локальная БД (`alerts.sqlite`, схема v2): кеш, очередь, курсор, алерты.
final Provider<AppDatabase> appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase.open();
  ref.onDispose(db.close);
  return db;
});

/// UI читает устройства только отсюда (drift `watch()`); REST/WS/MQTT пишут сюда.
final Provider<DriftDeviceStore> cloudDeviceStoreProvider = Provider<DriftDeviceStore>((ref) {
  ref.watch(currentUserProvider);
  final store = DriftDeviceStore(ref.watch(appDatabaseProvider), throttleEnabled: Env.throttleUi);
  ref.onDispose(store.dispose);
  return store;
});

final Provider<OutboxStore> outboxStoreProvider =
    Provider<OutboxStore>((ref) => OutboxStore(ref.watch(appDatabaseProvider)));

final Provider<DriftSyncLocal> syncLocalProvider = Provider<DriftSyncLocal>(
    (ref) => DriftSyncLocal(ref.watch(appDatabaseProvider), ref.watch(cloudDeviceStoreProvider)));

/// Очередь + синхронизация (push → pull). Пересоздаётся при смене пользователя.
final Provider<SyncEngine> syncEngineProvider = Provider<SyncEngine>((ref) {
  ref.watch(currentUserProvider);
  final engine = SyncEngine(
    remote: SyncApi(ref.watch(apiDioProvider)),
    outbox: ref.watch(outboxStoreProvider),
    local: ref.watch(syncLocalProvider),
  );
  ref.onDispose(engine.dispose);
  return engine;
});

final Provider<DeviceRepositoryImpl> remoteDeviceRepositoryProvider = Provider<DeviceRepositoryImpl>((ref) {
  ref.watch(currentUserProvider);
  final remote = ref.watch(deviceRemoteProvider);
  final rt = ref.watch(realtimeSourceProvider);
  // Lab 12: команды идут через offline-очередь (SyncEngine → REST, backend
  // проверяет срок). Gateway остаётся запасным путём без очереди.
  final CommandGateway commands = switch (rt) {
    final CommandGateway g => g,
    _ => RestCommandGateway(remote),
  };
  final repo = DeviceRepositoryImpl(
    remote: remote,
    realtime: rt,
    commands: commands,
    store: ref.watch(cloudDeviceStoreProvider),
    sync: ref.watch(syncEngineProvider),
  );
  ref.onDispose(repo.dispose);
  return repo;
});

/// Lab 8: репозиторий режима «Локально» — только BLE, без backend.
/// Lab 12: тоже пишет в drift (scope `ble`) — последнее показание видно без связи.
final Provider<BleLocalDeviceRepository> bleLocalDeviceRepositoryProvider =
    Provider<BleLocalDeviceRepository>((ref) {
  final repo = BleLocalDeviceRepository(
    source: ref.watch(bleTelemetrySourceProvider),
    store: DriftDeviceStore(ref.watch(appDatabaseProvider), scope: 'ble', throttleEnabled: Env.throttleUi),
  );
  ref.onDispose(repo.dispose);
  return repo;
});

/// ЕДИНСТВЕННОЕ место выбора реализации. Lab 3 -> Lab 4 = смена этой строки
/// (здесь управляется флагом --dart-define=USE_MOCK), Lab 8 добавляет
/// переключатель Cloud/Local — виджеты при этом не меняются.
final Provider<DeviceRepository> deviceRepositoryProvider = Provider<DeviceRepository>((ref) {
  if (ref.watch(transportModeProvider) == TransportMode.local) {
    return ref.watch(bleLocalDeviceRepositoryProvider);
  }
  return Env.useMock
      ? ref.watch(mockDeviceRepositoryProvider)
      : ref.watch(remoteDeviceRepositoryProvider);
});
