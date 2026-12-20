import 'package:freezed_annotation/freezed_annotation.dart';

part 'telemetry_dto.freezed.dart';
part 'telemetry_dto.g.dart';

Object? readItems(Map<dynamic, dynamic> json, String key) =>
    json['items'] ?? json['data'] ?? json['points'] ?? const [];

Object? readCursor(Map<dynamic, dynamic> json, String key) =>
    json['next_cursor'] ?? json['nextCursor'] ?? json['cursor'];

@freezed
abstract class TelemetryPointDto with _$TelemetryPointDto {
  const factory TelemetryPointDto({
    String? deviceId,
    String? metric,
    double? value,
    String? unit,
    Object? ts,
    /// время приёма backend (Lab 7, latency)
    Object? serverTs,
  }) = _TelemetryPointDto;

  factory TelemetryPointDto.fromJson(Map<String, dynamic> json) =>
      _$TelemetryPointDtoFromJson(json);
}

@freezed
abstract class TelemetryPageDto with _$TelemetryPageDto {
  const factory TelemetryPageDto({
    @JsonKey(readValue: readItems)
    @Default(<TelemetryPointDto>[])
    List<TelemetryPointDto> items,
    @JsonKey(readValue: readCursor) String? nextCursor,
  }) = _TelemetryPageDto;

  factory TelemetryPageDto.fromJson(Map<String, dynamic> json) =>
      _$TelemetryPageDtoFromJson(json);
}

@freezed
abstract class ApiErrorDto with _$ApiErrorDto {
  const factory ApiErrorDto({
    /// FastAPI: строка или список {loc, msg, type}
    Object? detail,
    String? message,
    String? code,
    String? requestId,
  }) = _ApiErrorDto;

  factory ApiErrorDto.fromJson(Map<String, dynamic> json) =>
      _$ApiErrorDtoFromJson(json);
}
