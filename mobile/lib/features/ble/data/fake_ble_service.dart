import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../domain/ble_service.dart';
import '../domain/fragmenter.dart';
import '../domain/gatt_codec.dart';
import '../domain/gatt_profile.dart';
import 'secure_envelope.dart';

/// Как виртуальное устройство реагирует на Wi-Fi credentials (Lab 10).
enum FakeWifiOutcome { ok, wrongPassword, apNotFound, noInternet, silent }

/// Модель BLE-периферии в памяти (путь D силлабуса, п. 31.6): тот же
/// GATT-профиль, что у ESP32/`simulator/ble_peripheral.py`, с задержками,
/// notify-потоком и отказами. Проверяет архитектуру, UI и тесты, но НЕ
/// реальный радиостек — это явно указано в отчёте.
class FakePeripheral {
  FakePeripheral({
    this.remoteId = 'FA:KE:00:00:00:01',
    this.name = 'MIoT-EnvSensor',
    this.serial = 'MIOT-ENV-0001',
    this.rssi = -58,
    this.maxMtu = 247,
    this.temperature = 22.5,
    this.humidity = 41.0,
    this.battery = 87,
    this.notifyEvery = const Duration(seconds: 1),
    this.execDelay = const Duration(milliseconds: 40),
    this.connectDelay = const Duration(milliseconds: 150),
    List<int>? commandKey,
    List<int>? provisioningKey,
    this.provisioning = false,
    this.wifiOutcome = FakeWifiOutcome.ok,
    this.wifiPassword,
    Random? random,
  })  : _random = random ?? Random(7),
        commandEnvelope = SecureEnvelope(commandKey),
        provisioningEnvelope = SecureEnvelope(provisioningKey);

  final String remoteId;
  final String name;
  final String serial;
  int rssi;
  final int maxMtu;
  double temperature;
  double humidity;
  int battery;
  final Duration notifyEvery;
  final Duration execDelay;
  final Duration connectDelay;
  final Random _random;
  final SecureEnvelope commandEnvelope;
  /// Ключ provisioning выводится из claim_secret (асинхронно) — поэтому изменяемый.
  SecureEnvelope provisioningEnvelope;

  /// Устройство в режиме настройки: рекламирует provisioning-сервис.
  bool provisioning;
  FakeWifiOutcome wifiOutcome;

  /// Если задан — пароль сверяется с ним (иначе решает [wifiOutcome]).
  String? wifiPassword;

  bool advertising = true;
  bool relayOn = false;

  /// Сколько ближайших connect() завершить ошибкой и с каким кодом стека.
  int failConnects = 0;
  int failStatus = 133;

  // --- наблюдение для тестов
  final List<Map<String, Object?>> executed = [];
  final List<Map<String, Object?>> receivedCredentials = [];
  int replaysRejected = 0;
  int writes = 0;
  int cccdWrites = 0;
  int connects = 0;
  final ReplayGuard _replay = ReplayGuard();
  final ReplayGuard _provReplay = ReplayGuard();
  int _txCounter = 0;

  /// Вызывается, когда «устройство вышло в интернет» с данным pop-токеном.
  void Function(Map<String, Object?> credentials)? onOnline;

  final Set<_FakeConnection> _connections = {};

  int get activeConnections => _connections.length;

  List<String> get advertisedServices => provisioning
      ? [GattUuids.provisioningService]
      : [GattUuids.envService];

  Map<String, List<String>> get services => {
        GattUuids.envService: [GattUuids.temperature, GattUuids.humidity],
        GattUuids.batteryService: [GattUuids.batteryLevel],
        GattUuids.deviceInfoService: [
          GattUuids.manufacturerName,
          GattUuids.modelNumber,
          GattUuids.serialNumber,
          GattUuids.firmwareRevision,
        ],
        GattUuids.commandService: [GattUuids.commandRx, GattUuids.resultTx],
        if (provisioning)
          GattUuids.provisioningService: [GattUuids.wifiProvision, GattUuids.provisioningStatus],
      };

  /// Имитация выхода из зоны действия / отключения питания.
  void dropLink() {
    for (final c in _connections.toList()) {
      c._lose();
    }
  }

  void _step() {
    temperature = double.parse(
        (temperature + (_random.nextDouble() - 0.5) * 0.2).clamp(-40.0, 85.0).toStringAsFixed(2));
    humidity = double.parse(
        (humidity + (_random.nextDouble() - 0.5) * 0.6).clamp(0.0, 100.0).toStringAsFixed(2));
  }

  List<int> _read(String characteristic) {
    if (characteristic == GattUuids.temperature) return GattCodec.encodeTemperature(temperature);
    if (characteristic == GattUuids.humidity) return GattCodec.encodeHumidity(humidity);
    if (characteristic == GattUuids.batteryLevel) return GattCodec.encodeBatteryLevel(battery);
    if (characteristic == GattUuids.manufacturerName) return utf8.encode('MIoT Lab');
    if (characteristic == GattUuids.modelNumber) return utf8.encode('ENV-1');
    if (characteristic == GattUuids.serialNumber) return utf8.encode(serial);
    if (characteristic == GattUuids.firmwareRevision) return utf8.encode('1.4.2-fake');
    throw BleException(BleErrorCode.profileMismatch, 'нет характеристики $characteristic');
  }

  Future<Map<String, Object?>> _execute(List<int> message) async {
    final OpenedEnvelope opened;
    try {
      opened = await commandEnvelope.open(
        message,
        direction: EnvelopeDirection.appToDevice,
        requireEncrypted: commandEnvelope.hasKey,
      );
    } on EnvelopeException catch (e) {
      return {
        'id': '',
        'ok': false,
        'err': e.message.contains('шифрование') ? 'encryption_required' : 'bad_auth',
      };
    }
    final cmd = Map<String, Object?>.from(jsonDecode(utf8.decode(opened.payload)) as Map);
    final id = '${cmd['id']}';
    if (opened.encrypted && !_replay.accept(opened.counter!)) {
      replaysRejected++;
      return {'id': id, 'ok': false, 'err': 'replay'};
    }
    await Future<void>.delayed(execDelay);
    if (cmd['name'] == 'relay' && cmd['on'] is bool) {
      relayOn = cmd['on']! as bool;
      executed.add(cmd);
      return {'id': id, 'ok': true, 'on': relayOn};
    }
    return {'id': id, 'ok': false, 'err': 'unknown_command'};
  }
}

class FakeBlePermissions implements BlePermissions {
  FakeBlePermissions({
    this.current = BlePermissionStatus.granted,
    this.afterRequest,
  });

  BlePermissionStatus current;

  /// Что вернёт системный диалог; null — оставить как есть.
  BlePermissionStatus? afterRequest;
  int requests = 0;
  int settingsOpened = 0;

  @override
  Future<BlePermissionStatus> status() async => current;

  @override
  Future<BlePermissionStatus> request() async {
    requests++;
    // permanentlyDenied: система диалог не показывает вовсе
    if (current == BlePermissionStatus.permanentlyDenied) return current;
    return current = afterRequest ?? current;
  }

  @override
  Future<bool> openSettings() async {
    settingsOpened++;
    return true;
  }
}

class FakeBleService implements BleService {
  FakeBleService({
    List<FakePeripheral>? peripherals,
    BleAdapterState adapter = BleAdapterState.on,
    this.scanLatency = const Duration(milliseconds: 400),
  })  : peripherals = peripherals ?? [FakePeripheral()],
        _adapter = adapter;

  final List<FakePeripheral> peripherals;
  final Duration scanLatency;
  final _adapterCtrl = StreamController<BleAdapterState>.broadcast();
  BleAdapterState _adapter;
  StreamController<List<BleScanResult>>? _scan;
  Timer? _scanTimer;
  Timer? _scanStop;

  /// Сколько раз скан был запущен/остановлен (тест «скан останавливается»).
  int scansStarted = 0;
  int scansStopped = 0;
  List<String> lastScanFilter = const [];

  void setAdapter(BleAdapterState s) {
    _adapter = s;
    _adapterCtrl.add(s);
    if (s != BleAdapterState.on) {
      for (final p in peripherals) {
        p.dropLink();
      }
    }
  }

  @override
  Stream<BleAdapterState> get adapterState => _adapterCtrl.stream;

  @override
  Future<BleAdapterState> currentAdapterState() async => _adapter;

  @override
  Future<bool> requestEnable() async {
    setAdapter(BleAdapterState.on);
    return true;
  }

  @override
  bool get isScanning => _scan != null;

  @override
  Stream<List<BleScanResult>> scan({
    required List<String> withServices,
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (withServices.isEmpty) {
      throw ArgumentError('скан без фильтра по service UUID запрещён');
    }
    if (_adapter != BleAdapterState.on) {
      return Stream.error(const BleException(BleErrorCode.adapterOff, 'adapter off'));
    }
    unawaited(stopScan());
    final filter = withServices.map(GattUuids.normalize).toSet();
    lastScanFilter = filter.toList();
    scansStarted++;
    final ctrl = StreamController<List<BleScanResult>>();
    _scan = ctrl;
    void emit() {
      if (ctrl.isClosed) return;
      ctrl.add([
        for (final p in peripherals)
          if (p.advertising && p.advertisedServices.any(filter.contains))
            BleScanResult(
              remoteId: p.remoteId,
              name: p.name,
              rssi: p.rssi,
              serviceUuids: p.advertisedServices,
            ),
      ]);
    }

    _scanTimer = Timer(scanLatency, () {
      emit();
      _scanTimer = Timer.periodic(const Duration(seconds: 1), (_) => emit());
    });
    _scanStop = Timer(timeout, stopScan);
    ctrl.onCancel = stopScan;
    return ctrl.stream;
  }

  @override
  Future<void> stopScan() async {
    final ctrl = _scan;
    if (ctrl == null) return;
    _scan = null;
    scansStopped++;
    _scanTimer?.cancel();
    _scanStop?.cancel();
    if (!ctrl.isClosed) unawaited(ctrl.close());
  }

  @override
  Future<BleConnection> connect(String remoteId,
      {Duration timeout = const Duration(seconds: 10)}) async {
    if (_adapter != BleAdapterState.on) {
      throw const BleException(BleErrorCode.adapterOff, 'adapter off');
    }
    final p = peripherals.where((p) => p.remoteId == remoteId).firstOrNull;
    if (p == null || !p.advertising) {
      await Future<void>.delayed(timeout);
      throw BleException(BleErrorCode.timeout, 'устройство $remoteId не отвечает');
    }
    await Future<void>.delayed(p.connectDelay);
    if (p.failConnects > 0) {
      p.failConnects--;
      throw BleException(BleErrorCode.connectFailed, 'GATT error ${p.failStatus}',
          platformCode: p.failStatus);
    }
    p.connects++;
    return _FakeConnection(p);
  }

  Future<void> dispose() async {
    await stopScan();
    await _adapterCtrl.close();
  }
}

class _FakeConnection implements BleConnection {
  _FakeConnection(this._p) {
    _p._connections.add(this);
  }

  final FakePeripheral _p;
  final Map<String, StreamController<List<int>>> _notify = {};
  final Completer<void> _lost = Completer<void>();
  final Reassembler _cmdIn = Reassembler();
  final Reassembler _provIn = Reassembler();
  Timer? _ticker;
  bool _open = true;
  bool _busy = false;
  int _mtu = 23;

  @override
  String get remoteId => _p.remoteId;

  @override
  int get mtu => _mtu;

  @override
  bool get isConnected => _open;

  @override
  Future<void> get onLost => _lost.future;

  void _check() {
    if (!_open) throw const BleException(BleErrorCode.disconnected, 'not connected');
  }

  void _lose() {
    if (!_open) return;
    _teardown();
    if (!_lost.isCompleted) _lost.complete();
  }

  void _teardown() {
    _open = false;
    _ticker?.cancel();
    _p._connections.remove(this);
    for (final c in _notify.values) {
      unawaited(c.close());
    }
    _notify.clear();
  }

  @override
  Future<int> requestMtu(int desired) async {
    _check();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return _mtu = min(desired, _p.maxMtu);
  }

  @override
  Future<Map<String, List<String>>> discover() async {
    _check();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    _check();
    return _p.services;
  }

  @override
  Future<List<int>> read(String service, String characteristic) async {
    _check();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    _check();
    return _p._read(characteristic);
  }

  @override
  Future<int?> readRssi() async {
    _check();
    return _p.rssi;
  }

  @override
  Future<Stream<List<int>>> subscribe(String service, String characteristic) async {
    _check();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _check();
    _p.cccdWrites++;
    final ctrl = _notify.putIfAbsent(characteristic, StreamController<List<int>>.broadcast);
    if (characteristic == GattUuids.temperature || characteristic == GattUuids.humidity) {
      _ticker ??= Timer.periodic(_p.notifyEvery, (_) => _tick());
    }
    return ctrl.stream;
  }

  void _tick() {
    if (!_open) return;
    _p._step();
    _push(GattUuids.temperature, GattCodec.encodeTemperature(_p.temperature));
    _push(GattUuids.humidity, GattCodec.encodeHumidity(_p.humidity));
  }

  void _push(String characteristic, List<int> value) {
    final c = _notify[characteristic];
    if (c != null && !c.isClosed) c.add(value);
  }

  @override
  Future<void> write(
    String service,
    String characteristic,
    List<int> value, {
    bool withoutResponse = false,
  }) async {
    _check();
    if (value.length > _mtu - 3) {
      throw BleException(BleErrorCode.writeFailed,
          'запись ${value.length} байт при MTU $_mtu (максимум ${_mtu - 3})');
    }
    if (_busy) {
      // Android: вторая операция до завершения первой отбрасывается стеком
      throw const BleException(BleErrorCode.writeFailed, 'GATT busy: предыдущая запись не завершена');
    }
    _busy = true;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 8));
      _check();
      _p.writes++;
      if (characteristic == GattUuids.commandRx) {
        final msg = _cmdIn.add(value);
        if (msg != null) unawaited(_runCommand(msg));
      } else if (characteristic == GattUuids.wifiProvision) {
        final msg = _provIn.add(value);
        if (msg != null) unawaited(_runProvisioning(msg));
      } else {
        throw BleException(BleErrorCode.writeFailed, 'характеристика $characteristic не для записи');
      }
    } on ReassemblyException catch (e) {
      throw BleException(BleErrorCode.protocol, e.message);
    } finally {
      _busy = false;
    }
  }

  Future<void> _runCommand(List<int> message) async {
    final result = await _p._execute(message);
    if (!_open) return;
    final sealed = await _p.commandEnvelope.seal(
      utf8.encode(jsonEncode(result)),
      direction: EnvelopeDirection.deviceToApp,
      counter: ++_p._txCounter,
    );
    for (final f in Fragmenter.split(sealed, mtu: _mtu)) {
      _push(GattUuids.resultTx, f);
    }
  }

  void _provStatus(String code) => _push(GattUuids.provisioningStatus, utf8.encode(code));

  Future<void> _runProvisioning(List<int> message) async {
    Map<String, Object?> creds;
    try {
      final opened = await _p.provisioningEnvelope.open(
        message,
        direction: EnvelopeDirection.appToDevice,
        requireEncrypted: true, // пароль Wi-Fi открытым текстом не принимаем
      );
      if (!_p._provReplay.accept(opened.counter!)) {
        _provStatus('e:replay');
        return;
      }
      creds = Map<String, Object?>.from(jsonDecode(utf8.decode(opened.payload)) as Map);
    } on Object {
      _provStatus('e:bad_auth');
      return;
    }
    _p.receivedCredentials.add(creds);
    var outcome = _p.wifiOutcome;
    if (_p.wifiPassword != null && creds['psk'] != _p.wifiPassword) {
      outcome = FakeWifiOutcome.wrongPassword;
    }
    if (outcome == FakeWifiOutcome.silent) return;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    _provStatus('connecting');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    switch (outcome) {
      case FakeWifiOutcome.wrongPassword:
        _provStatus('e:auth_failed');
        return;
      case FakeWifiOutcome.apNotFound:
        _provStatus('e:ap_not_found');
        return;
      case FakeWifiOutcome.noInternet:
        _provStatus('wifi_ok');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        _provStatus('e:no_internet');
        return;
      case FakeWifiOutcome.ok:
      case FakeWifiOutcome.silent:
        _provStatus('wifi_ok');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        _provStatus('mqtt_ok');
        _p.provisioning = false;
        _p.onOnline?.call(creds);
    }
  }

  @override
  Future<void> disconnect() async {
    if (!_open) return;
    _teardown(); // onLost НЕ срабатывает: отключились сами
  }
}
