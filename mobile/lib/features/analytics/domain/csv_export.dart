import 'series.dart';

/// Экспорт ряда в CSV (RFC 4180), который одинаково открывается в Excel и
/// LibreOffice:
///  * разделитель полей — запятая, десятичный разделитель — ТОЧКА
///    (никакого локального формата: «21,5» разорвало бы строку на поля);
///  * время в двух колонках: ISO-8601 UTC и локальное со смещением — так
///    файл однозначен и при этом читаем человеком;
///  * BOM в начале — чтобы Excel распознал UTF-8 в единицах («°C»);
///  * строки заканчиваются CRLF.
class CsvExport {
  const CsvExport._();

  static const header = [
    'ts_utc',
    'ts_local',
    'device_id',
    'metric',
    'unit',
    'bucket',
    'min',
    'avg',
    'max',
    'count',
  ];

  static const bom = '﻿';

  /// Поле с запятой, кавычкой или переводом строки берётся в кавычки.
  static String escape(String v) =>
      RegExp('[",\r\n]').hasMatch(v) ? '"${v.replaceAll('"', '""')}"' : v;

  /// Число без экспоненты и без локали; до 6 знаков, хвостовые нули убраны.
  static String number(double v) {
    if (!v.isFinite) return '';
    // toStringAsFixed для |v| >= 1e21 возвращает экспоненту — пишем целиком
    if (v.abs() >= 1e21) return BigInt.from(v).toString();
    var s = v.toStringAsFixed(6);
    if (s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
    }
    return s == '-0' ? '0' : s;
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// Локальное время с явным смещением: 2026-11-10T17:00:00+05:00.
  static String localIso(DateTime ts, {Duration? offset}) {
    final off = offset ?? ts.toLocal().timeZoneOffset;
    final l = ts.toUtc().add(off);
    final sign = off.isNegative ? '-' : '+';
    final abs = off.abs();
    return '${l.year.toString().padLeft(4, '0')}-${_two(l.month)}-${_two(l.day)}'
        'T${_two(l.hour)}:${_two(l.minute)}:${_two(l.second)}'
        '$sign${_two(abs.inHours)}:${_two(abs.inMinutes % 60)}';
  }

  static String utcIso(DateTime ts) {
    final u = ts.toUtc();
    return '${u.year.toString().padLeft(4, '0')}-${_two(u.month)}-${_two(u.day)}'
        'T${_two(u.hour)}:${_two(u.minute)}:${_two(u.second)}Z';
  }

  /// [localOffset] задаётся в тестах; по умолчанию — часовой пояс телефона.
  static String build(TelemetrySeries s, {Duration? localOffset, bool withBom = true}) {
    final b = StringBuffer();
    if (withBom) b.write(bom);
    b
      ..write(header.join(','))
      ..write('\r\n');
    for (final p in s.points) {
      b
        ..write([
          utcIso(p.ts),
          localIso(p.ts, offset: localOffset),
          escape(s.deviceId),
          escape(s.metric),
          escape(s.unit),
          s.bucket.wire,
          number(p.min),
          number(p.avg),
          number(p.max),
          '${p.count}',
        ].join(','))
        ..write('\r\n');
    }
    return b.toString();
  }

  static String fileName(TelemetrySeries s) {
    String d(DateTime t) {
      final u = t.toUtc();
      return '${u.year}${_two(u.month)}${_two(u.day)}T${_two(u.hour)}${_two(u.minute)}Z';
    }

    final safe = '${s.deviceId}_${s.metric}'.replaceAll(RegExp('[^A-Za-z0-9_-]'), '_');
    return '${safe}_${d(s.from)}_${d(s.to)}_${s.bucket.wire}.csv';
  }
}
