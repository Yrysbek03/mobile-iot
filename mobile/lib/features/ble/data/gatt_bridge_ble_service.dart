import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/ble_service.dart';
import '../domain/gatt_profile.dart';

/// «GATT поверх TCP» — мост к Python-симулятору периферии
/// (`simulator/ble_peripheral.py`, `simulator/provisionable_device.py`).
///
/// Зачем: на Android-эмуляторе нет Bluetooth, а Lab 8/10 нужно проверять
/// сквозным образом (приложение -> устройство -> брокер -> backend).
/// Мост повторяет семантику GATT: read / write / notify по UUID, MTU 23 с
/// согласованием, запись длиннее MTU-3 отклоняется. Радиочасть (реклама,
/// RSSI, помехи) при этом НЕ проверяется — это оговорено в отчёте.
///
/// Протокол — JSON-строки:
///   -> {"op":"read","id":1,"char":"…"}      <- {"op":"res","id":1,"ok":true,"value":"<hex>"}
///   -> {"op":"write","id":2,"char":"…","value":"<hex>"}
///   -> {"op":"subscribe","id":3,"char":"…"} <- {"op":"notify","char":"…","value":"<hex>"}
///   -> {"op":"mtu","id":4,"mtu":185}        <- {"op":"res","id":4,"ok":true,"mtu":185}
///   <- {"op":"hello","name":"…","rssi":-55,"adv":[…],"services":{…}}  (сразу после connect)
class GattBridgeBleService implements BleService {
  GattBridgeBleService({required this.host, this.port = 8766});

  final String host;
  final int port;
  final _adapter = StreamController<BleAdapterState>.broadcast();
  StreamController<List<BleScanResult>>? _scan;
  Timer? _scanTimer;
  Timer? _scanStop;

  String get _remoteId => '$host:$port';

  @override
  Stream<BleAdapterState> get adapterState => _adapter.stream;

  @override
  Future<BleAdapterState> currentAdapterState() async => BleAdapterState.on;

  @override
  Future<bool> requestEnable() async => true;

  @override
  bool get isScanning => _scan != null;

  /// «Реклама»: короткое подключение, чтение hello и разрыв.
  Future<BleScanResult?> _probe() async {
    Socket? s;
    try {
      s = await Socket.connect(host, port, timeout: const Duration(seconds: 2));
      final line = await utf8.decoder
          .bind(s)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 2));
      final hello = jsonDecode(line) as Map<String, dynamic>;
      return BleScanResult(
        remoteId: _remoteId,
        name: '${hello['name'] ?? 'sim'}',
        rssi: (hello['rssi'] as num?)?.toInt() ?? -60,
        serviceUuids: [
          for (final u in (hello['adv'] as List? ?? const [])) GattUuids.normalize('$u'),
        ],
      );
    } on Object {
      return null;
    } finally {
      s?.destroy();
    }
  }

  @override
  Stream<List<BleScanResult>> scan({
    required List<String> withServices,
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (withServices.isEmpty) {
      throw ArgumentError('скан без фильтра по service UUID запрещён');
    }
    unawaited(stopScan());
    final filter = withServices.map(GattUuids.normalize).toSet();
    final ctrl = StreamController<List<BleScanResult>>();
    _scan = ctrl;
    Future<void> poll() async {
      final r = await _probe();
      if (ctrl.isClosed) return;
      ctrl.add([
        if (r != null && r.serviceUuids.any(filter.contains)) r,
      ]);
    }

    unawaited(poll());
    _scanTimer = Timer.periodic(const Duration(seconds: 2), (_) => poll());
    _scanStop = Timer(timeout, stopScan);
    ctrl.onCancel = stopScan;
    return ctrl.stream;
  }

  @override
  Future<void> stopScan() async {
    final ctrl = _scan;
    if (ctrl == null) return;
    _scan = null;
    _scanTimer?.cancel();
    _scanStop?.cancel();
    if (!ctrl.isClosed) unawaited(ctrl.close());
  }

  @override
  Future<BleConnection> connect(String remoteId,
      {Duration timeout = const Duration(seconds: 10)}) async {
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      socket.setOption(SocketOption.tcpNoDelay, true);
      final conn = _BridgeConnection(socket, remoteId);
      await conn.hello.timeout(timeout);
      return conn;
    } on TimeoutException {
      throw const BleException(BleErrorCode.timeout, 'симулятор не ответил');
    } on SocketException catch (e) {
      throw BleException(BleErrorCode.connectFailed, 'симулятор недоступен: ${e.message}');
    }
  }
}

class _BridgeConnection implements BleConnection {
  _BridgeConnection(this._socket, this.remoteId) {
    _sub = utf8.decoder.bind(_socket).transform(const LineSplitter()).listen(
          _onLine,
          onDone: _onClosed,
          onError: (_) => _onClosed(),
          cancelOnError: true,
        );
  }

  final Socket _socket;
  @override
  final String remoteId;
  late final StreamSubscription<String> _sub;
  final Completer<Map<String, dynamic>> _hello = Completer();
  final Completer<void> _lost = Completer<void>();
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final Map<String, StreamController<List<int>>> _notify = {};
  int _nextId = 1;
  int _mtu = 23;
  bool _open = true;
  bool _closing = false;

  Future<Map<String, dynamic>> get hello => _hello.future;

  @override
  int get mtu => _mtu;

  @override
  bool get isConnected => _open;

  @override
  Future<void> get onLost => _lost.future;

  static String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  static List<int> _unhex(String s) =>
      [for (var i = 0; i + 1 < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)];

  void _onLine(String line) {
    final Map<String, dynamic> m;
    try {
      m = jsonDecode(line) as Map<String, dynamic>;
    } on Object {
      return;
    }
    switch (m['op']) {
      case 'hello':
        if (!_hello.isCompleted) _hello.complete(m);
      case 'res':
        _pending.remove(m['id'])?.complete(m);
      case 'notify':
        final c = _notify[GattUuids.normalize('${m['char']}')];
        if (c != null && !c.isClosed) c.add(_unhex('${m['value'] ?? ''}'));
    }
  }

  void _onClosed() {
    if (!_open) return;
    _open = false;
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(const BleException(BleErrorCode.disconnected, 'link lost'));
      }
    }
    _pending.clear();
    for (final c in _notify.values) {
      unawaited(c.close());
    }
    if (!_closing && !_lost.isCompleted) _lost.complete();
  }

  Future<Map<String, dynamic>> _call(Map<String, Object?> req) async {
    if (!_open) throw const BleException(BleErrorCode.disconnected, 'not connected');
    final id = _nextId++;
    final c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    _socket.writeln(jsonEncode({...req, 'id': id}));
    final res = await c.future.timeout(const Duration(seconds: 5), onTimeout: () {
      _pending.remove(id);
      throw const BleException(BleErrorCode.timeout, 'GATT operation timeout');
    });
    if (res['ok'] != true) {
      throw BleException(
        req['op'] == 'write' ? BleErrorCode.writeFailed : BleErrorCode.protocol,
        '${res['err'] ?? 'error'}',
      );
    }
    return res;
  }

  @override
  Future<int> requestMtu(int desired) async {
    final res = await _call({'op': 'mtu', 'mtu': desired});
    return _mtu = (res['mtu'] as num?)?.toInt() ?? 23;
  }

  @override
  Future<Map<String, List<String>>> discover() async {
    final h = await hello;
    final raw = h['services'] as Map? ?? const {};
    return {
      for (final e in raw.entries)
        GattUuids.normalize('${e.key}'): [
          for (final c in (e.value as List)) GattUuids.normalize('$c'),
        ],
    };
  }

  @override
  Future<List<int>> read(String service, String characteristic) async {
    final res = await _call({'op': 'read', 'char': characteristic});
    return _unhex('${res['value'] ?? ''}');
  }

  @override
  Future<void> write(
    String service,
    String characteristic,
    List<int> value, {
    bool withoutResponse = false,
  }) async {
    await _call({'op': 'write', 'char': characteristic, 'value': _hex(value)});
  }

  @override
  Future<Stream<List<int>>> subscribe(String service, String characteristic) async {
    final ctrl = _notify.putIfAbsent(characteristic, StreamController<List<int>>.broadcast);
    await _call({'op': 'subscribe', 'char': characteristic});
    return ctrl.stream;
  }

  @override
  Future<int?> readRssi() async {
    final h = await hello;
    return (h['rssi'] as num?)?.toInt();
  }

  @override
  Future<void> disconnect() async {
    _closing = true;
    await _sub.cancel();
    _socket.destroy();
    _onClosed();
  }
}
