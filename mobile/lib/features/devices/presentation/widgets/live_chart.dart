import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/env.dart';
import '../../../../core/di/providers.dart';
import '../../../../core/widgets/formatters.dart';
import '../../domain/entities/entities.dart';

/// Live-график: буфер хранит ВСЕ точки (ограничен [capacity] — защита от OOM),
/// а перерисовка идёт не чаще 2 Гц (Lab 7, throttling).
class LiveChart extends ConsumerStatefulWidget {
  const LiveChart({
    super.key,
    required this.deviceId,
    required this.metric,
    this.capacity = 600,
    this.repaintEvery = const Duration(milliseconds: 500),
  });

  final String deviceId;
  final String metric;
  final int capacity;
  final Duration repaintEvery;

  @override
  ConsumerState<LiveChart> createState() => _LiveChartState();
}

class _LiveChartState extends ConsumerState<LiveChart> {
  final ListQueue<TelemetryPoint> _buffer = ListQueue();
  StreamSubscription<TelemetryPoint>? _sub;
  Timer? _ticker;
  bool _dirty = false;
  int _repaints = 0;

  @override
  void initState() {
    super.initState();
    _sub = ref
        .read(deviceRepositoryProvider)
        .watchTelemetry(widget.deviceId)
        .where((p) => p.metric == widget.metric)
        .listen((p) {
      _buffer.addLast(p);
      if (_buffer.length > widget.capacity) _buffer.removeFirst();
      if (!Env.throttleUi) {
        setState(() => _repaints++);
      } else {
        _dirty = true;
      }
    });
    if (Env.throttleUi) {
      _ticker = Timer.periodic(widget.repaintEvery, (_) {
        if (_dirty && mounted) {
          _dirty = false;
          setState(() => _repaints++);
        }
      });
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final points = _buffer.toList(growable: false);
    return Card(
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${metricLabel(widget.metric)} — live (${points.length} точек)',
                style: t.textTheme.titleSmall),
            const SizedBox(height: 8),
            SizedBox(
              height: 140,
              child: points.length < 2
                  ? Center(child: Text('Ожидаем данные… $noData', style: t.textTheme.bodySmall))
                  : RepaintBoundary(
                      child: CustomPaint(
                        size: Size.infinite,
                        painter: _SparkPainter(points, t.colorScheme.primary, _repaints),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SparkPainter extends CustomPainter {
  _SparkPainter(this.points, this.color, this.version);
  final List<TelemetryPoint> points;
  final Color color;
  final int version;

  @override
  void paint(Canvas canvas, Size size) {
    var mn = double.infinity, mx = double.negativeInfinity;
    for (final p in points) {
      mn = math.min(mn, p.value);
      mx = math.max(mx, p.value);
    }
    if (mx - mn < 1e-9) {
      mx += 1;
      mn -= 1;
    }
    final t0 = points.first.ts.millisecondsSinceEpoch.toDouble();
    final t1 = math.max(points.last.ts.millisecondsSinceEpoch.toDouble(), t0 + 1);
    final path = Path();
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      final x = (p.ts.millisecondsSinceEpoch - t0) / (t1 - t0) * size.width;
      final y = size.height - (p.value - mn) / (mx - mn) * size.height;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_SparkPainter old) => old.version != version;
}
