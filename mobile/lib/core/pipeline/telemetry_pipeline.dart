import 'dart:async';

import '../../domain/entities/alert.dart';
import '../../domain/entities/telemetry_point.dart';
import '../../domain/telemetry/telemetry_parser.dart';
import '../rules/ewma.dart';
import '../rules/hysteresis.dart';
import '../streams/dedupe.dart';
import '../streams/gap_detector.dart';
import '../streams/moving_window.dart';
import 'pipeline_event.dart';
import 'pipeline_metrics.dart';

export 'pipeline_event.dart';
export 'pipeline_metrics.dart';

class PipelineConfig {
  const PipelineConfig({
    this.windowSize = 10,
    this.expectedInterval = const Duration(seconds: 5),
    this.gapFactor = 3,
    this.dedupeWindow = 4096,
    this.detectAnomalies = true,
    this.ewmaAlpha = 0.1,
    this.ewmaK = 4,
    this.ewmaWarmup = 20,
    this.thresholds = defaultThresholds,
  });

  final int windowSize;
  final Duration expectedInterval;
  final double gapFactor;
  final int dedupeWindow;
  final bool detectAnomalies;
  final double ewmaAlpha;
  final double ewmaK;
  final int ewmaWarmup;
  final Map<String, HysteresisThreshold Function()> thresholds;

  static const Map<String, HysteresisThreshold Function()> defaultThresholds = {
    'temperature': _tempHigh,
    'humidity': _humHigh,
    'co2': _co2High,
    'battery': _batteryLow,
  };

  static HysteresisThreshold _tempHigh() =>
      HysteresisThreshold.upper(raiseAt: 30, clearAt: 28);
  static HysteresisThreshold _humHigh() =>
      HysteresisThreshold.upper(raiseAt: 80, clearAt: 75);
  static HysteresisThreshold _co2High() =>
      HysteresisThreshold.upper(raiseAt: 1500, clearAt: 1200);
  static HysteresisThreshold _batteryLow() =>
      HysteresisThreshold.lower(raiseAt: 15, clearAt: 20);
}

/// Конвейер: парсинг -> валидация -> дедупликация -> gap -> окно ->
/// пороги (гистерезис) -> аномалии (EWMA).
///
/// Ошибка обработки одной строки превращается в [ErrorEvent] и НЕ
/// закрывает поток; ошибки источника тоже конвертируются в события.
class TelemetryPipeline {
  TelemetryPipeline({
    this.config = const PipelineConfig(),
    TelemetryParser? parser,
    PipelineMetrics? metrics,
  })  : parser = parser ?? TelemetryParser(),
        metrics = metrics ?? PipelineMetrics();

  final PipelineConfig config;
  final TelemetryParser parser;
  final PipelineMetrics metrics;

  StreamTransformer<String, PipelineEvent> get transformer =>
      StreamTransformer<String, PipelineEvent>.fromBind(bind);

  Stream<PipelineEvent> bind(Stream<String> lines) {
    final state = PipelineState(config, parser, metrics);
    return lines.transform(
      StreamTransformer<String, PipelineEvent>.fromHandlers(
        handleData: (line, sink) {
          for (final e in state.processLine(line)) {
            sink.add(e);
          }
        },
        handleError: (Object error, StackTrace st, sink) {
          metrics.sourceErrors++;
          sink.add(ErrorEvent(
            reason: null,
            lineNo: state.lineNo,
            detail: 'source error: $error',
          ));
        },
      ),
    );
  }

  /// Синхронная обработка пачки (для бенчмарка и тестов).
  List<PipelineEvent> processAll(Iterable<String> lines) {
    final state = PipelineState(config, parser, metrics);
    final out = <PipelineEvent>[];
    for (final l in lines) {
      out.addAll(state.processLine(l));
    }
    return out;
  }
}

class PipelineState {
  PipelineState(this.config, this.parser, this.metrics)
      : _dedup = Deduplicator<String>(capacity: config.dedupeWindow),
        _gaps = GapDetector(
          expectedInterval: config.expectedInterval,
          factor: config.gapFactor,
        );

  final PipelineConfig config;
  final TelemetryParser parser;
  final PipelineMetrics metrics;
  final Deduplicator<String> _dedup;
  final GapDetector _gaps;
  final Map<String, MovingWindow> _windows = {};
  final Map<String, HysteresisThreshold?> _thresholds = {};
  final Map<String, EwmaAnomalyDetector> _ewma = {};
  int lineNo = 0;

  List<PipelineEvent> processLine(String line) {
    lineNo++;
    metrics.received++;
    try {
      final r = parser.parseLine(line);
      switch (r) {
        case ParseRejected(:final reason, :final detail):
          metrics.reject(reason);
          return [
            ErrorEvent(
              reason: reason,
              lineNo: lineNo,
              raw: line.length > 200 ? '${line.substring(0, 200)}…' : line,
              detail: detail,
            ),
          ];
        case ParseOk(:final point):
          return acceptPoint(point);
      }
    } catch (e) {
      metrics.sourceErrors++;
      return [ErrorEvent(reason: null, lineNo: lineNo, detail: 'internal: $e')];
    }
  }

  List<PipelineEvent> acceptPoint(TelemetryPoint p) {
    if (!_dedup.isNew(p.dedupeKey)) {
      metrics.duplicates++;
      return const [];
    }
    metrics.accepted++;
    final events = <PipelineEvent>[];

    final gap = _gaps.observe(p.seriesKey, p.ts);
    if (gap != null) {
      metrics.gaps++;
      events.add(GapEvent(gap));
    }

    final stats = _windows
        .putIfAbsent(p.seriesKey, () => MovingWindow(config.windowSize))
        .add(p.value);
    events.add(PointEvent(p, stats));

    final th = _thresholds.putIfAbsent(
        p.seriesKey, () => config.thresholds[p.metric]?.call());
    final tr = th?.update(p.value);
    if (tr != null && th != null) {
      metrics.alerts++;
      events.add(AlertEvent(Alert(
        deviceId: p.deviceId,
        metric: p.metric,
        level: tr == ThresholdTransition.raised
            ? AlertLevel.warning
            : AlertLevel.info,
        kind: tr == ThresholdTransition.raised
            ? AlertKind.thresholdRaised
            : AlertKind.thresholdCleared,
        value: p.value,
        ts: p.ts,
        message: tr == ThresholdTransition.raised
            ? '${p.metric}=${p.value}${p.unit} пересёк порог ${th.raiseAt}'
            : '${p.metric}=${p.value}${p.unit} вернулся в норму (${th.clearAt})',
      )));
    }

    if (config.detectAnomalies) {
      final det = _ewma.putIfAbsent(
        p.seriesKey,
        () => EwmaAnomalyDetector(
          alpha: config.ewmaAlpha,
          k: config.ewmaK,
          warmup: config.ewmaWarmup,
        ),
      );
      final a = det.update(p.value);
      if (a != null) {
        metrics.alerts++;
        metrics.anomalies++;
        events.add(AlertEvent(Alert(
          deviceId: p.deviceId,
          metric: p.metric,
          level: AlertLevel.critical,
          kind: AlertKind.anomaly,
          value: p.value,
          ts: p.ts,
          message: 'аномалия ${p.metric}=${p.value} '
              '(z=${a.zScore.toStringAsFixed(1)}, '
              'mean=${a.mean.toStringAsFixed(2)})',
        )));
      }
    }
    return events;
  }
}
