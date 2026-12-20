import '../../domain/telemetry/telemetry_parser.dart';

/// Счётчики конвейера (выводятся CLI в конце работы).
class PipelineMetrics {
  int received = 0;
  int accepted = 0;
  int duplicates = 0;
  int alerts = 0;
  int anomalies = 0;
  int gaps = 0;
  int sourceErrors = 0;
  final Map<RejectReason, int> rejected = {};

  int get rejectedTotal => rejected.values.fold(0, (a, b) => a + b);

  void reject(RejectReason r) => rejected[r] = (rejected[r] ?? 0) + 1;

  int rejectedOf(Iterable<RejectReason> reasons) =>
      reasons.fold(0, (a, r) => a + (rejected[r] ?? 0));

  Map<String, Object> toJson() => {
        'received': received,
        'accepted': accepted,
        'rejected': rejectedTotal,
        'rejected_by_reason': {
          for (final e in rejected.entries) e.key.name: e.value,
        },
        'duplicates': duplicates,
        'alerts': alerts,
        'anomalies': anomalies,
        'gaps': gaps,
        'source_errors': sourceErrors,
      };

  String format() {
    final b = StringBuffer()
      ..writeln('=== Pipeline metrics ===')
      ..writeln('обработано (строк) : $received')
      ..writeln('принято            : $accepted')
      ..writeln('отброшено          : $rejectedTotal');
    final sorted = rejected.entries.toList()
      ..sort((a, b) => a.key.index.compareTo(b.key.index));
    for (final e in sorted) {
      b.writeln('  - ${e.key.name.padRight(20)}: ${e.value}');
    }
    b
      ..writeln('дубликатов         : $duplicates')
      ..writeln('разрывов (gap)     : $gaps')
      ..writeln('алертов            : $alerts (из них аномалий: $anomalies)')
      ..writeln('ошибок источника   : $sourceErrors');
    return b.toString();
  }
}
