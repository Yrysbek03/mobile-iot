import '../../domain/entities/alert.dart';
import '../../domain/entities/telemetry_point.dart';
import '../../domain/telemetry/telemetry_parser.dart';
import '../streams/gap_detector.dart';
import '../streams/moving_window.dart';

sealed class PipelineEvent {
  const PipelineEvent();
}

final class PointEvent extends PipelineEvent {
  const PointEvent(this.point, this.window);
  final TelemetryPoint point;
  final WindowStats window;
}

final class AlertEvent extends PipelineEvent {
  const AlertEvent(this.alert);
  final Alert alert;
}

final class GapEvent extends PipelineEvent {
  const GapEvent(this.gap);
  final Gap gap;
}

final class ErrorEvent extends PipelineEvent {
  const ErrorEvent({required this.reason, required this.lineNo, this.raw, this.detail = ''});

  /// null — ошибка источника (а не отбраковка записи).
  final RejectReason? reason;
  final int lineNo;
  final String? raw;
  final String detail;
}
