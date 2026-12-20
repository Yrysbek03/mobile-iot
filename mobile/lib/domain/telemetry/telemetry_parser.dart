import 'dart:convert';

import '../entities/telemetry_point.dart';
import 'metric_catalog.dart';

/// Причина отбраковки записи. Соответствует 10 проверкам из задания:
///  1 тип (JSON-объект, value — число)   -> invalidJson / notAnObject / typeMismatch
///  2 общий диапазон значения           -> outOfGenericRange
///  3 isFinite (NaN / Infinity)         -> nonFinite
///  4 парсинг даты                      -> badTimestamp
///  5 время не из будущего (> 5 мин)    -> futureTimestamp
///  6 не слишком старое (> 30 дней)     -> tooOld
///  7 непустой device_id                -> emptyDeviceId
///  8 известная метрика                 -> unknownMetric
///  9 физический диапазон по метрике    -> outOfPhysicalRange
/// 10 наличие (и соответствие) единицы  -> missingUnit / unitMismatch
enum RejectReason {
  invalidJson,
  notAnObject,
  typeMismatch,
  outOfGenericRange,
  nonFinite,
  badTimestamp,
  futureTimestamp,
  tooOld,
  emptyDeviceId,
  unknownMetric,
  outOfPhysicalRange,
  missingUnit,
  unitMismatch,
}

sealed class ParseResult {
  const ParseResult();
}

final class ParseOk extends ParseResult {
  const ParseOk(this.point);
  final TelemetryPoint point;
}

final class ParseRejected extends ParseResult {
  const ParseRejected(this.reason, [this.detail = '']);
  final RejectReason reason;
  final String detail;

  @override
  String toString() => 'Rejected(${reason.name}${detail.isEmpty ? '' : ': $detail'})';
}

class TelemetryParser {
  TelemetryParser({
    this.catalog = MetricCatalog.standard,
    DateTime Function()? clock,
    this.maxFutureSkew = const Duration(minutes: 5),
    this.maxAge = const Duration(days: 30),
    this.genericLimit = 1e9,
  }) : _clock = clock ?? DateTime.now;

  final MetricCatalog catalog;
  final DateTime Function() _clock;
  final Duration maxFutureSkew;
  final Duration maxAge;
  final double genericLimit;

  // Невалидные по JSON-стандарту NaN/Infinity превращаем в строки,
  // чтобы классифицировать их как nonFinite, а не как битый JSON.
  static final _bareNonFinite =
      RegExp(r'(:\s*)(-?Infinity|NaN)(\s*[,}\]])');
  static final _hasZone = RegExp(r'(Z|z|[+-]\d{2}:?\d{2})$');

  /// Строка (одна JSON-запись). Никогда не бросает.
  ParseResult parseLine(String raw) {
    try {
      var line = raw.trim();
      // `mosquitto_sub -v` печатает "topic {json}" — отрезаем топик.
      if (line.isNotEmpty && !line.startsWith('{') && !line.startsWith('[')) {
        final i = line.indexOf(' {');
        if (i > 0) line = line.substring(i + 1);
      }
      if (line.isEmpty) {
        return const ParseRejected(RejectReason.invalidJson, 'empty line');
      }
      final patched = line.replaceAllMapped(
        _bareNonFinite,
        (m) => '${m[1]}"${m[2]}"${m[3]}',
      );
      final Object? decoded;
      try {
        decoded = jsonDecode(patched);
      } on FormatException catch (e) {
        return ParseRejected(RejectReason.invalidJson, e.message);
      }
      return parseObject(decoded);
    } catch (e) {
      // Последний рубеж: парсер не должен бросать ни при каком входе.
      return ParseRejected(RejectReason.invalidJson, 'unexpected: $e');
    }
  }

  /// Уже декодированный JSON. [deviceIdOverride] — id из MQTT-топика.
  ParseResult parseObject(Object? decoded, {String? deviceIdOverride}) {
    try {
      return _parse(decoded, deviceIdOverride);
    } catch (e) {
      return ParseRejected(RejectReason.typeMismatch, 'unexpected: $e');
    }
  }

  ParseResult _parse(Object? decoded, String? deviceIdOverride) {
    // 1. тип
    if (decoded is! Map) {
      return const ParseRejected(RejectReason.notAnObject);
    }
    final map = decoded;

    // 7. device_id
    final rawId = deviceIdOverride ?? map['device_id'] ?? map['deviceId'];
    if (rawId is! String || rawId.trim().isEmpty) {
      return const ParseRejected(RejectReason.emptyDeviceId);
    }
    final deviceId = rawId.trim();

    // 8. известная метрика
    final rawMetric = map['metric'];
    if (rawMetric is! String || rawMetric.trim().isEmpty) {
      return const ParseRejected(RejectReason.unknownMetric, 'no metric');
    }
    final spec = catalog.lookup(rawMetric);
    if (spec == null) {
      return ParseRejected(RejectReason.unknownMetric, rawMetric);
    }

    // 1. тип значения + 3. isFinite
    final rawValue = map['value'];
    final double value;
    if (rawValue is num) {
      value = rawValue.toDouble();
    } else if (rawValue is String &&
        const {'NaN', 'Infinity', '-Infinity'}.contains(rawValue)) {
      return ParseRejected(RejectReason.nonFinite, rawValue);
    } else {
      return ParseRejected(
          RejectReason.typeMismatch, 'value is ${rawValue.runtimeType}');
    }
    if (!value.isFinite) {
      return ParseRejected(RejectReason.nonFinite, '$value');
    }

    // 2. общий диапазон (защита от мусора вроде 1e300)
    if (value.abs() > genericLimit) {
      return ParseRejected(RejectReason.outOfGenericRange, '$value');
    }

    // 9. физический диапазон метрики
    if (!spec.inRange(value)) {
      return ParseRejected(RejectReason.outOfPhysicalRange,
          '${spec.name}=$value not in [${spec.min}, ${spec.max}]');
    }

    // 10. единица измерения
    final rawUnit = map['unit'];
    if (rawUnit is! String || rawUnit.trim().isEmpty) {
      return const ParseRejected(RejectReason.missingUnit);
    }
    if (!spec.acceptsUnit(rawUnit)) {
      return ParseRejected(
          RejectReason.unitMismatch, '$rawUnit for ${spec.name}');
    }

    // 4. дата
    final ts = parseTimestamp(map['ts'] ?? map['timestamp']);
    if (ts == null) {
      return ParseRejected(RejectReason.badTimestamp, '${map['ts']}');
    }

    final now = _clock().toUtc();
    // 5. не из будущего
    if (ts.isAfter(now.add(maxFutureSkew))) {
      return ParseRejected(RejectReason.futureTimestamp, ts.toIso8601String());
    }
    // 6. не слишком старое
    if (ts.isBefore(now.subtract(maxAge))) {
      return ParseRejected(RejectReason.tooOld, ts.toIso8601String());
    }

    return ParseOk(TelemetryPoint(
      deviceId: deviceId,
      metric: spec.name,
      value: value,
      unit: spec.unit,
      ts: ts,
    ));
  }

  /// ISO-8601 (без зоны считается UTC) или epoch (с / мс). Никогда не бросает.
  static DateTime? parseTimestamp(Object? raw) {
    if (raw is num) {
      if (!raw.isFinite || raw <= 0) return null;
      final ms = raw > 1e12 ? raw.toInt() : (raw * 1000).round();
      if (ms > 8640000000000000) return null;
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    }
    if (raw is String) {
      var s = raw.trim();
      if (s.isEmpty) return null;
      if (!_hasZone.hasMatch(s) && s.contains('T')) s = '${s}Z';
      return DateTime.tryParse(s)?.toUtc();
    }
    return null;
  }
}

/// Разворачивает MQTT-payload в список «плоских» записей.
/// Поддерживаются форматы:
///   {"metric":"temperature","value":21.5,"unit":"°C","ts":...}
///   {"ts":..., "metrics": {"temperature": 21.5, "humidity": 40}}
///   {"ts":..., "temperature": 21.5, "humidity": 40}
List<Map<String, Object?>> expandTelemetryPayload(
  Object? decoded, {
  MetricCatalog catalog = MetricCatalog.standard,
}) {
  if (decoded is List) {
    return decoded
        .expand((e) => expandTelemetryPayload(e, catalog: catalog))
        .toList();
  }
  if (decoded is! Map) return const [];
  if (decoded.containsKey('metric')) {
    return [decoded.map((k, v) => MapEntry('$k', v))];
  }
  final ts = decoded['ts'] ?? decoded['timestamp'];
  final deviceId = decoded['device_id'];
  final units = decoded['units'] is Map ? decoded['units'] as Map : const {};
  final source = decoded['metrics'] is Map ? decoded['metrics'] as Map : decoded;
  final out = <Map<String, Object?>>[];
  source.forEach((k, v) {
    final spec = catalog.lookup('$k');
    if (spec == null) return;
    out.add({
      'device_id': deviceId,
      'metric': spec.name,
      'value': v,
      'unit': units['$k'] ?? spec.unit,
      'ts': ts,
    });
  });
  return out;
}
