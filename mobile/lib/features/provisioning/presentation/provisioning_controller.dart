import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../../ble/data/fake_ble_service.dart';
import '../../ble/data/fbp_ble_service.dart';
import '../../ble/data/gatt_bridge_ble_service.dart';
import '../../ble/data/secure_envelope.dart';
import '../../ble/domain/ble_service.dart';
import '../../ble/presentation/ble_providers.dart';
import '../data/ble_provisioner.dart';
import '../data/pending_provisioning_store.dart';
import '../data/provisioning_api.dart';
import '../domain/device_config.dart';
import '../domain/device_qr.dart';
import '../domain/provisioning_models.dart';

// ------------------------------------------------------------------ DI

/// Демо-код для USE_MOCK: «наклейка» виртуального устройства в памяти.
const mockDeviceId = '5e1f0c2a-9b7d-4c3e-8a61-0d2e4f6a8b9c';
const mockClaimSecret = 'mock-claim-secret-0001';
final mockDeviceQr = DeviceQrPayload.encode(mockDeviceId, mockClaimSecret, 'ENV-1');

/// Устройство в режиме настройки для BLE=fake.
final fakeProvisioningPeripheralProvider = Provider<FakePeripheral>((ref) {
  final qr = DeviceQrPayload.parse(mockDeviceQr).payload!;
  final p = FakePeripheral(
    remoteId: 'FA:KE:00:00:00:10',
    name: qr.bleName,
    serial: qr.deviceId,
    provisioning: true,
    wifiPassword: 'miot-lab-2g',
  );
  unawaited(
    DeviceKeys.derive(
      secret: qr.claimSecret,
      deviceId: qr.deviceId,
      info: DeviceKeys.provisioningInfo,
    ).then((k) => p.provisioningEnvelope = SecureEnvelope(k)),
  );
  return p;
});

/// BLE для provisioning. В режиме sim — отдельный порт: устройство в режиме
/// настройки (provisionable_device.py, 8767) и датчик Lab 8 (8766) живут рядом.
final provisioningBleServiceProvider = Provider<BleService>((ref) {
  switch (Env.bleMode) {
    case 'fake':
      final s = FakeBleService(peripherals: [ref.watch(fakeProvisioningPeripheralProvider)]);
      ref.onDispose(s.dispose);
      return s;
    case 'sim':
      return GattBridgeBleService(host: Env.bleSimHost, port: Env.bleProvSimPort);
    default:
      return ref.watch(bleServiceProvider) is FbpBleService ? ref.watch(bleServiceProvider) : FbpBleService();
  }
});

final bleProvisionerProvider = Provider<BleProvisioner>(
  (ref) => BleProvisioner(
    ble: ref.watch(provisioningBleServiceProvider),
    permissions: ref.watch(blePermissionsProvider),
  ),
);

final provisioningApiProvider = Provider<ProvisioningApi>(
  (ref) => Env.useMock ? MockProvisioningApi() : RestProvisioningApi(ref.watch(apiDioProvider)),
);

final pendingProvisioningStoreProvider = Provider<PendingProvisioningStore>(
  (ref) => PendingProvisioningStore(ref.watch(secureStorageProvider)),
);

/// Тайминги — отдельно, чтобы тесты не ждали 90 секунд.
class ProvisioningTimings {
  const ProvisioningTimings({
    this.claimWindow = const Duration(seconds: 90),
    this.claimRetryDelay = const Duration(seconds: 3),
  });

  /// Общий таймаут «устройство вышло в сеть и привязано».
  final Duration claimWindow;
  final Duration claimRetryDelay;
}

final provisioningTimingsProvider = Provider<ProvisioningTimings>((_) => const ProvisioningTimings());

/// Есть ли незавершённое добавление (для баннера на списке устройств).
final pendingProvisioningProvider = FutureProvider.autoDispose<PendingProvisioning?>(
  (ref) => ref.watch(pendingProvisioningStoreProvider).load(),
);

// ------------------------------------------------------------------ controller

/// Конечный автомат добавления устройства:
///
///   scan ─QR ok─► wifi ─submit─► searching ─► connecting ─► sending ─► joiningWifi
///                                                                       │ mqtt_ok
///   success ◄─ claim 201 ─ waitingOnline (ретраи device_offline, ≤ 90 с) ◄┘
///   failed  ◄─ любая ошибка; «Повторить» возвращает на шаг, где упали
///
/// Логика вне виджета: экран только рисует [ProvisioningState].
class ProvisioningController extends AutoDisposeNotifier<ProvisioningState> {
  bool _disposed = false;
  String? _pop;
  final _rnd = Random.secure();

  ProvisioningApi get _api => ref.read(provisioningApiProvider);
  BleProvisioner get _ble => ref.read(bleProvisionerProvider);
  PendingProvisioningStore get _pending => ref.read(pendingProvisioningStoreProvider);
  ProvisioningTimings get _t => ref.read(provisioningTimingsProvider);

  @override
  ProvisioningState build() {
    ref.onDispose(() => _disposed = true);
    return const ProvisioningState();
  }

  void _set(ProvisioningState s) {
    if (!_disposed) state = s;
  }

  /// Одноразовый proof-of-presence: уходит устройству по BLE, а оттуда —
  /// на backend. Кто не стоит рядом с устройством, его не знает.
  String _newPop() =>
      List.generate(16, (_) => _rnd.nextInt(256)).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Результат сканера (камера, галерея или ручной ввод). true — код принят.
  bool onQr(String raw) {
    if (state.step != ProvisioningStep.scan) return false;
    final r = DeviceQrPayload.parse(raw);
    if (!r.isOk) {
      _set(state.copyWith(qrError: () => r.error));
      return false;
    }
    _set(ProvisioningState(step: ProvisioningStep.wifi, qr: r.payload, startedAt: DateTime.now()));
    return true;
  }

  Future<void> submitWifi(WifiCredentials wifi) async {
    _set(state.copyWith(wifi: wifi));
    await _runBle();
  }

  Future<void> _runBle() async {
    final qr = state.qr!, wifi = state.wifi!;
    _pop = _newPop();
    _set(
      state.copyWith(
        step: ProvisioningStep.searching,
        error: () => null,
        errorDetail: () => null,
        failedAt: () => null,
        startedAt: () => state.startedAt ?? DateTime.now(),
      ),
    );
    try {
      await _ble.provision(
        qr: qr,
        wifi: wifi,
        pop: _pop!,
        onStep: (s) {
          if (s == ProvisioningStep.sending) {
            // до отправки: если приложение закроют, claim можно будет доделать
            unawaited(
              _pending.save(
                PendingProvisioning(
                  qr: DeviceQrPayload.encode(qr.deviceId, qr.claimSecret, qr.model),
                  pop: _pop!,
                  at: DateTime.now(),
                ),
              ),
            );
          }
          _set(state.copyWith(step: s));
        },
      );
    } on ProvisioningFailure catch (e) {
      await _pending.clear();
      _fail(e.error, e.detail, state.step);
      return;
    }
    await _claim();
  }

  Future<void> _claim() async {
    final qr = state.qr!;
    _set(state.copyWith(step: ProvisioningStep.waitingOnline, claimAttempts: 0));
    final sw = Stopwatch()..start();
    var attempts = 0;
    while (!_disposed) {
      attempts++;
      _set(state.copyWith(claimAttempts: attempts));
      try {
        final device = await _api.claim(deviceId: qr.deviceId, claimSecret: qr.claimSecret, pop: _pop!);
        await _pending.clear();
        final started = state.startedAt;
        _set(
          state.copyWith(
            step: ProvisioningStep.success,
            device: device,
            elapsed: started == null ? null : DateTime.now().difference(started),
          ),
        );
        unawaited(ref.read(deviceRepositoryProvider).refresh().catchError((_) {}));
        return;
      } on ClaimFailure catch (e) {
        if (!e.retryable) {
          if (e.error != ProvisioningError.sessionExpired) await _pending.clear();
          _fail(
            e.error,
            '${e.code}${e.status == null ? '' : ' (HTTP ${e.status})'}',
            ProvisioningStep.waitingOnline,
          );
          return;
        }
        final wait = e.retryAfter ?? _t.claimRetryDelay;
        if (sw.elapsed + wait > _t.claimWindow) {
          _fail(
            e.code == 'network' ? ProvisioningError.network : ProvisioningError.deviceTimeout,
            '$attempts попыток за ${sw.elapsed.inSeconds} с, последняя: ${e.code}',
            ProvisioningStep.waitingOnline,
          );
          return;
        }
        await Future<void>.delayed(wait);
      }
    }
  }

  void _fail(ProvisioningError error, String? detail, ProvisioningStep at) => _set(
    state.copyWith(
      step: ProvisioningStep.failed,
      error: () => error,
      errorDetail: () => detail,
      failedAt: () => at,
    ),
  );

  /// «Повторить»: упали на claim — повторяем только claim (Wi-Fi уже на
  /// устройстве), иначе весь BLE-этап с новым pop.
  Future<void> retry() async {
    if (state.qr == null) return reset();
    if (state.failedAt == ProvisioningStep.waitingOnline && _pop != null) {
      _set(state.copyWith(error: () => null, failedAt: () => null));
      return _claim();
    }
    if (state.wifi == null) return editWifi();
    return _runBle();
  }

  void editWifi() => _set(
    state.copyWith(
      step: ProvisioningStep.wifi,
      error: () => null,
      errorDetail: () => null,
      failedAt: () => null,
    ),
  );

  void reset() {
    _pop = null;
    unawaited(_pending.clear());
    _set(const ProvisioningState());
  }

  /// Продолжить после перезапуска приложения: Wi-Fi уже передан.
  Future<bool> resumePending() async {
    final p = await _pending.load();
    final qr = p == null ? null : DeviceQrPayload.parse(p.qr).payload;
    if (p == null || qr == null) return false;
    _pop = p.pop;
    _set(ProvisioningState(step: ProvisioningStep.waitingOnline, qr: qr, startedAt: p.at));
    await _claim();
    return true;
  }

  /// Экран успеха: имя и помещение. Возвращает id для перехода к устройству.
  Future<String> finish({required String name, String? room}) async {
    final d = state.device!;
    final cleanRoom = (room?.trim().isEmpty ?? true) ? null : room!.trim();
    if (name.trim() != d.name || cleanRoom != d.room) {
      await _api.patchConfig(d.id, ConfigPatch(name: name.trim(), room: cleanRoom, setRoom: true));
      unawaited(ref.read(deviceRepositoryProvider).refresh().catchError((_) {}));
    }
    return d.id;
  }
}

final provisioningControllerProvider =
    NotifierProvider.autoDispose<ProvisioningController, ProvisioningState>(ProvisioningController.new);
