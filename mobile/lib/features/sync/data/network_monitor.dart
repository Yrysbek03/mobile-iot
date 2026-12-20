import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:rxdart/rxdart.dart';

/// Lab 12, п. 7: «есть сеть» ≠ «есть интернет».
///
/// * [offline] — нет ни Wi-Fi, ни мобильной сети (connectivity_plus);
/// * [captivePortal] — сеть есть, но `/healthz` ответил не нашим ответом:
///   редирект на страницу входа, чужой HTML, подменённый сертификат
///   (пиннинг Lab 11 отверг его) — «Wi-Fi без интернета (вход в сеть?)»;
/// * [serverUnreachable] — сеть есть, но наш сервер не отвечает за 3 с;
/// * [online] — `/healthz` → `{"status":"ok"}` через пиннингованный клиент.
enum NetworkState {
  unknown,
  offline,
  captivePortal,
  serverUnreachable,
  online;

  bool get isOnline => this == online;

  String get banner => switch (this) {
        offline => 'Нет соединения',
        captivePortal => 'Wi-Fi без интернета (требуется вход в сеть?)',
        serverUnreachable => 'Сервер недоступен',
        online || unknown => '',
      };
}

enum HealthResult { ok, captive, unreachable }

/// Разбор ответа `/healthz` — чистая функция (тесты без сети).
HealthResult classifyHealth({int? status, Object? body, DioExceptionType? error}) {
  if (error != null) {
    return switch (error) {
      // чужой сертификат = кто-то перехватывает TLS (портал входа)
      DioExceptionType.badCertificate => HealthResult.captive,
      // ответ пришёл, но не 2xx (редирект портала, 403 прокси, 511…)
      DioExceptionType.badResponse => HealthResult.captive,
      _ => HealthResult.unreachable,
    };
  }
  if (status == null) return HealthResult.unreachable;
  if (status >= 300 && status < 400) return HealthResult.captive;
  if (status == 200 && body is Map && body['status'] == 'ok') return HealthResult.ok;
  // 200 с HTML страницы входа, 511 Network Authentication Required и т. п.
  return status >= 500 && status != 511 ? HealthResult.unreachable : HealthResult.captive;
}

/// Проба `/healthz` с таймаутом 3 с через тот же (пиннингованный) адаптер,
/// что и API: портал с подменой сертификата не выдаст себя за наш сервер.
Future<HealthResult> Function() healthProbe(String baseUrl, {HttpClientAdapter? adapter}) {
  final dio = Dio(BaseOptions(
    baseUrl: baseUrl,
    connectTimeout: const Duration(seconds: 3),
    receiveTimeout: const Duration(seconds: 3),
    sendTimeout: const Duration(seconds: 3),
    followRedirects: false,
    responseType: ResponseType.json,
    validateStatus: (s) => s != null && s < 300,
  ));
  if (adapter != null) dio.httpClientAdapter = adapter;
  return () async {
    try {
      final r = await dio.get<Object?>('/healthz');
      return classifyHealth(status: r.statusCode, body: r.data);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.badResponse) {
        return classifyHealth(status: e.response?.statusCode, body: e.response?.data);
      }
      // HTML вместо JSON → ошибка разбора: это тоже «не наш сервер»
      if (e.type == DioExceptionType.unknown && e.error is FormatException) return HealthResult.captive;
      return classifyHealth(error: e.type);
    } catch (_) {
      return HealthResult.unreachable;
    }
  };
}

/// Источник «есть ли сетевой интерфейс» (в тестах — фейк).
abstract interface class ConnectivitySource {
  Future<bool> hasTransport();
  Stream<bool> get changes;
}

class PluginConnectivity implements ConnectivitySource {
  PluginConnectivity([Connectivity? c]) : _c = c ?? Connectivity();
  final Connectivity _c;

  static bool _any(List<ConnectivityResult> r) => r.any((x) => x != ConnectivityResult.none);

  @override
  Future<bool> hasTransport() async => _any(await _c.checkConnectivity());

  @override
  // без distinct: «Wi-Fi подключается» и «Wi-Fi готов» — оба true, но после
  // первого /healthz ещё не проходит, а второе событие и есть сигнал «пора»
  Stream<bool> get changes => _c.onConnectivityChanged.map(_any);
}

/// Состояние сети для баннера и триггер синхронизации при её появлении.
class NetworkMonitor {
  NetworkMonitor({
    required ConnectivitySource connectivity,
    required Future<HealthResult> Function() probe,
    this.recheckEvery = const Duration(seconds: 30),
    this.fastRecheck = const Duration(seconds: 3),
    this.fastRechecks = 5,
    this.log,
  })  : _conn = connectivity,
        _probe = probe;

  final ConnectivitySource _conn;
  final Future<HealthResult> Function() _probe;

  /// Пока не online — перепроверять (портал мог пропустить, сервер подняться).
  final Duration recheckEvery;

  /// Сразу после смены сети интерфейс «есть», а маршрута ещё нет (DHCP,
  /// проверка Android): первые [fastRechecks] перепроверок — каждые [fastRecheck].
  final Duration fastRecheck;
  final int fastRechecks;
  final void Function(String)? log;
  int _fastLeft = 0;

  final _state = BehaviorSubject<NetworkState>.seeded(NetworkState.unknown);
  final _online = StreamController<void>.broadcast();
  StreamSubscription<bool>? _sub;
  Timer? _timer;
  Future<NetworkState>? _checking;

  Stream<NetworkState> get states => _state.stream.distinct();
  NetworkState get current => _state.value;

  /// Переход в online из любого другого состояния — сигнал «синхронизируй».
  Stream<void> get becameOnline => _online.stream;

  void start() {
    _sub ??= _conn.changes.listen((_) {
      _fastLeft = fastRechecks;
      unawaited(check());
    });
    unawaited(check());
  }

  /// Проверить сейчас (параллельные вызовы делят одну пробу).
  Future<NetworkState> check() => _checking ??= _doCheck().whenComplete(() => _checking = null);

  Future<NetworkState> _doCheck() async {
    final NetworkState next;
    if (!await _conn.hasTransport()) {
      next = NetworkState.offline;
    } else {
      next = switch (await _probe()) {
        HealthResult.ok => NetworkState.online,
        HealthResult.captive => NetworkState.captivePortal,
        HealthResult.unreachable => NetworkState.serverUnreachable,
      };
    }
    log?.call('NET ${next.name}');
    _set(next);
    return next;
  }

  void _set(NetworkState next) {
    if (_state.isClosed) return;
    final prev = _state.value;
    _state.add(next);
    if (next.isOnline && !prev.isOnline && !_online.isClosed) _online.add(null);
    _timer?.cancel();
    if (next.isOnline) {
      _fastLeft = 0;
    } else if (next != NetworkState.offline || _fastLeft == 0) {
      // offline без интерфейса ждёт события connectivity; остальное — перепроверка
      final fast = _fastLeft > 0;
      if (fast) _fastLeft--;
      _timer = Timer(fast ? fastRecheck : recheckEvery, () => unawaited(check()));
    }
  }

  Future<void> dispose() async {
    _timer?.cancel();
    await _sub?.cancel();
    await _state.close();
    await _online.close();
  }
}
