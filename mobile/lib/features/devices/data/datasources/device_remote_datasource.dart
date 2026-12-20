import 'package:dio/dio.dart';

import '../../../../core/network/api_error_mapper.dart';
import '../../../../core/network/api_paths.dart';
import '../../domain/entities/entities.dart';
import '../dto/device_dto.dart';
import '../dto/telemetry_dto.dart';

/// Статистика ETag (Lab 4, advanced): сколько ответов 304 и сэкономленных байт.
class EtagStats {
  int requests = 0;
  int notModified = 0;
  int bytesReceived = 0;
  int bytesSavedEstimate = 0;
}

/// REST-датасорс. Возвращает DTO; все ошибки — AppFailure.
class DeviceRemoteDataSource {
  DeviceRemoteDataSource(this._dio, {ApiErrorMapper mapper = const ApiErrorMapper()})
      : _mapper = mapper;

  final Dio _dio;
  final ApiErrorMapper _mapper;
  final EtagStats etagStats = EtagStats();

  String? _devicesEtag;
  List<DeviceDto>? _devicesCache;
  int _lastListBytes = 0;

  Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } catch (e) {
      throw _mapper.map(e);
    }
  }

  Future<List<DeviceDto>> listDevices() => _guard(() async {
        etagStats.requests++;
        final res = await _dio.get<dynamic>(
          ApiPaths.devices,
          options: Options(
            headers: {if (_devicesEtag != null) 'If-None-Match': _devicesEtag},
            validateStatus: (s) => s != null && (s >= 200 && s < 300 || s == 304),
          ),
        );
        if (res.statusCode == 304 && _devicesCache != null) {
          etagStats
            ..notModified += 1
            ..bytesSavedEstimate += _lastListBytes;
          return _devicesCache!;
        }
        final data = res.data;
        final list = data is List
            ? data
            : (data is Map ? (data['items'] ?? data['data'] ?? const []) : const []) as List;
        final dtos = list
            .whereType<Map>()
            .map((e) => DeviceDto.fromJson(normalizeDeviceJson(Map<String, dynamic>.from(e))))
            .where((d) => d.id.isNotEmpty)
            .toList();
        _devicesEtag = res.headers.value('etag');
        _devicesCache = dtos;
        _lastListBytes = int.tryParse(res.headers.value('content-length') ?? '') ??
            '${res.data}'.length;
        etagStats.bytesReceived += _lastListBytes;
        return dtos;
      });

  Future<DeviceDto> getDevice(String id) => _guard(() async {
        final res = await _dio.get<Map<String, dynamic>>(ApiPaths.device(id));
        return DeviceDto.fromJson(normalizeDeviceJson(res.data ?? const {}));
      });

  Future<DeviceSettingsDto> getSettings(String id) => _guard(() async {
        final res = await _dio.get<Map<String, dynamic>>(ApiPaths.device(id));
        final m = res.data ?? const <String, dynamic>{};
        final s = m['settings'];
        return DeviceSettingsDto.fromJson(
            s is Map ? Map<String, dynamic>.from(s) : m);
      });

  Future<void> updateSettings(String id, DeviceSettingsDto dto) => _guard(() async {
        await _dio.patch<dynamic>(ApiPaths.device(id), data: dto.toJson());
        _devicesEtag = null; // список изменился
      });

  /// История: keyset-пагинация курсором. [since] — для catch-up (Lab 7).
  Future<TelemetryPageDto> getTelemetry({
    required String id,
    String? metric,
    DateTime? from,
    DateTime? to,
    TelemetryAgg agg = TelemetryAgg.raw,
    String? bucket,
    String? cursor,
    int limit = 100,
    DateTime? since,
  }) =>
      _guard(() async {
        final res = await _dio.get<dynamic>(
          ApiPaths.telemetry(id),
          queryParameters: {
            if (metric != null) 'metric': metric,
            if (from != null) 'from': from.toUtc().toIso8601String(),
            if (to != null) 'to': to.toUtc().toIso8601String(),
            if (since != null) 'since': since.toUtc().toIso8601String(),
            if (agg != TelemetryAgg.raw) 'agg': agg.name,
            if (bucket != null) 'bucket': bucket,
            if (cursor != null) 'cursor': cursor,
            'limit': limit,
          },
        );
        final data = res.data;
        if (data is List) {
          return TelemetryPageDto(
            items: data
                .whereType<Map>()
                .map((e) => TelemetryPointDto.fromJson(
                    normalizeTelemetryJson(Map<String, dynamic>.from(e))))
                .toList(),
          );
        }
        final map = Map<String, dynamic>.from(data is Map ? data : const {});
        final page = TelemetryPageDto.fromJson(map);
        final rawItems = map['items'] ?? map['data'] ?? map['points'];
        if (rawItems is! List) return page;
        return page.copyWith(
          items: rawItems
              .whereType<Map>()
              .map((e) => TelemetryPointDto.fromJson(
                  normalizeTelemetryJson(Map<String, dynamic>.from(e))))
              .toList(),
        );
      });

  /// Команда через REST (fallback, если MQTT не используется).
  Future<Map<String, dynamic>> postCommand(String deviceId, Map<String, Object?> body,
          {required String idempotencyKey}) =>
      _guard(() async {
        final res = await _dio.post<dynamic>(
          ApiPaths.commands(deviceId),
          data: body,
          options: Options(headers: {'Idempotency-Key': idempotencyKey}),
        );
        return res.data is Map ? Map<String, dynamic>.from(res.data as Map) : {};
      });

  Future<Map<String, dynamic>> getCommand(String deviceId, String commandId) =>
      _guard(() async {
        final res = await _dio.get<dynamic>(ApiPaths.command(deviceId, commandId));
        return res.data is Map ? Map<String, dynamic>.from(res.data as Map) : {};
      });
}
