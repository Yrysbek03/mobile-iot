import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../../../core/widgets/formatters.dart';
import '../domain/series.dart';
import '../domain/series_math.dart';

enum _BarKind { min, max, avg, anomaly, breach }

/// График ряда: полоса min–max + линия avg, разрывы на пропусках данных,
/// пороговые линии, маркеры аномалий, тултип с точными значениями.
///
/// Правила курса (типичные ошибки Lab 9):
///  * `isCurved: false` — сглаживание рисует значения, которых не было;
///  * через пропуск линия НЕ проводится (отдельный сегмент на каждый кусок);
///  * ось Y стабильна ([NiceAxis] с гистерезисом), анимации нет.
class SeriesChart extends StatelessWidget {
  const SeriesChart({
    super.key,
    required this.series,
    required this.axis,
    this.lowThreshold,
    this.highThreshold,
    this.anomalies = const [],
    this.showAnomalies = true,
    this.height = 260,
  });

  final TelemetrySeries series;

  /// Состояние оси живёт у родителя — гистерезис переживает перестроения.
  final NiceAxis axis;
  final double? lowThreshold;
  final double? highThreshold;
  final List<int> anomalies;
  final bool showAnomalies;
  final double height;

  double _x(DateTime ts) => ts.difference(series.from).inMilliseconds / 1000;

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// Подписи оси времени — в ЛОКАЛЬНОМ времени телефона (данные хранятся в UTC).
  String _timeLabel(double x) {
    final t = series.from.add(Duration(milliseconds: (x * 1000).round())).toLocal();
    final range = series.to.difference(series.from);
    if (range <= const Duration(hours: 24)) return '${_two(t.hour)}:${_two(t.minute)}';
    if (range <= const Duration(days: 7)) {
      return '${_two(t.day)}.${_two(t.month)}\n${_two(t.hour)}:${_two(t.minute)}';
    }
    return '${_two(t.day)}.${_two(t.month)}';
  }

  static String _fullTime(DateTime ts) {
    final t = ts.toLocal();
    return '${_two(t.day)}.${_two(t.month)}.${t.year} ${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final points = series.points;
    final unit = displayUnit(series.unit);
    final segments = splitOnGaps(points, series.step);
    final hasBand = points.any((p) => p.max > p.min);

    // --- ось Y: данные + пороги, чтобы пороговая линия не уходила за край
    var lo = double.infinity, hi = double.negativeInfinity;
    for (final p in points) {
      if (p.min < lo) lo = p.min;
      if (p.max > hi) hi = p.max;
    }
    for (final th in [lowThreshold, highThreshold]) {
      if (th == null) continue;
      if (th < lo) lo = th;
      if (th > hi) hi = th;
    }
    final (minY, maxY) = axis.fit(lo, hi);

    // --- серии: на каждый сегмент min, max (невидимые, между ними заливка) и avg
    final bars = <LineChartBarData>[];
    final kinds = <_BarKind>[];
    final owners = <List<SeriesPoint>>[]; // точки, которым соответствуют spots бара
    final bands = <BetweenBarsData>[];
    LineChartBarData invisible(List<FlSpot> spots) => LineChartBarData(
          spots: spots,
          isCurved: false,
          barWidth: 0,
          color: Colors.transparent,
          dotData: const FlDotData(show: false),
        );
    for (final seg in segments) {
      if (hasBand) {
        bars.add(invisible([for (final p in seg) FlSpot(_x(p.ts), p.min)]));
        kinds.add(_BarKind.min);
        owners.add(seg);
        bars.add(invisible([for (final p in seg) FlSpot(_x(p.ts), p.max)]));
        kinds.add(_BarKind.max);
        owners.add(seg);
        bands.add(BetweenBarsData(
          fromIndex: bars.length - 2,
          toIndex: bars.length - 1,
          color: cs.primary.withValues(alpha: 0.16),
        ));
      }
      bars.add(LineChartBarData(
        spots: [for (final p in seg) FlSpot(_x(p.ts), p.avg)],
        isCurved: false, // телеметрию не сглаживаем
        barWidth: 2,
        color: cs.primary,
        // одиночная точка между двумя разрывами линией не рисуется — ставим точку
        dotData: FlDotData(
          show: seg.length == 1 || points.length <= 60,
          getDotPainter: (_, _, _, _) =>
              FlDotCirclePainter(radius: 2.5, color: cs.primary, strokeWidth: 0),
        ),
      ));
      kinds.add(_BarKind.avg);
      owners.add(seg);
    }

    // --- маркеры: выход за порог (по min/max бакета) и аномалии EWMA
    final breachIdx = thresholdBreaches(points, low: lowThreshold, high: highThreshold);
    if (breachIdx.isNotEmpty) {
      final pts = [for (final i in breachIdx) points[i]];
      bars.add(LineChartBarData(
        spots: [
          for (final p in pts)
            FlSpot(_x(p.ts), highThreshold != null && p.max >= highThreshold! ? p.max : p.min),
        ],
        barWidth: 0,
        color: Colors.transparent,
        dotData: FlDotData(
          getDotPainter: (_, _, _, _) => FlDotCirclePainter(
              radius: 3.5, color: cs.error, strokeWidth: 1, strokeColor: cs.surface),
        ),
      ));
      kinds.add(_BarKind.breach);
      owners.add(pts);
    }
    if (showAnomalies && anomalies.isNotEmpty) {
      final pts = [for (final i in anomalies) if (i < points.length) points[i]];
      bars.add(LineChartBarData(
        spots: [
          for (final p in pts)
            // маркер ставим на то значение бакета, что дальше от среднего
            FlSpot(_x(p.ts), (p.max - p.avg) >= (p.avg - p.min) ? p.max : p.min),
        ],
        barWidth: 0,
        color: Colors.transparent,
        dotData: FlDotData(
          getDotPainter: (_, _, _, _) =>
              FlDotCrossPainter(size: 10, width: 2, color: cs.tertiary),
        ),
      ));
      kinds.add(_BarKind.anomaly);
      owners.add(pts);
    }

    final rangeSec = series.to.difference(series.from).inMilliseconds / 1000;
    final labelStyle = t.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant);

    return Semantics(
      label: 'График ${metricLabel(series.metric)}: ${points.length} точек, '
          'бакет ${series.bucket.label}',
      child: SizedBox(
        height: height,
        child: LineChart(
          duration: Duration.zero, // без анимации: при обновлении она даёт jank
          transformationConfig: const FlTransformationConfig(
            scaleAxis: FlScaleAxis.horizontal, // pinch-zoom и pan по времени
            maxScale: 25,
          ),
          LineChartData(
            minX: 0,
            maxX: rangeSec <= 0 ? 1 : rangeSec,
            minY: minY,
            maxY: maxY,
            clipData: const FlClipData.all(),
            lineBarsData: bars,
            betweenBarsData: bands,
            gridData: FlGridData(
              drawVerticalLine: false,
              horizontalInterval: axis.step,
              getDrawingHorizontalLine: (_) =>
                  FlLine(color: cs.outlineVariant.withValues(alpha: 0.5), strokeWidth: 1),
            ),
            borderData: FlBorderData(show: false),
            titlesData: FlTitlesData(
              topTitles: const AxisTitles(),
              rightTitles: const AxisTitles(),
              leftTitles: AxisTitles(
                // единица измерения на оси обязательна
                axisNameWidget: unit.isEmpty ? null : Text(unit, style: labelStyle),
                axisNameSize: 16,
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: 44,
                  interval: axis.step,
                  getTitlesWidget: (v, meta) => SideTitleWidget(
                    meta: meta,
                    child: Text(_axisNumber(v, axis.step), style: labelStyle),
                  ),
                ),
              ),
              bottomTitles: AxisTitles(
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: rangeSec > 86400 && rangeSec <= 7 * 86400 ? 34 : 22,
                  interval: rangeSec <= 0 ? 1 : rangeSec / 4,
                  getTitlesWidget: (v, meta) {
                    // крайние подписи обрезаются краем — пропускаем их
                    if (v <= meta.min || v >= meta.max) return const SizedBox.shrink();
                    return SideTitleWidget(
                      meta: meta,
                      child: Text(_timeLabel(v), style: labelStyle, textAlign: TextAlign.center),
                    );
                  },
                ),
              ),
            ),
            extraLinesData: ExtraLinesData(horizontalLines: [
              if (highThreshold != null) _threshold(highThreshold!, 'Верхний порог', cs),
              if (lowThreshold != null) _threshold(lowThreshold!, 'Нижний порог', cs),
            ]),
            lineTouchData: LineTouchData(
              touchSpotThreshold: 24,
              getTouchedSpotIndicator: (bar, indexes) => [
                for (final _ in indexes)
                  bar.barWidth == 0
                      ? null
                      : TouchedSpotIndicatorData(
                          FlLine(color: cs.outline, strokeWidth: 1),
                          FlDotData(
                            getDotPainter: (_, _, _, _) => FlDotCirclePainter(
                                radius: 4, color: cs.primary, strokeColor: cs.surface, strokeWidth: 2),
                          ),
                        ),
              ],
              touchTooltipData: LineTouchTooltipData(
                maxContentWidth: 220,
                fitInsideHorizontally: true,
                fitInsideVertically: true,
                getTooltipColor: (_) => cs.inverseSurface,
                getTooltipItems: (spots) {
                  // касание задевает сразу min, max и avg одной точки — текст
                  // показываем один раз, у линии avg
                  var shown = false;
                  return [
                    for (final s in spots)
                      if (!shown &&
                          kinds[s.barIndex] == _BarKind.avg &&
                          s.spotIndex >= 0 &&
                          s.spotIndex < owners[s.barIndex].length)
                        () {
                          shown = true;
                          return _tooltip(owners[s.barIndex][s.spotIndex], unit, cs);
                        }()
                      else
                        null,
                  ];
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  LineTooltipItem _tooltip(SeriesPoint p, String unit, ColorScheme cs) {
    final u = unit.isEmpty ? '' : ' $unit';
    final style = TextStyle(color: cs.onInverseSurface, fontSize: 12, height: 1.35);
    final body = p.count <= 1 && p.min == p.max
        ? '${_num(p.avg)}$u'
        : 'сред. ${_num(p.avg)}$u\nмин. ${_num(p.min)} · макс. ${_num(p.max)}$u\nизмерений: ${p.count}';
    return LineTooltipItem(
      '${_fullTime(p.ts)}\n',
      style.copyWith(fontWeight: FontWeight.w600),
      textAlign: TextAlign.left,
      children: [TextSpan(text: body, style: style)],
    );
  }

  static String _num(double v) => v.abs() >= 1000 ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  static String _axisNumber(double v, double step) {
    final digits = step >= 1 ? 0 : (step >= 0.1 ? 1 : 2);
    return v.toStringAsFixed(digits);
  }

  static HorizontalLine _threshold(double y, String label, ColorScheme cs) => HorizontalLine(
        y: y,
        color: cs.error,
        strokeWidth: 1.5,
        dashArray: [6, 4],
        label: HorizontalLineLabel(
          show: true,
          alignment: Alignment.topRight,
          padding: const EdgeInsets.only(right: 4, bottom: 2),
          style: TextStyle(color: cs.error, fontSize: 10, fontWeight: FontWeight.w600),
          labelResolver: (_) => label,
        ),
      );
}
