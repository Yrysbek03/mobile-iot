import 'package:freezed_annotation/freezed_annotation.dart';

part 'alert.freezed.dart';

enum AlertLevel { info, warning, critical }

enum AlertKind { thresholdRaised, thresholdCleared, anomaly }

@freezed
abstract class Alert with _$Alert {
  const factory Alert({
    required String deviceId,
    required String metric,
    required AlertLevel level,
    required AlertKind kind,
    required double value,
    required DateTime ts,
    required String message,
  }) = _Alert;
}
