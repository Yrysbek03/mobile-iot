import 'package:freezed_annotation/freezed_annotation.dart';

part 'device_dto.freezed.dart';
part 'device_dto.g.dart';

/// Статус в протоколе. Неизвестное значение -> unknown (forward compatibility):
/// если backend добавит, например, "maintenance", приложение не упадёт.
enum DeviceStatusDto { online, stale, offline, unknown }

String idFromJson(Object? v) => v == null ? '' : '$v';

/// Приводит ответ backend курса к контракту DeviceDto (forward compat, Lab 4).
/// Шаблон курса отдаёт: {"id": "<uuid>", "device_key": "dev-000",
/// "profile": "env", "online": true, "relay": false, "last_seen": ...}.
/// * id = device_key — тот же id, что в MQTT-топиках и deep link;
/// * online: bool -> status online/offline (если поля status нет);
/// * relay -> actuator_on, profile -> type.
Map<String, dynamic> normalizeDeviceJson(Map<String, dynamic> raw) {
  final m = Map<String, dynamic>.from(raw);
  final key = m['device_key'] ?? m['deviceKey'] ?? m['key'];
  if (key is String && key.isNotEmpty) {
    m['uuid'] = m['id'];
    m['id'] = key;
  }
  if (m['status'] == null && m['online'] is bool) {
    m['status'] = (m['online'] as bool) ? 'online' : 'offline';
  }
  if (m['actuator_on'] == null && m['relay'] is bool) m['actuator_on'] = m['relay'];
  m['type'] ??= m['profile'];
  return m;
}

/// Точка телеметрии: время может называться ts / timestamp / time / recorded_at.
Map<String, dynamic> normalizeTelemetryJson(Map<String, dynamic> raw) {
  final m = Map<String, dynamic>.from(raw);
  m['ts'] ??= m['timestamp'] ?? m['time'] ?? m['recorded_at'] ?? m['created_at'];
  m['device_id'] ??= m['device_key'];
  return m;
}

/// Терпимый разбор показаний: {"temperature": {"value":1,"unit":"°C"}}
/// или {"temperature": 21.5}, или список [{"metric":"temperature","value":..}].
Map<String, ReadingDto> readingsFromJson(Object? raw) {
  final out = <String, ReadingDto>{};
  if (raw is Map) {
    raw.forEach((k, v) {
      if (v is Map) {
        out['$k'] = ReadingDto.fromJson(Map<String, dynamic>.from(v));
      } else if (v is num) {
        out['$k'] = ReadingDto(value: v.toDouble());
      } else if (v == null) {
        out['$k'] = const ReadingDto();
      }
    });
  } else if (raw is List) {
    for (final e in raw) {
      if (e is Map && e['metric'] is String) {
        out[e['metric'] as String] = ReadingDto.fromJson(Map<String, dynamic>.from(e));
      }
    }
  }
  return out;
}

@freezed
abstract class ReadingDto with _$ReadingDto {
  const factory ReadingDto({
    double? value,
    String? unit,
    Object? ts,
  }) = _ReadingDto;

  factory ReadingDto.fromJson(Map<String, dynamic> json) =>
      _$ReadingDtoFromJson(json);
}

@freezed
abstract class DeviceDto with _$DeviceDto {
  const factory DeviceDto({
    @JsonKey(fromJson: idFromJson) required String id,
    String? name,
    String? type,
    @JsonKey(unknownEnumValue: DeviceStatusDto.unknown)
    @Default(DeviceStatusDto.unknown)
    DeviceStatusDto status,
    String? lastSeen,
    @JsonKey(fromJson: readingsFromJson)
    @Default(<String, ReadingDto>{})
    Map<String, ReadingDto> readings,
    bool? actuatorOn,
    /// только для мок-данных: «last_seen = сейчас - N секунд»
    int? lastSeenOffsetSec,
  }) = _DeviceDto;

  factory DeviceDto.fromJson(Map<String, dynamic> json) =>
      _$DeviceDtoFromJson(json);
}

@freezed
abstract class DeviceSettingsDto with _$DeviceSettingsDto {
  const factory DeviceSettingsDto({
    String? name,
    int? telemetryIntervalSec,
    double? lowThreshold,
    double? highThreshold,
  }) = _DeviceSettingsDto;

  factory DeviceSettingsDto.fromJson(Map<String, dynamic> json) =>
      _$DeviceSettingsDtoFromJson(json);
}
