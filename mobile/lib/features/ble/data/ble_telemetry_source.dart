import 'dart:async';
import 'dart:convert';

import 'package:rxdart/rxdart.dart';

import '../../../core/metrics/latency_recorder.dart';
import '../../../core/network/backoff.dart';
import '../../devices/domain/entities/entities.dart';
import '../../devices/domain/repositories/realtime_source.dart';
import '../domain/ble_link_fsm.dart';
import '../domain/ble_service.dart';
import '../domain/fragmenter.dart';
import '../domain/gatt_codec.dart';
import '../domain/gatt_profile.dart';
import 'secure_envelope.dart';

/// BLE как ТРЕТИЙ транспорт (после MQTT и WebSocket): тот же контракт
/// [RealtimeSource] + [CommandGateway], поэтому репозиторий, стор и виджеты
/// из Lab 3–7 работают с локальным каналом без изменений.
///
/// Отвечает за: разрешения и адаптер, подключение с ретраями (GATT 133),
/// согласование MTU, discovery, чтение Device Information/Battery, notify
/// температуры и влажности, команды с фрагментацией и шифрованием,
/// автопереподключение, корректное закрытие.
class BleTelemetrySource implements RealtimeSource, CommandGateway {
  BleTelemetrySource({
    required BleService ble,
    required BlePermissions permissions,
    List<int>? commandKey,
    String? rememberedRemoteId,
    this.onRemember,
    this.commandLatency,
    this.firstValueLatency,
    this.maxConnectAttempts = 3,
    this.desiredMtu = 185,
    this.connectTimeout = const Duration(seconds: 10),
    this.batteryPollEvery = const Duration(seconds: 60),
    this.commandTimeout = const Duration(seconds: 10),
    this.gatt133Pause = const Duration(milliseconds: 600),
    Backoff? backoff,
    DateTime Function()? clock,
    int Function()? counterSeed,
  })  : _ble = ble,
        _permissions = permissions,
        _envelope = SecureEnvelope(commandKey),
        _remoteId = rememberedRemoteId,
        _backoff = backoff ?? Backoff(base: const Duration(seconds: 1), max: const Duration(seconds: 15)),
        _clock = clock ?? DateTime.now,
        _counter = (counterSeed ?? _secondsSinceEpoch)() {
    _fsm = BleLinkFsm(onTransition: (_, to, _) => _onLinkState(to));
  }

  static int _secondsSinceEpoch() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final BleService _ble;
  final BlePermissions _permissions;
  final SecureEnvelope _envelope;
  final Backoff _backoff;
  final DateTime Function() _clock;

  /// Запомнить дескриптор последнего устройства (ускоряет повторный вход).
  final void Function(String? remoteId)? onRemember;
  final LatencyRecorder? commandLatency;

  /// «От начала подключения до первого значения» — эксперимент 12a.
  final LatencyRecorder? firstValueLatency;
  final int maxConnectAttempts;
  final int desiredMtu;
  final Duration connectTimeout;
  final Duration batteryPollEvery;
  final Duration commandTimeout;

  /// Пауза перед повтором после Android GATT 133 (умножается на номер попытки).
  final Duration gatt133Pause;

  late final BleLinkFsm _fsm;
  final _events = StreamController<RealtimeEvent>.broadcast();
  final _status = StreamController<ConnectionStatus>.broadcast();
  final _link = BehaviorSubject<BleLinkState>.seeded(BleLinkState.idle);
  final _info = BehaviorSubject<BleDeviceInfo?>.seeded(null);

  ConnectionStatus _current = ConnectionStatus.disconnected;
  String? _remoteId;
  String? _advName;
  BleConnection? _conn;
  final List<StreamSubscription<Object?>> _subs = [];
  StreamSubscription<BleAdapterState>? _adapterSub;
  Timer? _batteryTimer;
  Timer? _retryTimer;
  Completer<void>? _retryWake;
  bool _running = false;
  bool _disposed = false;
  int _generation = 0;
  DateTime? _openStartedAt;
  bool _firstValueSeen = false;
  bool _relayOn = false;

  // --- команды
  final Reassembler _resultAssembler = Reassembler();
  final ReplayGuard _resultReplay = ReplayGuard();
  final Map<String, Completer<Map<String, Object?>>> _pending = {};
  Future<void> _writeChain = Future<void>.value();
  int _counter;

  @override
  final RealtimeStats stats = RealtimeStats();

  @override
  String? lastError;

  @override
  Stream<RealtimeEvent> get events => _events.stream;

  @override
  Stream<ConnectionStatus> get status => _status.stream;

  @override
  ConnectionStatus get currentStatus => _current;

  /// Подробное состояние канала для экрана BLE.
  ValueStream<BleLinkState> get linkState => _link.stream;
  ValueStream<BleDeviceInfo?> get deviceInfo => _info.stream;
  String? get remoteId => _remoteId;
  bool get hasDevice => _remoteId != null;
  bool get encrypted => _envelope.hasKey;

  static ConnectionStatus statusOf(BleLinkState s) => switch (s) {
        BleLinkState.ready => ConnectionStatus.connected,
        BleLinkState.checking ||
        BleLinkState.connecting ||
        BleLinkState.discovering ||
        BleLinkState.subscribing =>
          ConnectionStatus.connecting,
        BleLinkState.reconnecting => ConnectionStatus.backoff,
        BleLinkState.idle ||
        BleLinkState.failed ||
        BleLinkState.needPermission ||
        BleLinkState.adapterOff =>
          ConnectionStatus.disconnected,
      };

  void _onLinkState(BleLinkState s) {
    if (!_link.isClosed) _link.add(s);
    final next = statusOf(s);
    if (next != _current) {
      _current = next;
      if (!_status.isClosed) _status.add(next);
    }
  }

  // ------------------------------------------------------------ lifecycle

  @override
  Future<void> start() async {
    if (_running || _disposed) return;
    _running = true;
    _adapterSub ??= _ble.adapterState.listen(_onAdapter);
    if (_remoteId == null) {
      lastError = 'Устройство не выбрано. Откройте «Локальное подключение» и найдите его.';
      return;
    }
    unawaited(_open(reconnect: false).catchError((_) {}));
  }

  /// Подключиться к устройству, выбранному на экране сканирования.
  /// Завершается, когда канал готов; бросает [BleException] при неудаче.
  Future<void> connectTo(BleScanResult device) async {
    await _ble.stopScan(); // скан обязательно останавливаем до connect
    await _close(notifyOffline: false);
    _fsm.dispatch(BleLinkEvent.stop);
    _remoteId = device.remoteId;
    _advName = device.name;
    onRemember?.call(_remoteId);
    _running = true;
    _adapterSub ??= _ble.adapterState.listen(_onAdapter);
    await _open(reconnect: false);
  }

  /// Забыть устройство (кнопка «Отключить»).
  Future<void> forget() async {
    await _close(notifyOffline: true);
    _remoteId = null;
    onRemember?.call(null);
    _fsm.dispatch(BleLinkEvent.stop);
    if (!_info.isClosed) _info.add(null);
  }

  @override
  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    await _close(notifyOffline: false);
    _fsm.dispatch(BleLinkEvent.stop);
  }

  @override
  void setInterest(Set<String> deviceIds) {
    // Одно BLE-соединение = одно устройство; фильтр по видимости не нужен.
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _running = false;
    await _close(notifyOffline: false);
    await _adapterSub?.cancel();
    await _events.close();
    await _status.close();
    await _link.close();
    await _info.close();
  }

  void _onAdapter(BleAdapterState s) {
    if (!_running) return;
    if (s == BleAdapterState.off) {
      lastError = const BleException(BleErrorCode.adapterOff, 'adapter off').userMessage;
      unawaited(_close(notifyOffline: true));
      _fsm.dispatch(BleLinkEvent.adapterOff);
    } else if (s == BleAdapterState.on &&
        _fsm.state == BleLinkState.adapterOff &&
        _remoteId != null) {
      unawaited(_open(reconnect: true).catchError((_) {}));
    }
  }

  // ------------------------------------------------------------ connect

  Future<void> _open({required bool reconnect}) async {
    final id = _remoteId;
    if (id == null) return;
    final gen = ++_generation;
    bool stale() => gen != _generation || !_running || _disposed;

    _openStartedAt = _clock();
    _firstValueSeen = false;
    // После потери связи автомат уже в reconnecting: предусловия проверяем
    // заново (за время паузы могли выключить Bluetooth), но без возврата в idle.
    final resuming = _fsm.state == BleLinkState.reconnecting;
    if (!resuming) _fsm.dispatch(BleLinkEvent.start);

    // 1. Разрешения
    var perm = await _permissions.status();
    if (perm == BlePermissionStatus.denied) perm = await _permissions.request();
    if (stale()) return;
    if (perm != BlePermissionStatus.granted) {
      final e = BleException(
        perm == BlePermissionStatus.denied
            ? BleErrorCode.permissionDenied
            : BleErrorCode.permissionPermanentlyDenied,
        'bluetooth permission: ${perm.name}',
      );
      lastError = e.userMessage;
      if (resuming) {
        _fsm
          ..dispatch(BleLinkEvent.stop)
          ..dispatch(BleLinkEvent.start);
      }
      _fsm.dispatch(BleLinkEvent.permissionDenied);
      throw e;
    }

    // 2. Адаптер
    final adapter = await _ble.currentAdapterState();
    if (stale()) return;
    if (adapter != BleAdapterState.on) {
      final e = BleException(
        adapter == BleAdapterState.unsupported ? BleErrorCode.unsupported : BleErrorCode.adapterOff,
        'adapter: ${adapter.name}',
      );
      lastError = e.userMessage;
      _fsm.dispatch(BleLinkEvent.adapterOff);
      throw e;
    }
    _fsm.dispatch(resuming ? BleLinkEvent.retry : BleLinkEvent.preconditionsOk);

    // 3. Подключение с ретраями. Первое подключение — [maxConnectAttempts]
    // попыток; восстановление после потери связи — пока источник запущен.
    for (var attempt = 1;; attempt++) {
      try {
        await _connectOnce(id, gen);
        if (stale()) {
          await _close(notifyOffline: false);
          return;
        }
        _backoff.reset();
        lastError = null;
        return;
      } on BleException catch (e) {
        if (stale()) return;
        lastError = e.userMessage;
        await _dropConnection();
        final exhausted = !reconnect && attempt >= maxConnectAttempts;
        if (!e.isTransient || exhausted) {
          _fsm
            ..dispatch(BleLinkEvent.attemptFailed)
            ..dispatch(BleLinkEvent.retriesExhausted);
          rethrow;
        }
        _fsm.dispatch(BleLinkEvent.attemptFailed);
        // GATT 133: стеку Android нужно время закрыть прошлый клиент.
        final delay = e.isGatt133
            ? gatt133Pause * attempt
            : _backoff.next();
        await _sleep(delay);
        if (stale()) return;
        stats.reconnects++;
        _fsm.dispatch(BleLinkEvent.retry);
      }
    }
  }

  Future<void> _sleep(Duration d) {
    final c = Completer<void>();
    _retryWake = c;
    _retryTimer?.cancel();
    _retryTimer = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }

  Future<void> _connectOnce(String id, int gen) async {
    final conn = await _ble.connect(id, timeout: connectTimeout);
    _conn = conn;
    if (gen != _generation) return;
    _fsm.dispatch(BleLinkEvent.connected);

    // MTU: больше полезных данных в одной записи, меньше кадров на команду.
    var mtu = conn.mtu;
    try {
      mtu = await conn.requestMtu(desiredMtu);
    } on BleException {
      // не критично: останемся на 23 и будем фрагментировать
    }

    final services = await conn.discover().timeout(connectTimeout,
        onTimeout: () => throw const BleException(BleErrorCode.timeout, 'discovery timeout'));
    if (!services.containsKey(GattUuids.envService)) {
      throw const BleException(
          BleErrorCode.profileMismatch, 'нет сервиса Environmental Sensing 0x181A');
    }
    _fsm.dispatch(BleLinkEvent.servicesDiscovered);

    final info = await _readInfo(conn, services, mtu);
    if (!_info.isClosed) _info.add(info);

    // Подписки. setNotifyValue(true) == запись 0x0001 в дескриптор CCCD (0x2902).
    final temp = await conn.subscribe(GattUuids.envService, GattUuids.temperature);
    _subs.add(temp.listen((b) => _onMeasurement(info.serial, 'temperature', '°C', b)));
    if (services[GattUuids.envService]!.contains(GattUuids.humidity)) {
      final hum = await conn.subscribe(GattUuids.envService, GattUuids.humidity);
      _subs.add(hum.listen((b) => _onMeasurement(info.serial, 'humidity', '%', b)));
    }
    if (services.containsKey(GattUuids.commandService)) {
      final res = await conn.subscribe(GattUuids.commandService, GattUuids.resultTx);
      _resultAssembler.reset();
      _subs.add(res.listen(_onResultFrame));
    }
    _fsm.dispatch(BleLinkEvent.subscribed);

    final now = _clock().toUtc();
    _emit(StatusEvent(info.serial, DeviceStatus.online, now, relayOn: _relayOn));
    if (info.batteryPercent != null) _emitBattery(info.serial, info.batteryPercent!, now);
    stats.connectedSince = now;

    unawaited(conn.onLost.then((_) => _onLost(gen)));
    _batteryTimer?.cancel();
    _batteryTimer = Timer.periodic(batteryPollEvery, (_) => _pollBattery(gen));
  }

  Future<BleDeviceInfo> _readInfo(
      BleConnection conn, Map<String, List<String>> services, int mtu) async {
    Future<String?> text(String char) async {
      if (!(services[GattUuids.deviceInfoService]?.contains(char) ?? false)) return null;
      try {
        final s = GattCodec.decodeString(await conn.read(GattUuids.deviceInfoService, char));
        return s.isEmpty ? null : s;
      } on BleException {
        return null;
      }
    }

    int? battery;
    if (services.containsKey(GattUuids.batteryService)) {
      try {
        battery = GattCodec.decodeBatteryLevel(
            await conn.read(GattUuids.batteryService, GattUuids.batteryLevel));
      } on Object {
        battery = null; // необязательная характеристика
      }
    }
    final serial = await text(GattUuids.serialNumber);
    final name = (_advName == null || _advName!.isEmpty) ? 'BLE-устройство' : _advName!;
    return BleDeviceInfo(
      // Серийник — постоянная идентичность; remoteId — только запасной вариант.
      serial: serial ?? 'ble-${conn.remoteId.replaceAll(':', '').toLowerCase()}',
      name: name,
      manufacturer: await text(GattUuids.manufacturerName),
      model: await text(GattUuids.modelNumber),
      firmware: await text(GattUuids.firmwareRevision),
      batteryPercent: battery,
      rssi: await conn.readRssi(),
      mtu: mtu,
    );
  }

  void _onMeasurement(String deviceId, String metric, String unit, List<int> bytes) {
    final now = _clock().toUtc();
    stats
      ..messagesReceived += 1
      ..bytesReceived += bytes.length
      ..lastMessageAt = now;
    double? value;
    try {
      value = metric == 'temperature'
          ? GattCodec.decodeTemperature(bytes)
          : GattCodec.decodeHumidity(bytes);
    } on GattDecodeException catch (e) {
      lastError = e.message;
      return;
    }
    if (value == null) return; // «значение неизвестно» — не рисуем 0
    if (!_firstValueSeen) {
      _firstValueSeen = true;
      final started = _openStartedAt;
      if (started != null) firstValueLatency?.add(_clock().difference(started));
    }
    _emit(TelemetryEvent(
      TelemetryPoint(deviceId: deviceId, metric: metric, value: value, unit: unit, ts: now),
    ));
  }

  void _emitBattery(String deviceId, int percent, DateTime now) {
    _emit(TelemetryEvent(TelemetryPoint(
      deviceId: deviceId,
      metric: 'battery',
      value: percent.toDouble(),
      unit: '%',
      ts: now,
    )));
  }

  Future<void> _pollBattery(int gen) async {
    final conn = _conn;
    final info = _info.valueOrNull;
    if (conn == null || info == null || gen != _generation || !conn.isConnected) return;
    try {
      final level = GattCodec.decodeBatteryLevel(
          await _enqueue(() => conn.read(GattUuids.batteryService, GattUuids.batteryLevel)));
      final rssi = await _enqueue(conn.readRssi);
      if (gen != _generation) return;
      if (!_info.isClosed) _info.add(info.copyWith(batteryPercent: level, rssi: rssi));
      _emitBattery(info.serial, level, _clock().toUtc());
    } on Object {
      // потерю связи обработает onLost
    }
  }

  void _emit(RealtimeEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  // ------------------------------------------------------------ link loss

  void _onLost(int gen) {
    if (gen != _generation || !_running || _disposed) return;
    final serial = _info.valueOrNull?.serial;
    lastError = const BleException(BleErrorCode.disconnected, 'link lost').userMessage;
    if (serial != null) _emit(StatusEvent(serial, DeviceStatus.offline, _clock().toUtc()));
    _failPending('Связь с устройством потеряна');
    unawaited(_dropConnection());
    if (!_fsm.dispatch(BleLinkEvent.linkLost)) return;
    stats.reconnects++;
    unawaited(() async {
      await _sleep(_backoff.next());
      if (gen != _generation || !_running) return;
      await _open(reconnect: true).catchError((_) {});
    }());
  }

  Future<void> _dropConnection() async {
    _batteryTimer?.cancel();
    _batteryTimer = null;
    // сначала забираем ссылки, потом await: метод может быть вызван повторно,
    // пока отменяются подписки
    final subs = List.of(_subs);
    _subs.clear();
    final c = _conn;
    _conn = null;
    for (final s in subs) {
      await s.cancel();
    }
    if (c != null) {
      try {
        await c.disconnect();
      } on Object {
        // соединение уже мертво
      }
    }
  }

  Future<void> _close({required bool notifyOffline}) async {
    _generation++;
    _retryTimer?.cancel();
    final wake = _retryWake;
    if (wake != null && !wake.isCompleted) wake.complete();
    _failPending('Соединение закрыто');
    final serial = _info.valueOrNull?.serial;
    await _dropConnection();
    if (notifyOffline && serial != null) {
      _emit(StatusEvent(serial, DeviceStatus.offline, _clock().toUtc()));
    }
  }

  // ------------------------------------------------------------ commands

  /// Все операции GATT идут строго по очереди: Android не ставит записи в
  /// очередь сам, вторая запись до завершения первой просто теряется.
  Future<T> _enqueue<T>(Future<T> Function() op) {
    final c = Completer<T>();
    _writeChain = _writeChain.then((_) async {
      try {
        c.complete(await op());
      } on Object catch (e, st) {
        c.completeError(e, st);
      }
    });
    return c.future;
  }

  void _failPending(String reason) {
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(BleException(BleErrorCode.disconnected, reason));
    }
    _pending.clear();
  }

  static String shortId(String commandId) =>
      commandId.replaceAll('-', '').padRight(8, '0').substring(0, 8);

  @override
  Stream<CommandUpdate> send(DeviceCommand command) async* {
    yield CommandUpdate(commandId: command.commandId, phase: CommandPhase.sending);
    final conn = _conn;
    if (conn == null || !conn.isConnected || _fsm.state != BleLinkState.ready) {
      yield CommandUpdate(
        commandId: command.commandId,
        phase: CommandPhase.failed,
        message: 'Нет локального соединения с устройством',
      );
      return;
    }
    final id = shortId(command.commandId);
    final started = _clock();
    final waiter = Completer<Map<String, Object?>>();
    _pending[id] = waiter;
    try {
      final body = utf8.encode(jsonEncode({
        'id': id,
        'name': command.name == 'set_power' ? 'relay' : command.name,
        ...command.params,
      }));
      final sealed = await _envelope.seal(
        body,
        direction: EnvelopeDirection.appToDevice,
        counter: ++_counter,
      );
      final frames = Fragmenter.split(sealed, mtu: conn.mtu);
      await _enqueue(() async {
        for (final f in frames) {
          await conn.write(GattUuids.commandService, GattUuids.commandRx, f);
        }
      });
      yield CommandUpdate(commandId: command.commandId, phase: CommandPhase.sent);

      final result = await waiter.future.timeout(commandTimeout);
      commandLatency?.add(_clock().difference(started));
      if (result['ok'] == true) {
        final on = result['on'];
        if (on is bool) {
          _relayOn = on;
          final serial = _info.valueOrNull?.serial;
          if (serial != null) {
            _emit(StatusEvent(serial, DeviceStatus.online, _clock().toUtc(), relayOn: on));
          }
        }
        yield CommandUpdate(commandId: command.commandId, phase: CommandPhase.acked);
      } else {
        yield CommandUpdate(
          commandId: command.commandId,
          phase: CommandPhase.failed,
          message: _deviceErrorText(result['err']),
        );
      }
    } on TimeoutException {
      // Контроллер UI покажет «состояние неизвестно», а не «выполнено».
      return;
    } on BleException catch (e) {
      yield CommandUpdate(
          commandId: command.commandId, phase: CommandPhase.failed, message: e.userMessage);
    } on Object catch (e) {
      yield CommandUpdate(
          commandId: command.commandId, phase: CommandPhase.failed, message: 'Ошибка BLE: $e');
    } finally {
      _pending.remove(id);
    }
  }

  static String _deviceErrorText(Object? err) => switch ('$err') {
        'replay' => 'Устройство отклонило команду как повторную',
        'encryption_required' => 'Устройство принимает только зашифрованные команды',
        'bad_auth' => 'Ключ устройства не совпал. Добавьте устройство заново.',
        'unknown_command' => 'Устройство не знает такую команду',
        final e => 'Устройство сообщило об ошибке: $e',
      };

  Future<void> _onResultFrame(List<int> frame) async {
    stats.bytesReceived += frame.length;
    try {
      final message = _resultAssembler.add(frame);
      if (message == null) return;
      final opened = await _envelope.open(message, direction: EnvelopeDirection.deviceToApp);
      if (opened.encrypted && !_resultReplay.accept(opened.counter!)) {
        stats.duplicatesDropped++;
        return;
      }
      final json = jsonDecode(utf8.decode(opened.payload));
      if (json is! Map) return;
      final waiter = _pending['${json['id']}'];
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(Map<String, Object?>.from(json));
      }
    } on Object catch (e) {
      lastError = 'Ответ устройства не разобран: $e';
    }
  }
}
