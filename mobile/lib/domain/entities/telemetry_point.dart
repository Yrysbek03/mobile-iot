import 'package:freezed_annotation/freezed_annotation.dart';

import '../telemetry/telemetry_parser.dart';

part 'telemetry_point.freezed.dart';

/// Одна точка телеметрии. Инварианты проверяются в конструкторе,
/// время всегда хранится в UTC.
@freezed
abstract class TelemetryPoint with _$TelemetryPoint {
  @Assert('deviceId.length > 0', 'deviceId must not be empty')
  @Assert('metric.length > 0', 'metric must not be empty')
  @Assert('value.isFinite', 'value must be finite')
  @Assert('ts.isUtc', 'ts must be UTC')
  // не const: проверки isFinite/isUtc не являются константными выражениями
  factory TelemetryPoint({
    required String deviceId,
    required String metric,
    required double value,
    required String unit,
    required DateTime ts,
  }) = _TelemetryPoint;

  const TelemetryPoint._();

  /// Ключ дедупликации: одна и та же метрика устройства в один момент.
  String get dedupeKey => '$deviceId|$metric|${ts.microsecondsSinceEpoch}';

  /// Ключ временного ряда.
  String get seriesKey => '$deviceId|$metric';

  /// Безопасный парсинг: никогда не бросает исключение.
  static ParseResult tryParse(String raw, {DateTime? now}) =>
      TelemetryParser(clock: now == null ? null : () => now).parseLine(raw);

  Map<String, Object?> toJson() => {
        'device_id': deviceId,
        'metric': metric,
        'value': value,
        'unit': unit,
        'ts': ts.toIso8601String(),
      };
}
