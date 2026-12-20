import 'package:dio/dio.dart';

import '../../../core/network/api_error_mapper.dart';
import '../../../core/network/api_paths.dart';

/// Страница pull: `GET /api/v1/sync`.
class SyncPage {
  const SyncPage({
    required this.devices,
    required this.commands,
    required this.alerts,
    required this.cursor,
    required this.hasMore,
    required this.full,
    this.serverTime,
  });

  final List<Map<String, dynamic>> devices;
  final List<Map<String, dynamic>> commands;
  final List<Map<String, dynamic>> alerts;
  final String cursor;
  final bool hasMore;
  final bool full;
  final DateTime? serverTime;

  factory SyncPage.fromJson(Map<String, dynamic> j) {
    List<Map<String, dynamic>> list(String k) =>
        [for (final e in (j[k] as List? ?? const [])) if (e is Map) Map<String, dynamic>.from(e)];
    return SyncPage(
      devices: list('devices'),
      commands: list('commands'),
      alerts: list('alerts'),
      cursor: '${j['cursor'] ?? ''}',
      hasMore: j['has_more'] == true,
      full: j['full'] == true,
      serverTime: DateTime.tryParse('${j['server_time']}'),
    );
  }
}

/// Сетевая сторона синхронизации (в тестах — фейк).
abstract interface class SyncRemote {
  Future<SyncPage> pull({String? cursor, int limit = 200});

  /// `POST /devices/{id}/commands` → CommandOut.
  Future<Map<String, dynamic>> postCommand(String deviceId, Map<String, Object?> body);

  /// `PATCH /devices/{id}/config` → ConfigState.
  Future<Map<String, dynamic>> patchConfig(String deviceId, Map<String, Object?> body);
}

class SyncApi implements SyncRemote {
  SyncApi(this._dio, {ApiErrorMapper mapper = const ApiErrorMapper()}) : _mapper = mapper;

  final Dio _dio;
  final ApiErrorMapper _mapper;

  Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } catch (e) {
      throw _mapper.map(e);
    }
  }

  static Map<String, dynamic> _map(Object? d) =>
      d is Map ? Map<String, dynamic>.from(d) : <String, dynamic>{};

  @override
  Future<SyncPage> pull({String? cursor, int limit = 200}) => _guard(() async {
        final r = await _dio.get<dynamic>('/sync', queryParameters: {
          'limit': limit,
          'cursor': ?cursor,
        });
        return SyncPage.fromJson(_map(r.data));
      });

  @override
  Future<Map<String, dynamic>> postCommand(String deviceId, Map<String, Object?> body) =>
      _guard(() async {
        final r = await _dio.post<dynamic>(
          ApiPaths.commands(deviceId),
          data: body,
          options: Options(headers: {'Idempotency-Key': '${body['command_id']}'}),
        );
        return _map(r.data);
      });

  @override
  Future<Map<String, dynamic>> patchConfig(String deviceId, Map<String, Object?> body) =>
      _guard(() async {
        final r = await _dio.patch<dynamic>(ApiPaths.config(deviceId), data: body);
        return _map(r.data);
      });
}
