import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/features/auth/data/token_store.dart';
import 'package:mobile/features/ble/data/fake_ble_service.dart';
import 'package:mobile/features/ble/data/secure_envelope.dart';
import 'package:mobile/features/ble/domain/ble_service.dart';
import 'package:mobile/features/provisioning/data/ble_provisioner.dart';
import 'package:mobile/features/provisioning/data/provisioning_api.dart';
import 'package:mobile/features/provisioning/domain/device_config.dart';
import 'package:mobile/features/provisioning/domain/device_qr.dart';
import 'package:mobile/features/provisioning/domain/provisioning_models.dart';
import 'package:mobile/features/provisioning/presentation/provisioning_controller.dart';

import '../helpers.dart';

const deviceId = '5e1f0c2a-9b7d-4c3e-8a61-0d2e4f6a8b9c';
const secret = 'mock-claim-secret-0001';
final qrRaw = DeviceQrPayload.encode(deviceId, secret, 'ENV-1');
final qr = DeviceQrPayload.parse(qrRaw).payload!;
const wifi = WifiCredentials(ssid: 'MIoT-Lab', password: 'miot-lab-2g');

class MemoryKv implements SecureKeyValue {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

Future<FakePeripheral> peripheral({
  FakeWifiOutcome outcome = FakeWifiOutcome.ok,
  String? keySecret = secret,
  bool advertising = true,
}) async {
  final key = keySecret == null
      ? null
      : await DeviceKeys.derive(secret: keySecret, deviceId: deviceId, info: DeviceKeys.provisioningInfo);
  return FakePeripheral(
    remoteId: 'AA:00',
    name: qr.bleName,
    serial: deviceId,
    provisioning: true,
    provisioningKey: key,
    wifiOutcome: outcome,
    maxMtu: 23, // как у дешёвого модуля: без согласования MTU
  )..advertising = advertising;
}

BleProvisioner provisioner(FakePeripheral p, {Duration status = const Duration(seconds: 5)}) => BleProvisioner(
      ble: FakeBleService(peripherals: [p], scanLatency: const Duration(milliseconds: 50)),
      permissions: FakeBlePermissions(),
      scanTimeout: const Duration(milliseconds: 600),
      statusTimeout: status,
    );

/// API, которое отвечает по сценарию: первые [offline] вызовов — device_offline.
class ScriptedApi implements ProvisioningApi {
  ScriptedApi({this.offline = 0, this.failWith});
  int offline;
  ClaimFailure? failWith;
  final List<String> pops = [];
  int calls = 0;

  @override
  Future<ClaimedDevice> claim({
    required String deviceId,
    required String claimSecret,
    required String pop,
    String? name,
    String? room,
  }) async {
    calls++;
    pops.add(pop);
    if (failWith != null) throw failWith!;
    if (calls <= offline) throw const ClaimFailure('device_offline', status: 409);
    return ClaimedDevice(id: deviceId, name: 'Датчик климата 8B9C');
  }

  @override
  Future<DeviceConfigState> getConfig(String deviceId) => throw UnimplementedError();
  @override
  Future<DeviceConfigState> patchConfig(String deviceId, ConfigPatch patch) => throw UnimplementedError();
  @override
  Future<UnclaimResult> unclaim(String deviceId) => throw UnimplementedError();
}

void main() {
  group('BleProvisioner (fake-периферия, MTU 23)', () {
    test('успех: Wi-Fi и pop доходят зашифрованными, кадров больше одного', () async {
      final p = await peripheral();
      final prov = provisioner(p);
      final steps = <ProvisioningStep>[];
      await prov.provision(qr: qr, wifi: wifi, pop: 'ab' * 16, onStep: steps.add);
      expect(p.receivedCredentials.single, {'ssid': 'MIoT-Lab', 'psk': 'miot-lab-2g', 'pop': 'ab' * 16});
      expect(prov.lastTrace.mtu, 23);
      expect(prov.lastTrace.frames, greaterThan(3), reason: '${prov.lastTrace.sealedBytes} байт по 20');
      expect(prov.lastTrace.statuses, ['connecting', 'wifi_ok', 'mqtt_ok']);
      expect(steps, containsAllInOrder([
        ProvisioningStep.searching,
        ProvisioningStep.connecting,
        ProvisioningStep.sending,
        ProvisioningStep.joiningWifi,
      ]));
      expect(p.activeConnections, 0, reason: 'после настройки BLE отключается');
    });

    for (final (outcome, error) in [
      (FakeWifiOutcome.wrongPassword, ProvisioningError.wifiAuthFailed),
      (FakeWifiOutcome.apNotFound, ProvisioningError.wifiBandUnsupported),
      (FakeWifiOutcome.noInternet, ProvisioningError.noInternet),
    ]) {
      test('статус устройства ${outcome.name} -> ${error.name}', () async {
        final prov = provisioner(await peripheral(outcome: outcome));
        await expectLater(
          prov.provision(qr: qr, wifi: wifi, pop: 'cd' * 16, onStep: (_) {}),
          throwsA(isA<ProvisioningFailure>().having((f) => f.error, 'error', error)),
        );
      });
    }

    test('неверный пароль и повтор в ту же секунду — не e:replay (счётчик строго растёт)', () async {
      final p = await peripheral(outcome: FakeWifiOutcome.wrongPassword);
      final prov = BleProvisioner(
        ble: FakeBleService(peripherals: [p], scanLatency: const Duration(milliseconds: 50)),
        permissions: FakeBlePermissions(),
        scanTimeout: const Duration(milliseconds: 600),
        statusTimeout: const Duration(seconds: 5),
        counter: () => 1797700000, // часы не сдвинулись между попытками
      );
      await expectLater(prov.provision(qr: qr, wifi: wifi, pop: 'ef' * 16, onStep: (_) {}),
          throwsA(isA<ProvisioningFailure>().having((f) => f.error, 'error', ProvisioningError.wifiAuthFailed)));
      p.wifiOutcome = FakeWifiOutcome.ok;
      await prov.provision(qr: qr, wifi: wifi, pop: 'ef' * 16, onStep: (_) {});
      expect(prov.lastTrace.statuses.last, 'mqtt_ok');
    });

    test('устройство не найдено за время скана -> bleNotFound', () async {
      final prov = provisioner(await peripheral(advertising: false));
      await expectLater(
        prov.provision(qr: qr, wifi: wifi, pop: 'ef' * 16, onStep: (_) {}),
        throwsA(isA<ProvisioningFailure>().having((f) => f.error, 'e', ProvisioningError.bleNotFound)),
      );
    });

    test('рядом другое устройство в режиме настройки — к нему не подключаемся', () async {
      final other = FakePeripheral(remoteId: 'BB:00', name: 'MIoT-Setup-000000', provisioning: true);
      final prov = BleProvisioner(
        ble: FakeBleService(peripherals: [other], scanLatency: const Duration(milliseconds: 20)),
        permissions: FakeBlePermissions(),
        scanTimeout: const Duration(milliseconds: 300),
      );
      await expectLater(prov.find(qr),
          throwsA(isA<ProvisioningFailure>().having((f) => f.detail, 'detail', contains('MIoT-Setup-000000'))));
      expect(other.connects, 0);
    });

    test('ключ не совпал (чужой QR) -> credentialsRejected', () async {
      final prov = provisioner(await peripheral(keySecret: 'other-secret-other-secret'));
      await expectLater(
        prov.provision(qr: qr, wifi: wifi, pop: '01' * 16, onStep: (_) {}),
        throwsA(isA<ProvisioningFailure>().having((f) => f.error, 'e', ProvisioningError.credentialsRejected)),
      );
    });

    test('устройство замолчало -> таймаут, а не бесконечный спиннер', () async {
      final prov = provisioner(await peripheral(outcome: FakeWifiOutcome.silent),
          status: const Duration(milliseconds: 400));
      await expectLater(
        prov.provision(qr: qr, wifi: wifi, pop: '02' * 16, onStep: (_) {}),
        throwsA(isA<ProvisioningFailure>().having((f) => f.error, 'e', ProvisioningError.deviceTimeout)),
      );
    });

    test('нет разрешения Bluetooth -> bleUnavailable', () async {
      final prov = BleProvisioner(
        ble: FakeBleService(peripherals: [await peripheral()]),
        permissions: FakeBlePermissions(
            current: BlePermissionStatus.denied, afterRequest: BlePermissionStatus.denied),
      );
      await expectLater(prov.find(qr),
          throwsA(isA<ProvisioningFailure>().having((f) => f.error, 'e', ProvisioningError.bleUnavailable)));
    });
  });

  group('ProvisioningController', () {
    late MemoryKv kv;

    Future<ProviderContainer> container(ScriptedApi api, FakePeripheral p,
        {Duration window = const Duration(seconds: 2)}) async {
      final c = ProviderContainer(overrides: [
        bleProvisionerProvider.overrideWithValue(provisioner(p)),
        provisioningApiProvider.overrideWithValue(api),
        secureStorageProvider.overrideWithValue(kv),
        deviceRepositoryProvider.overrideWithValue(mockRepo()),
        provisioningTimingsProvider.overrideWithValue(ProvisioningTimings(
          claimWindow: window,
          claimRetryDelay: const Duration(milliseconds: 100),
        )),
      ]);
      addTearDown(c.dispose);
      c.listen(provisioningControllerProvider, (_, _) {}); // не даём autoDispose
      return c;
    }

    setUp(() => kv = MemoryKv());

    test('чужой QR оставляет на сканере с текстом ошибки', () async {
      final c = await container(ScriptedApi(), await peripheral());
      final ctl = c.read(provisioningControllerProvider.notifier);
      expect(ctl.onQr('https://shop.example/item/42'), isFalse);
      final s = c.read(provisioningControllerProvider);
      expect(s.step, ProvisioningStep.scan);
      expect(s.qrError, QrError.foreign);
    });

    test('полный цикл: claim ретраится, пока устройство не вышло в сеть', () async {
      final api = ScriptedApi(offline: 3);
      final c = await container(api, await peripheral());
      final ctl = c.read(provisioningControllerProvider.notifier);
      expect(ctl.onQr(qrRaw), isTrue);
      await ctl.submitWifi(wifi);
      final s = c.read(provisioningControllerProvider);
      expect(s.step, ProvisioningStep.success);
      expect(api.calls, 4);
      expect(api.pops.toSet(), hasLength(1), reason: 'один pop на попытку provisioning');
      expect(s.elapsed, isNotNull);
      expect(kv.data, isEmpty, reason: 'после успеха незавершённых нет');
    });

    test('устройство так и не вышло на связь -> deviceTimeout в пределах окна', () async {
      final api = ScriptedApi(offline: 1000);
      final c = await container(api, await peripheral(), window: const Duration(milliseconds: 500));
      final ctl = c.read(provisioningControllerProvider.notifier)..onQr(qrRaw);
      final sw = Stopwatch()..start();
      await ctl.submitWifi(wifi);
      final s = c.read(provisioningControllerProvider);
      expect(s.error, ProvisioningError.deviceTimeout);
      expect(s.failedAt, ProvisioningStep.waitingOnline);
      expect(sw.elapsed, lessThan(const Duration(seconds: 4)));
      expect(api.calls, inInclusiveRange(3, 7));
    });

    test('409 already_claimed -> текст с инструкцией и действия', () async {
      final c = await container(
          ScriptedApi(failWith: const ClaimFailure('already_claimed', status: 409)), await peripheral());
      final ctl = c.read(provisioningControllerProvider.notifier)..onQr(qrRaw);
      await ctl.submitWifi(wifi);
      final s = c.read(provisioningControllerProvider);
      expect(s.error, ProvisioningError.alreadyClaimed);
      expect(s.error!.message, contains('другому аккаунту'));
      expect(s.error!.actions, contains(ProvisioningAction.instructions));
    });

    test('410 claim_expired', () async {
      final c = await container(
          ScriptedApi(failWith: const ClaimFailure('claim_expired', status: 410)), await peripheral());
      final ctl = c.read(provisioningControllerProvider.notifier)..onQr(qrRaw);
      await ctl.submitWifi(wifi);
      expect(c.read(provisioningControllerProvider).error, ProvisioningError.claimExpired);
    });

    test('«Повторить» после сбоя claim не передаёт Wi-Fi заново', () async {
      final api = ScriptedApi(failWith: const ClaimFailure('network'));
      final p = await peripheral();
      final c = await container(api, p, window: const Duration(milliseconds: 300));
      final ctl = c.read(provisioningControllerProvider.notifier)..onQr(qrRaw);
      await ctl.submitWifi(wifi);
      expect(c.read(provisioningControllerProvider).error, ProvisioningError.network);
      api.failWith = null;
      await ctl.retry();
      expect(c.read(provisioningControllerProvider).step, ProvisioningStep.success);
      expect(p.receivedCredentials, hasLength(1));
      expect(api.pops.toSet(), hasLength(1));
    });

    test('неверный пароль -> «Изменить Wi-Fi» -> повтор с верным паролем', () async {
      final p = await peripheral()..wifiPassword = 'miot-lab-2g';
      final c = await container(ScriptedApi(), p);
      final ctl = c.read(provisioningControllerProvider.notifier)..onQr(qrRaw);
      await ctl.submitWifi(const WifiCredentials(ssid: 'MIoT-Lab', password: 'wrong-password'));
      var s = c.read(provisioningControllerProvider);
      expect(s.error, ProvisioningError.wifiAuthFailed);
      expect(s.error!.actions.first, ProvisioningAction.editWifi);
      ctl.editWifi();
      expect(c.read(provisioningControllerProvider).step, ProvisioningStep.wifi);
      p.provisioning = true;
      await ctl.submitWifi(wifi);
      s = c.read(provisioningControllerProvider);
      expect(s.step, ProvisioningStep.success);
    });

    test('приложение закрыли после передачи Wi-Fi -> claim доделывается при запуске', () async {
      final api = ScriptedApi(offline: 1000);
      final c1 = await container(api, await peripheral(), window: const Duration(milliseconds: 250));
      final ctl1 = c1.read(provisioningControllerProvider.notifier)..onQr(qrRaw);
      await ctl1.submitWifi(wifi);
      expect(kv.data.keys, contains('provisioning.pending'));
      c1.dispose(); // «закрыли приложение»

      api.offline = 0;
      final c2 = await container(api, await peripheral());
      expect(await c2.read(provisioningControllerProvider.notifier).resumePending(), isTrue);
      expect(c2.read(provisioningControllerProvider).step, ProvisioningStep.success);
      expect(api.pops.toSet(), hasLength(1), reason: 'тот же pop, что ушёл устройству');
      expect(kv.data, isEmpty);
    });
  });

  group('MockProvisioningApi: desired/reported', () {
    test('applying -> synced; interval ниже минимума -> rejected; offline -> queued', () async {
      final api = MockProvisioningApi(applyDelay: const Duration(milliseconds: 50));
      var s = await api.patchConfig('d1', const ConfigPatch(telemetryInterval: 5));
      expect(s.sync, ConfigSync.applying);
      expect(s.applied('telemetry_interval'), 10, reason: 'UI показывает действующее, а не введённое');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect((await api.getConfig('d1')).sync, ConfigSync.synced);

      await api.patchConfig('d1', const ConfigPatch(telemetryInterval: 1));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      s = await api.getConfig('d1');
      expect(s.sync, ConfigSync.rejected);
      expect(configRejectReason(s.reason), contains('минимум 2'));

      api.deviceOnline = false;
      s = await api.patchConfig('d1', const ConfigPatch(telemetryInterval: 30));
      expect(s.sync, ConfigSync.queued);
      expect(s.sync.label, contains('при подключении'));
    });
  });
}
