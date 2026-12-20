import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/rules/ewma.dart';
import 'package:mobile/core/rules/hysteresis.dart';

void main() {
  group('HysteresisThreshold', () {
    test('6 переходов на числовом примере (raise=30, clear=28)', () {
      final th = HysteresisThreshold.upper(raiseAt: 30, clearAt: 28);
      final input = [25.0, 30.0, 29.0, 28.0, 29.9, 31.0, 28.5, 27.0, 30.0, 20.0];
      final transitions = input.map(th.update).toList();
      expect(transitions, [
        null, // 25 норма
        ThresholdTransition.raised, // 30 >= 30 -> тревога (1)
        null, // 29 в мёртвой зоне — тревога держится
        ThresholdTransition.cleared, // 28 <= 28 -> снята (2)
        null, // 29.9 < 30 — норма, дребезга нет
        ThresholdTransition.raised, // 31 (3)
        null, // 28.5 — ещё не ниже 28
        ThresholdTransition.cleared, // 27 (4)
        ThresholdTransition.raised, // 30 (5)
        ThresholdTransition.cleared, // 20 (6)
      ]);
      expect(transitions.whereType<ThresholdTransition>(), hasLength(6));
    });

    test('без гистерезиса дребезг дал бы много алертов, с ним — один', () {
      final th = HysteresisThreshold.upper(raiseAt: 30, clearAt: 28);
      final noisy = [29.9, 30.1, 29.9, 30.1, 29.8, 30.2, 29.9];
      final t = noisy.map(th.update).whereType<ThresholdTransition>();
      expect(t, [ThresholdTransition.raised]);
    });

    test('нижний порог (батарея: raise<=15, clear>=20); NaN игнорируется', () {
      final th = HysteresisThreshold.lower(raiseAt: 15, clearAt: 20);
      expect(th.update(16), isNull);
      expect(th.update(double.nan), isNull);
      expect(th.update(14), ThresholdTransition.raised);
      expect(th.update(19), isNull);
      expect(th.update(21), ThresholdTransition.cleared);
    });
  });

  group('EwmaAnomalyDetector', () {
    test('находит внедрённую аномалию в синтетическом ряду и только её', () {
      final det = EwmaAnomalyDetector(alpha: 0.1, k: 4, warmup: 20);
      final anomalies = <int>[];
      for (var i = 0; i < 300; i++) {
        final x = i == 150 ? 35.0 : 20 + 0.2 * sin(i.toDouble());
        if (det.update(x) != null) anomalies.add(i);
      }
      expect(anomalies, [150]);
      // аномалия не «испортила» среднее
      expect(det.mean, closeTo(20, 0.3));
    });

    test('во время прогрева аномалии не сигнализируются', () {
      final det = EwmaAnomalyDetector(warmup: 20);
      expect(det.update(1), isNull);
      expect(det.update(1000), isNull);
    });
  });
}
