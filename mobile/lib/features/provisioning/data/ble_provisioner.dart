import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import '../../ble/data/secure_envelope.dart';
import '../../ble/domain/ble_service.dart';
import '../../ble/domain/fragmenter.dart';
import '../../ble/domain/gatt_profile.dart';
import '../domain/device_qr.dart';
import '../domain/provisioning_models.dart';

class ProvisioningFailure implements Exception {
  const ProvisioningFailure(this.error, [this.detail]);
  final ProvisioningError error;
  final String? detail;
  @override
  String toString() => 'ProvisioningFailure(${error.name}${detail == null ? '' : ': $detail'})';
}

/// Сводка последней передачи (для отчёта и диагностики).
class ProvisionTrace {
  int mtu = 23;
  int frames = 0;
  int sealedBytes = 0;
  final List<String> statuses = [];
}

/// BLE-часть provisioning (шаги 5–6 лабораторной):
///   скан по service UUID provisioning → устройство с именем из QR →
///   connect → подписка на ProvStatus → Wi-Fi + pop в конверте AES-256-GCM
///   (ключ из claim_secret через HKDF) → кадры под MTU → статусы до mqtt_ok.
///
/// Пароль Wi-Fi никогда не уходит в эфир открытым текстом: ключ знают только
/// устройство (вшит секрет) и тот, кто отсканировал наклейку.
class BleProvisioner {
  BleProvisioner({
    required this.ble,
    required this.permissions,
    this.scanTimeout = const Duration(seconds: 20),
    this.connectTimeout = const Duration(seconds: 10),
    this.statusTimeout = const Duration(seconds: 60),
    int Function()? counter,
  }) : _counter = counter ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000);

  final BleService ble;
  final BlePermissions permissions;
  final Duration scanTimeout;
  final Duration connectTimeout;
  final Duration statusTimeout;

  /// Счётчик конверта: секунды эпохи монотонно растут между запусками
  /// приложения, поэтому устройство отличает повтор (replay) от новой попытки.
  final int Function() _counter;
  int _lastCounter = 0;

  /// Строго растущий счётчик: повтор с верным паролем в ту же секунду после
  /// `e:auth_failed` иначе получил бы тот же счётчик и был бы отклонён как `e:replay`.
  int _nextCounter() => _lastCounter = math.max(_lastCounter + 1, _counter());
  ProvisionTrace lastTrace = ProvisionTrace();

  Future<void> _preconditions() async {
    var p = await permissions.status();
    if (p == BlePermissionStatus.denied) p = await permissions.request();
    if (p != BlePermissionStatus.granted) {
      throw ProvisioningFailure(ProvisioningError.bleUnavailable, 'permission ${p.name}');
    }
    final a = await ble.currentAdapterState();
    if (a != BleAdapterState.on) {
      throw ProvisioningFailure(ProvisioningError.bleUnavailable, 'adapter ${a.name}');
    }
  }

  /// Найти устройство из QR среди всех, кто сейчас в режиме настройки.
  Future<BleScanResult> find(DeviceQrPayload qr) async {
    await _preconditions();
    final want = qr.bleName.toLowerCase();
    final done = Completer<BleScanResult>();
    final seen = <String>{};
    late final StreamSubscription<List<BleScanResult>> sub;
    sub = ble
        .scan(withServices: [GattUuids.provisioningService], timeout: scanTimeout)
        .listen(
          (results) {
            for (final r in results) {
              seen.add(r.name);
              if (r.name.toLowerCase() == want && !done.isCompleted) done.complete(r);
            }
          },
          onError: (Object e) {
            if (!done.isCompleted) {
              done.completeError(ProvisioningFailure(ProvisioningError.bleUnavailable, '$e'));
            }
          },
          onDone: () {
            if (!done.isCompleted) {
              done.completeError(
                ProvisioningFailure(
                  ProvisioningError.bleNotFound,
                  seen.isEmpty ? 'в эфире нет устройств в режиме настройки' : 'рядом: ${seen.join(', ')}',
                ),
              );
            }
          },
        );
    try {
      return await done.future;
    } finally {
      await sub.cancel();
      await ble.stopScan();
    }
  }

  Future<BleConnection> _connect(BleScanResult r) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await ble.connect(r.remoteId, timeout: connectTimeout);
      } on BleException catch (e) {
        // GATT 133 и обрывы на Android лечатся повтором после паузы
        if (attempt >= 3 || !e.isTransient) {
          throw ProvisioningFailure(ProvisioningError.bleLinkLost, e.toString());
        }
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
  }

  /// Полный BLE-этап. Возвращается после `mqtt_ok`: устройство в сети и
  /// отправило pop на backend. Любой иной исход — [ProvisioningFailure].
  Future<void> provision({
    required DeviceQrPayload qr,
    required WifiCredentials wifi,
    required String pop,
    required void Function(ProvisioningStep step) onStep,
    BleScanResult? found,
  }) async {
    final trace = lastTrace = ProvisionTrace();
    onStep(ProvisioningStep.searching);
    final device = found ?? await find(qr);

    onStep(ProvisioningStep.connecting);
    final conn = await _connect(device);
    StreamSubscription<List<int>>? statusSub;
    try {
      try {
        await conn.requestMtu(185); // Android; на iOS MTU согласуется сам
      } on BleException {
        // остаёмся на 23 — фрагментация справится
      }
      trace.mtu = conn.mtu;
      final services = await conn.discover();
      final chars = services[GattUuids.provisioningService];
      if (chars == null ||
          !chars.contains(GattUuids.wifiProvision) ||
          !chars.contains(GattUuids.provisioningStatus)) {
        throw const ProvisioningFailure(
          ProvisioningError.credentialsRejected,
          'нет provisioning-сервиса (устройство уже настроено?)',
        );
      }

      final result = Completer<void>();
      final statuses = await conn.subscribe(GattUuids.provisioningService, GattUuids.provisioningStatus);
      statusSub = statuses.listen((bytes) {
        final code = utf8.decode(bytes, allowMalformed: true).trim();
        trace.statuses.add(code);
        if (result.isCompleted) return;
        if (code == ProvStatusCode.connecting || code == ProvStatusCode.wifiOk) {
          onStep(ProvisioningStep.joiningWifi);
        } else if (code == ProvStatusCode.mqttOk) {
          result.complete();
        } else {
          final err = ProvStatusCode.errorOf(code);
          if (err != null) result.completeError(ProvisioningFailure(err, code));
        }
      });
      unawaited(
        conn.onLost.then((_) {
          if (!result.isCompleted) {
            result.completeError(const ProvisioningFailure(ProvisioningError.bleLinkLost, 'link lost'));
          }
        }),
      );

      onStep(ProvisioningStep.sending);
      final key = await DeviceKeys.derive(
        secret: qr.claimSecret,
        deviceId: qr.deviceId,
        info: DeviceKeys.provisioningInfo,
      );
      final sealed = await SecureEnvelope(key).seal(
        utf8.encode(jsonEncode({'ssid': wifi.ssid, 'psk': wifi.password, 'pop': pop})),
        direction: EnvelopeDirection.appToDevice,
        counter: _nextCounter(),
      );
      final frames = Fragmenter.split(sealed, mtu: conn.mtu);
      trace
        ..sealedBytes = sealed.length
        ..frames = frames.length;
      for (final f in frames) {
        // по одной записи с подтверждением: вторая до завершения первой
        // теряется стеком Android (GATT busy)
        await conn.write(GattUuids.provisioningService, GattUuids.wifiProvision, f);
      }

      await result.future.timeout(
        statusTimeout,
        onTimeout: () => throw ProvisioningFailure(
          ProvisioningError.deviceTimeout,
          'статусы: ${trace.statuses.join(' → ')}',
        ),
      );
    } on BleException catch (e) {
      throw ProvisioningFailure(
        e.code == BleErrorCode.disconnected ? ProvisioningError.bleLinkLost : ProvisioningError.unknown,
        e.toString(),
      );
    } finally {
      await statusSub?.cancel();
      await conn.disconnect();
    }
  }
}
