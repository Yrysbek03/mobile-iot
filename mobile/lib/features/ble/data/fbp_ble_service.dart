import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;
import 'package:permission_handler/permission_handler.dart';

import '../domain/ble_service.dart';
import '../domain/gatt_profile.dart';

/// Реальный BLE через flutter_blue_plus (физический телефон; на стандартном
/// Android-эмуляторе Bluetooth нет — там используется [GattBridgeBleService]).
class FbpBleService implements BleService {
  @override
  Stream<BleAdapterState> get adapterState => fbp.FlutterBluePlus.adapterState.map(_mapAdapter);

  static BleAdapterState _mapAdapter(fbp.BluetoothAdapterState s) => switch (s) {
        fbp.BluetoothAdapterState.on => BleAdapterState.on,
        fbp.BluetoothAdapterState.off ||
        fbp.BluetoothAdapterState.turningOff ||
        fbp.BluetoothAdapterState.turningOn =>
          BleAdapterState.off,
        fbp.BluetoothAdapterState.unavailable => BleAdapterState.unsupported,
        _ => BleAdapterState.unknown,
      };

  @override
  Future<BleAdapterState> currentAdapterState() async {
    if (!await fbp.FlutterBluePlus.isSupported) return BleAdapterState.unsupported;
    // первое значение потока может быть unknown, пока стек инициализируется
    final s = await fbp.FlutterBluePlus.adapterState
        .where((s) => s != fbp.BluetoothAdapterState.unknown)
        .first
        .timeout(const Duration(seconds: 3), onTimeout: () => fbp.BluetoothAdapterState.unknown);
    return _mapAdapter(s);
  }

  @override
  Future<bool> requestEnable() async {
    if (!Platform.isAndroid) return false; // iOS: включить можно только вручную
    try {
      await fbp.FlutterBluePlus.turnOn();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  bool get isScanning => fbp.FlutterBluePlus.isScanningNow;

  @override
  Stream<List<BleScanResult>> scan({
    required List<String> withServices,
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (withServices.isEmpty) {
      throw ArgumentError('скан без фильтра по service UUID запрещён');
    }
    late final StreamController<List<BleScanResult>> ctrl;
    StreamSubscription<List<fbp.ScanResult>>? sub;
    StreamSubscription<bool>? scanning;

    Future<void> start() async {
      try {
        sub = fbp.FlutterBluePlus.onScanResults.listen(
          (rs) => ctrl.add([
            for (final r in rs)
              BleScanResult(
                remoteId: r.device.remoteId.str,
                name: r.advertisementData.advName.isNotEmpty
                    ? r.advertisementData.advName
                    : r.device.platformName,
                rssi: r.rssi,
                serviceUuids: [
                  for (final g in r.advertisementData.serviceUuids) GattUuids.normalize(g.str),
                ],
                connectable: r.advertisementData.connectable,
              ),
          ]),
          onError: (Object e) => ctrl.addError(_wrap(e, 'scan')),
        );
        await fbp.FlutterBluePlus.startScan(
          withServices: [for (final s in withServices) fbp.Guid(s)],
          timeout: timeout, // стек сам остановит скан: он не должен идти вечно
        );
        // поток закрываем, когда скан реально остановился (таймаут или stopScan)
        scanning = fbp.FlutterBluePlus.isScanning.where((v) => !v).listen((_) {
          if (!ctrl.isClosed) ctrl.close();
        });
      } on Object catch (e) {
        ctrl.addError(_wrap(e, 'scan'));
        await ctrl.close();
      }
    }

    ctrl = StreamController<List<BleScanResult>>(
      onListen: start,
      onCancel: () async {
        await sub?.cancel();
        await scanning?.cancel();
        await stopScan();
      },
    );
    return ctrl.stream;
  }

  @override
  Future<void> stopScan() async {
    if (fbp.FlutterBluePlus.isScanningNow) await fbp.FlutterBluePlus.stopScan();
  }

  @override
  Future<BleConnection> connect(String remoteId,
      {Duration timeout = const Duration(seconds: 10)}) async {
    final device = fbp.BluetoothDevice.fromId(remoteId);
    try {
      // mtu: null — MTU согласуем сами через requestMtu (и видим результат)
      await device.connect(license: fbp.License.nonprofit, timeout: timeout, mtu: null);
    } on Object catch (e) {
      // закрыть GATT-клиент: иначе следующий connect на Android снова даст 133
      try {
        await device.disconnect(queue: false);
      } on Object {
        // уже закрыт
      }
      throw _wrap(e, 'connect');
    }
    return _FbpConnection(device);
  }

  static BleException _wrap(Object e, String op) {
    if (e is BleException) return e;
    if (e is TimeoutException) return BleException(BleErrorCode.timeout, '$op timeout');
    if (e is fbp.FlutterBluePlusException) {
      final code = e.code;
      final text = '$op: ${e.description ?? e.function} (code=$code)';
      if (e.platform == fbp.ErrorPlatform.fbp) {
        if (code == fbp.FbpErrorCode.timeout.index) return BleException(BleErrorCode.timeout, text);
        if (code == fbp.FbpErrorCode.deviceIsDisconnected.index) {
          return BleException(BleErrorCode.disconnected, text);
        }
        if (code == fbp.FbpErrorCode.adapterIsOff.index) {
          return BleException(BleErrorCode.adapterOff, text);
        }
      }
      return BleException(
        op == 'write' ? BleErrorCode.writeFailed : BleErrorCode.connectFailed,
        text,
        platformCode: code,
      );
    }
    return BleException(BleErrorCode.connectFailed, '$op: $e');
  }
}

class _FbpConnection implements BleConnection {
  _FbpConnection(this._device) {
    _stateSub = _device.connectionState.listen((s) {
      if (s == fbp.BluetoothConnectionState.disconnected) {
        _connected = false;
        if (!_closing && !_lost.isCompleted) _lost.complete();
      }
    });
  }

  final fbp.BluetoothDevice _device;
  final Completer<void> _lost = Completer<void>();
  final Map<String, fbp.BluetoothCharacteristic> _chars = {};
  final List<StreamSubscription<Object?>> _subs = [];
  late final StreamSubscription<fbp.BluetoothConnectionState> _stateSub;
  bool _connected = true;
  bool _closing = false;

  @override
  String get remoteId => _device.remoteId.str;

  @override
  int get mtu => _device.mtuNow;

  @override
  bool get isConnected => _connected && _device.isConnected;

  @override
  Future<void> get onLost => _lost.future;

  static String _key(String s, String c) => '$s|$c';

  Future<T> _guard<T>(String op, Future<T> Function() body) async {
    try {
      return await body();
    } on Object catch (e) {
      throw FbpBleService._wrap(e, op);
    }
  }

  @override
  Future<int> requestMtu(int desired) => _guard('mtu', () async {
        // iOS согласует MTU сам; requestMtu есть только на Android
        if (!Platform.isAndroid) return _device.mtuNow;
        return _device.requestMtu(desired);
      });

  @override
  Future<Map<String, List<String>>> discover() => _guard('discover', () async {
        final out = <String, List<String>>{};
        for (final s in await _device.discoverServices()) {
          final su = GattUuids.normalize(s.uuid.str);
          out[su] = [];
          for (final c in s.characteristics) {
            final cu = GattUuids.normalize(c.uuid.str);
            out[su]!.add(cu);
            _chars[_key(su, cu)] = c;
          }
        }
        return out;
      });

  fbp.BluetoothCharacteristic _char(String service, String characteristic) {
    final c = _chars[_key(service, characteristic)];
    if (c == null) {
      throw BleException(BleErrorCode.profileMismatch, 'нет характеристики $characteristic');
    }
    return c;
  }

  @override
  Future<List<int>> read(String service, String characteristic) =>
      _guard('read', () => _char(service, characteristic).read());

  @override
  Future<void> write(
    String service,
    String characteristic,
    List<int> value, {
    bool withoutResponse = false,
  }) =>
      _guard('write',
          () => _char(service, characteristic).write(value, withoutResponse: withoutResponse));

  @override
  Future<Stream<List<int>>> subscribe(String service, String characteristic) =>
      _guard('subscribe', () async {
        final c = _char(service, characteristic);
        final ctrl = StreamController<List<int>>.broadcast();
        // слушатель ставим ДО включения notify, чтобы не потерять первое значение
        _subs.add(c.onValueReceived.listen(ctrl.add));
        await c.setNotifyValue(true);
        return ctrl.stream;
      });

  @override
  Future<int?> readRssi() async {
    try {
      return await _device.readRssi();
    } on Object {
      return null;
    }
  }

  @override
  Future<void> disconnect() async {
    _closing = true;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    try {
      await _device.disconnect();
    } on Object {
      // уже отключено
    }
    await _stateSub.cancel();
    _connected = false;
  }
}

/// Разрешения Bluetooth через permission_handler.
///  * Android 12+ (API 31+): BLUETOOTH_SCAN (neverForLocation) и BLUETOOTH_CONNECT;
///  * Android ≤ 11: ACCESS_FINE_LOCATION — потому что по рекламным пакетам
///    BLE (маячки) можно определить местоположение пользователя;
///  * iOS: NSBluetoothAlwaysUsageDescription.
class PermissionHandlerBlePermissions implements BlePermissions {
  int? _sdk;

  Future<List<Permission>> _needed() async {
    if (Platform.isAndroid) {
      _sdk ??= (await DeviceInfoPlugin().androidInfo).version.sdkInt;
      return _sdk! >= 31
          ? [Permission.bluetoothScan, Permission.bluetoothConnect]
          : [Permission.locationWhenInUse];
    }
    if (Platform.isIOS) return [Permission.bluetooth];
    return const [];
  }

  static BlePermissionStatus _worst(Iterable<PermissionStatus> all) {
    var out = BlePermissionStatus.granted;
    for (final s in all) {
      if (s.isPermanentlyDenied) return BlePermissionStatus.permanentlyDenied;
      if (s.isRestricted) {
        out = BlePermissionStatus.restricted;
      } else if (!s.isGranted && !s.isLimited && out == BlePermissionStatus.granted) {
        out = BlePermissionStatus.denied;
      }
    }
    return out;
  }

  @override
  Future<BlePermissionStatus> status() async {
    final perms = await _needed();
    return _worst([for (final p in perms) await p.status]);
  }

  @override
  Future<BlePermissionStatus> request() async {
    final perms = await _needed();
    if (perms.isEmpty) return BlePermissionStatus.granted;
    return _worst((await perms.request()).values);
  }

  @override
  Future<bool> openSettings() => openAppSettings();
}
