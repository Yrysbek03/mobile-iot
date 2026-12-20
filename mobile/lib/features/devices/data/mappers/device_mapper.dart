import '../../../../domain/telemetry/metric_catalog.dart';
import '../../../../domain/telemetry/telemetry_parser.dart';
import '../../domain/entities/entities.dart';
import '../dto/device_dto.dart';
import '../dto/telemetry_dto.dart';

/// DTO -> доменные сущности. Виджеты никогда не видят DTO.
class DeviceMapper {
  const DeviceMapper({this.catalog = MetricCatalog.standard});

  final MetricCatalog catalog;

  Device toDomain(DeviceDto dto, {DateTime? now}) {
    final lastSeen = dto.lastSeenOffsetSec != null
        ? (now ?? DateTime.now()).toUtc().subtract(Duration(seconds: dto.lastSeenOffsetSec!))
        : TelemetryParser.parseTimestamp(dto.lastSeen);
    return Device(
      id: dto.id,
      name: (dto.name == null || dto.name!.trim().isEmpty) ? dto.id : dto.name!,
      type: DeviceType.fromWire(dto.type),
      status: DeviceStatus.fromWire(dto.status.name),
      lastSeen: lastSeen,
      readings: {
        for (final e in dto.readings.entries)
          e.key: MetricReading(
            metric: e.key,
            value: (e.value.value != null && e.value.value!.isFinite) ? e.value.value : null,
            unit: e.value.unit ?? catalog.lookup(e.key)?.unit ?? '',
            ts: TelemetryParser.parseTimestamp(e.value.ts) ?? lastSeen,
          ),
      },
      actuatorOn: dto.actuatorOn,
    );
  }

  DeviceSettings settingsToDomain(DeviceSettingsDto dto, {required String fallbackName}) =>
      DeviceSettings(
        name: dto.name ?? fallbackName,
        telemetryIntervalSec: (dto.telemetryIntervalSec ?? 10).clamp(1, 86400),
        lowThreshold: dto.lowThreshold,
        highThreshold: dto.highThreshold,
      );

  DeviceSettingsDto settingsToDto(DeviceSettings s) => DeviceSettingsDto(
        name: s.name,
        telemetryIntervalSec: s.telemetryIntervalSec,
        lowThreshold: s.lowThreshold,
        highThreshold: s.highThreshold,
      );
}

class TelemetryMapper {
  const TelemetryMapper({this.catalog = MetricCatalog.standard});

  final MetricCatalog catalog;

  /// null — точка не прошла валидацию (битые данные с сервера не роняют UI).
  TelemetryPoint? toDomain(TelemetryPointDto dto,
      {required String deviceId, required String metric}) {
    final ts = TelemetryParser.parseTimestamp(dto.ts);
    final v = dto.value;
    if (ts == null || v == null || !v.isFinite) return null;
    final m = dto.metric ?? metric;
    return TelemetryPoint(
      deviceId: dto.deviceId ?? deviceId,
      metric: m,
      value: v,
      unit: dto.unit ?? catalog.lookup(m)?.unit ?? '',
      ts: ts,
    );
  }

  TelemetryPage pageToDomain(TelemetryPageDto dto,
          {required String deviceId, required String metric}) =>
      TelemetryPage(
        items: dto.items
            .map((e) => toDomain(e, deviceId: deviceId, metric: metric))
            .whereType<TelemetryPoint>()
            .toList(),
        nextCursor: dto.nextCursor,
      );
}
