import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/features/analytics/domain/series.dart';
import 'package:mobile/features/analytics/domain/series_math.dart';
import 'package:mobile/features/analytics/presentation/analytics_controller.dart';
import 'package:mobile/features/analytics/presentation/analytics_screen.dart';
import 'package:mobile/features/analytics/presentation/series_chart.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';

import '../helpers.dart';

final now = DateTime.utc(2026, 11, 10, 12);

/// Ряд 15m за сутки: разрыв на 2 часа, пик в одном бакете.
TelemetrySeries daySeries(SeriesQuery q, {SeriesOrigin origin = SeriesOrigin.network}) {
  final points = <SeriesPoint>[];
  for (var i = 0; i < 96; i++) {
    if (i >= 40 && i < 48) continue; // данных не было
    final spike = i == 70;
    points.add(SeriesPoint(
      ts: q.from.add(Duration(minutes: 15 * i)),
      min: 21.8,
      max: spike ? 90 : 22.6,
      avg: spike ? 24.0 : 22.2,
      count: 90,
    ));
  }
  return TelemetrySeries(
    deviceId: q.deviceId,
    metric: q.metric,
    unit: '°C',
    from: q.from,
    to: q.to,
    bucket: SeriesBucket.m15,
    source: 'telemetry_15m',
    points: points,
    stats: computeStats(points, range: q.range, intervalSec: 10),
    fetchedAt: now.subtract(const Duration(minutes: 3)),
    origin: origin,
    payloadBytes: 4096,
  );
}

class FakeHistory implements TelemetryHistoryRepository {
  final List<SeriesQuery> queries = [];
  SeriesOrigin origin = SeriesOrigin.network;
  Object? fail;
  bool empty = false;

  @override
  Future<TelemetrySeries> getSeries(SeriesQuery query, {bool forceRefresh = false}) async {
    queries.add(query);
    if (fail != null) throw fail!;
    final s = daySeries(query, origin: origin);
    if (!empty) return s;
    return TelemetrySeries(
      deviceId: s.deviceId, metric: s.metric, unit: s.unit, from: s.from, to: s.to,
      bucket: s.bucket, source: s.source, points: const [], stats: SeriesStats.empty,
      fetchedAt: s.fetchedAt,
    );
  }

  @override
  Future<void> invalidateDevice(String deviceId) async {}
}

void main() {
  Future<FakeHistory> pump(
    WidgetTester t, {
    FakeHistory? history,
    DeviceSettings? settings,
    List<(String, String)>? shared,
  }) async {
    t.view.physicalSize = const Size(2000, 2600); // все чипы периода помещаются в ряд
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    final h = history ?? FakeHistory();
    final repo = mockRepo();
    await t.runAsync(repo.refresh); // список загружен — настройки устройства доступны
    // у мока настоящий Future.delayed — в fake-async зоне теста он бы завис
    if (settings != null) await t.runAsync(() => repo.saveSettings('d1', settings));
    await t.pumpWidget(wrapApp(
      const AnalyticsScreen(deviceId: 'd1'),
      overrides: [
        deviceRepositoryProvider.overrideWithValue(repo),
        historyRepositoryProvider.overrideWithValue(h),
        analyticsClockProvider.overrideWithValue(() => now),
        csvSharerProvider.overrideWithValue((name, csv) async => shared?.add((name, csv))),
      ],
    ));
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    return h;
  }

  LineChartData chartData(WidgetTester t) => t.widget<LineChart>(find.byType(LineChart)).data;

  testWidgets('график: полоса min–max, линия без сглаживания, разрыв = два сегмента', (t) async {
    await pump(t);
    final data = chartData(t);
    // 2 сегмента × (min, max, avg) + маркеры аномалий
    final lines = data.lineBarsData.where((b) => b.barWidth > 0).toList();
    expect(lines.length, 2); // линия разорвана на пропуске, а не проведена через него
    expect(data.lineBarsData.every((b) => !b.isCurved), isTrue);
    expect(data.betweenBarsData.length, 2); // заливка min–max на каждом сегменте
    // последняя точка первого сегмента и первая второго не соединены
    final gap = lines[1].spots.first.x - lines[0].spots.last.x;
    expect(gap, greaterThan(3 * 900));
    expect(t.widget<LineChart>(find.byType(LineChart)).duration, Duration.zero); // без анимации
  });

  testWidgets('статистика: min/max/avg/p95, число измерений и доля пропусков', (t) async {
    await pump(t);
    Text text(String key) => t.widget<Text>(find.byKey(ValueKey(key)));
    expect(text('stat-min').data, '21.80 °C');
    expect(text('stat-max').data, '90.00 °C'); // пик виден в максимуме
    expect(text('stat-avg').data, startsWith('22.'));
    expect(text('stat-count').data, '${88 * 90}');
    expect(text('stat-missing').data, '8.3 %'); // 8 из 96 бакетов пусты
    expect(find.text('p95 (≈)'), findsOneWidget);
  });

  testWidgets('пороги из настроек устройства рисуются линиями, выход за порог помечен', (t) async {
    await pump(t,
        settings: const DeviceSettings(name: 'Гостиная', lowThreshold: 18, highThreshold: 30));
    final data = chartData(t);
    expect(data.extraLinesData.horizontalLines.map((l) => l.y), [30, 18]);
    // ось включает порог, иначе линия ушла бы за край
    expect(data.minY, lessThanOrEqualTo(18));
    // маркер на бакете с max = 90 (сама линия avg там всего 24)
    final markers = data.lineBarsData.where((b) => b.barWidth == 0 && b.spots.length == 1);
    expect(markers.any((b) => b.spots.single.y == 90), isTrue);
  });

  testWidgets('переключатель «показать аномалии» убирает маркеры', (t) async {
    await pump(t);
    final before = chartData(t).lineBarsData.length;
    await t.tap(find.byKey(const ValueKey('toggle-anomalies')));
    await t.pump();
    expect(chartData(t).lineBarsData.length, before - 1);
  });

  testWidgets('индикатор источника: сервер / кеш с возрастом / нет связи', (t) async {
    final h = FakeHistory();
    await pump(t, history: h);
    String source() => t.widget<Text>(find.byKey(const ValueKey('series-source'))).data!;
    expect(source(), startsWith('Загружено с сервера'));
    expect(source(), contains('шаг 15 минут'));
    expect(source(), contains('88 точек'));
    expect(source(), contains('4.0 КБ'));

    h.origin = SeriesOrigin.staleCache;
    await t.tap(find.byKey(const ValueKey('period-h6')));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(source(), startsWith('Нет связи — данные из кеша (обновлено'));
  });

  testWidgets('селектор периода: 6 вариантов + свой; смена периода — новый запрос', (t) async {
    final h = await pump(t);
    for (final p in AnalyticsPeriod.values) {
      expect(find.byKey(ValueKey('period-${p.name}')), findsOneWidget);
    }
    expect(h.queries.single.range, const Duration(hours: 24));
    await t.tap(find.byKey(const ValueKey('period-d7')));
    await t.pump(const Duration(milliseconds: 100));
    expect(h.queries.last.range, const Duration(days: 7));
    expect(h.queries.last.bucket, isNull); // bucket=auto: решает сервер
  });

  testWidgets('экспорт CSV: файл с заголовком и строкой на каждую точку', (t) async {
    final shared = <(String, String)>[];
    await pump(t, shared: shared);
    await t.tap(find.byKey(const ValueKey('export-csv')));
    await t.pump();
    final (name, csv) = shared.single;
    expect(name, endsWith('_15m.csv'));
    final lines = csv.trim().split('\r\n');
    expect(lines.first, endsWith('ts_utc,ts_local,device_id,metric,unit,bucket,min,avg,max,count'));
    expect(lines.length, 1 + 88);
  });

  testWidgets('нет данных за период — пустое состояние, а не пустой график', (t) async {
    await pump(t, history: FakeHistory()..empty = true);
    expect(find.text('За этот период данных нет'), findsOneWidget);
    expect(find.byType(SeriesChart), findsNothing);
  });

  testWidgets('ошибка сети без кеша — понятное сообщение и «Повторить»', (t) async {
    final h = FakeHistory()..fail = const NetworkFailure();
    await pump(t, history: h);
    expect(find.textContaining('Нет связи с сервером'), findsOneWidget);
    h.fail = null;
    await t.tap(find.text('Повторить'));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(SeriesChart), findsOneWidget);
  });
}
