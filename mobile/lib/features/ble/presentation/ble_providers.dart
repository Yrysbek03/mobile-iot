import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../../../core/metrics/latency_recorder.dart';
import '../../../core/storage/app_prefs.dart';
import '../data/ble_telemetry_source.dart';
import '../data/fake_ble_service.dart';
import '../data/fbp_ble_service.dart';
import '../data/gatt_bridge_ble_service.dart';
import '../data/secure_envelope.dart';
import '../domain/ble_link_fsm.dart';
import '../domain/ble_service.dart';
import '../domain/gatt_profile.dart';

/// Источник данных приложения: облако (REST + MQTT/WS) или локально по BLE.
enum TransportMode { cloud, local }

class TransportModeController extends StateNotifier<TransportMode> {
  TransportModeController(this._prefs) : super(_prefs.transportLocal ? TransportMode.local : TransportMode.cloud);
  final AppPrefs _prefs;

  Future<void> set(TransportMode m) async {
    state = m;
    await _prefs.setTransportLocal(m == TransportMode.local);
  }
}

final transportModeProvider = StateNotifierProvider<TransportModeController, TransportMode>(
  (ref) => TransportModeController(ref.watch(appPrefsProvider)),
);

/// Виртуальная периферия для BLE=fake (мок-режим и тесты).
final fakePeripheralProvider = Provider<FakePeripheral>(
  (_) => FakePeripheral(commandKey: Env.bleDemoKeyHex.isEmpty ? null : DeviceKeys.fromHex(Env.bleDemoKeyHex)),
);

/// Транспорт BLE: `--dart-define=BLE=real|sim|fake`.
///  * real — flutter_blue_plus (физический телефон);
///  * sim  — GATT-мост к Python-симулятору (эмулятор Android);
///  * fake — периферия в памяти (по умолчанию в USE_MOCK).
final bleServiceProvider = Provider<BleService>((ref) {
  switch (Env.bleMode) {
    case 'fake':
      final s = FakeBleService(peripherals: [ref.watch(fakePeripheralProvider)]);
      ref.onDispose(s.dispose);
      return s;
    case 'sim':
      return GattBridgeBleService(host: Env.bleSimHost, port: Env.bleSimPort);
    default:
      return FbpBleService();
  }
});

final blePermissionsProvider = Provider<BlePermissions>(
  (_) => Env.bleMode == 'real' ? PermissionHandlerBlePermissions() : FakeBlePermissions(),
);

/// «Скан -> первое значение» (эксперимент 12a).
final bleFirstValueLatencyProvider = Provider<LatencyRecorder>((_) => LatencyRecorder());

/// Ключи команд по серийнику устройства: кладутся при provisioning (Lab 10).
/// Пока ключа нет, используется учебный ключ стенда.
final bleCommandKeyProvider = StateProvider<List<int>>(
  // release без BLE_KEY_HEX: пустой ключ — команды по BLE только после provisioning
  (_) => Env.bleDemoKeyHex.isEmpty ? const <int>[] : DeviceKeys.fromHex(Env.bleDemoKeyHex),
);

/// Один BLE-источник на всё время работы приложения: соединение не должно
/// рваться при переключении вкладок и пересоздании репозиториев.
final bleTelemetrySourceProvider = Provider<BleTelemetrySource>((ref) {
  final prefs = ref.watch(appPrefsProvider);
  final src = BleTelemetrySource(
    ble: ref.watch(bleServiceProvider),
    permissions: ref.watch(blePermissionsProvider),
    commandKey: ref.watch(bleCommandKeyProvider).isEmpty ? null : ref.watch(bleCommandKeyProvider),
    rememberedRemoteId: prefs.bleRemoteId,
    onRemember: prefs.setBleRemoteId,
    commandLatency: ref.watch(commandLatencyProvider),
    firstValueLatency: ref.watch(bleFirstValueLatencyProvider),
  );
  ref.onDispose(src.dispose);
  return src;
});

final bleLinkStateProvider = StreamProvider<BleLinkState>(
  (ref) => ref.watch(bleTelemetrySourceProvider).linkState,
);

final bleDeviceInfoProvider = StreamProvider<BleDeviceInfo?>(
  (ref) => ref.watch(bleTelemetrySourceProvider).deviceInfo,
);

// ---------------------------------------------------------------- scan

class BleScanState {
  const BleScanState({
    this.permission,
    this.adapter = BleAdapterState.unknown,
    this.scanning = false,
    this.results = const [],
    this.connectingTo,
    this.error,
    this.scanFinished = false,
  });

  final BlePermissionStatus? permission;
  final BleAdapterState adapter;
  final bool scanning;
  final List<BleScanResult> results;
  final String? connectingTo;
  final BleException? error;

  /// Скан завершился (по таймауту) — отличаем «ищем» от «ничего не нашли».
  final bool scanFinished;

  bool get ready => permission == BlePermissionStatus.granted && adapter == BleAdapterState.on;

  BleScanState copyWith({
    BlePermissionStatus? permission,
    BleAdapterState? adapter,
    bool? scanning,
    List<BleScanResult>? results,
    String? Function()? connectingTo,
    BleException? Function()? error,
    bool? scanFinished,
  }) =>
      BleScanState(
        permission: permission ?? this.permission,
        adapter: adapter ?? this.adapter,
        scanning: scanning ?? this.scanning,
        results: results ?? this.results,
        connectingTo: connectingTo != null ? connectingTo() : this.connectingTo,
        error: error != null ? error() : this.error,
        scanFinished: scanFinished ?? this.scanFinished,
      );
}

/// Логика экрана сканирования — вне виджета (типичная ошибка №10:
/// «BLE-логика прямо в виджете»).
class BleScanController extends AutoDisposeNotifier<BleScanState> {
  static const scanTimeout = Duration(seconds: 10);

  StreamSubscription<List<BleScanResult>>? _scanSub;
  StreamSubscription<BleAdapterState>? _adapterSub;

  BleService get _ble => ref.read(bleServiceProvider);
  BlePermissions get _perms => ref.read(blePermissionsProvider);

  @override
  BleScanState build() {
    _adapterSub = _ble.adapterState.listen((a) {
      state = state.copyWith(adapter: a);
      if (a != BleAdapterState.on) stopScan();
    });
    ref.onDispose(() {
      _adapterSub?.cancel();
      _scanSub?.cancel();
      _ble.stopScan(); // уходим с экрана — скан не должен продолжаться
    });
    Future.microtask(refreshPreconditions);
    return const BleScanState();
  }

  Future<void> refreshPreconditions() async {
    final p = await _perms.status();
    final a = await _ble.currentAdapterState();
    state = state.copyWith(permission: p, adapter: a);
  }

  /// Вернуть true, если всё готово к сканированию.
  Future<bool> ensurePermissions() async {
    var p = await _perms.status();
    if (p == BlePermissionStatus.denied) p = await _perms.request();
    final a = await _ble.currentAdapterState();
    state = state.copyWith(permission: p, adapter: a);
    return state.ready;
  }

  Future<void> openSettings() async {
    await _perms.openSettings();
  }

  Future<void> enableAdapter() async {
    await _ble.requestEnable();
    await refreshPreconditions();
  }

  Future<void> startScan({List<String>? services}) async {
    if (state.scanning) return;
    if (!await ensurePermissions()) return;
    await _scanSub?.cancel();
    state = state.copyWith(
      scanning: true,
      scanFinished: false,
      results: const [],
      error: () => null,
    );
    _scanSub = _ble
        .scan(withServices: services ?? [GattUuids.envService], timeout: scanTimeout)
        .listen(
      (r) {
        final sorted = [...r]..sort((a, b) => b.rssi.compareTo(a.rssi));
        state = state.copyWith(results: sorted);
      },
      onError: (Object e) => state = state.copyWith(
        scanning: false,
        error: () => e is BleException ? e : BleException(BleErrorCode.connectFailed, '$e'),
      ),
      onDone: () => state = state.copyWith(scanning: false, scanFinished: true),
    );
  }

  Future<void> stopScan() async {
    await _scanSub?.cancel();
    _scanSub = null;
    await _ble.stopScan();
    if (state.scanning) state = state.copyWith(scanning: false);
  }

  /// Подключение: скан останавливается, режим переключается на «Локально».
  Future<bool> connect(BleScanResult device) async {
    await stopScan();
    state = state.copyWith(connectingTo: () => device.remoteId, error: () => null);
    try {
      await ref.read(bleTelemetrySourceProvider).connectTo(device);
      await ref.read(transportModeProvider.notifier).set(TransportMode.local);
      state = state.copyWith(connectingTo: () => null);
      return true;
    } on BleException catch (e) {
      state = state.copyWith(connectingTo: () => null, error: () => e);
      await refreshPreconditions();
      return false;
    }
  }
}

final bleScanControllerProvider =
    NotifierProvider.autoDispose<BleScanController, BleScanState>(BleScanController.new);
