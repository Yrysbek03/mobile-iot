import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../../../core/errors/app_failure.dart';
import '../data/drift_series_cache.dart';
import '../data/history_repository_impl.dart';
import '../data/series_cache.dart';
import '../domain/series.dart';
import '../domain/series_math.dart';

/// Предустановленные периоды + произвольный диапазон.
enum AnalyticsPeriod {
  h1(Duration(hours: 1), '1 ч'),
  h6(Duration(hours: 6), '6 ч'),
  h24(Duration(hours: 24), '24 ч'),
  d7(Duration(days: 7), '7 д'),
  d30(Duration(days: 30), '30 д'),
  y1(Duration(days: 365), '1 год'),
  custom(Duration.zero, 'Свой');

  const AnalyticsPeriod(this.duration, this.label);
  final Duration duration;
  final String label;
}

final analyticsDatabaseProvider = Provider<AnalyticsDatabase>((ref) {
  final db = AnalyticsDatabase.open();
  ref.onDispose(db.close);
  return db;
});

final seriesCacheStoreProvider = Provider<SeriesCacheStore>(
  (ref) => DriftSeriesCacheStore(ref.watch(analyticsDatabaseProvider)),
);

final seriesRemoteProvider = Provider<SeriesRemote>((ref) => Env.useMock
    ? MockSeriesRemote(benchPoints: Env.chartBenchPoints)
    : HistoryRemoteDataSource(ref.watch(apiDioProvider)));

final historyRepositoryProvider = Provider<TelemetryHistoryRepository>(
  (ref) => CachedHistoryRepository(
    remote: ref.watch(seriesRemoteProvider),
    cache: ref.watch(seriesCacheStoreProvider),
  ),
);

/// Часы контроллера — подменяются в тестах.
final analyticsClockProvider = Provider<DateTime Function()>((_) => DateTime.now);

class AnalyticsState {
  const AnalyticsState({
    this.period = AnalyticsPeriod.h24,
    this.customFrom,
    this.customTo,
    this.metric = 'temperature',
    this.showAnomalies = true,
    this.loading = false,
    this.series,
    this.error,
    this.rawTooLarge = false,
    this.anomalies = const [],
    this.loadMs,
  });

  final AnalyticsPeriod period;
  final DateTime? customFrom;
  final DateTime? customTo;
  final String metric;
  final bool showAnomalies;
  final bool loading;
  final TelemetrySeries? series;
  final AppFailure? error;
  final bool rawTooLarge;

  /// Индексы аномальных точек в [series].points.
  final List<int> anomalies;

  /// Время от запроса до готовности данных, мс (требование «< 2 с»).
  final int? loadMs;

  AnalyticsState copyWith({
    AnalyticsPeriod? period,
    DateTime? Function()? customFrom,
    DateTime? Function()? customTo,
    String? metric,
    bool? showAnomalies,
    bool? loading,
    TelemetrySeries? Function()? series,
    AppFailure? Function()? error,
    bool? rawTooLarge,
    List<int>? anomalies,
    int? Function()? loadMs,
  }) =>
      AnalyticsState(
        period: period ?? this.period,
        customFrom: customFrom != null ? customFrom() : this.customFrom,
        customTo: customTo != null ? customTo() : this.customTo,
        metric: metric ?? this.metric,
        showAnomalies: showAnomalies ?? this.showAnomalies,
        loading: loading ?? this.loading,
        series: series != null ? series() : this.series,
        error: error != null ? error() : this.error,
        rawTooLarge: rawTooLarge ?? this.rawTooLarge,
        anomalies: anomalies ?? this.anomalies,
        loadMs: loadMs != null ? loadMs() : this.loadMs,
      );
}

/// Границы запроса для предустановленного периода.
///
/// Правая граница округляется ВВЕРХ до шага выравнивания (минута или ширина
/// бакета): повторное открытие экрана в пределах шага даёт тот же ключ кеша,
/// и запрос не уходит в сеть.
SeriesQuery buildQuery({
  required String deviceId,
  required String metric,
  required AnalyticsPeriod period,
  required DateTime now,
  DateTime? customFrom,
  DateTime? customTo,
  int maxPoints = BucketPolicy.defaultMaxPoints,
}) {
  if (period == AnalyticsPeriod.custom && customFrom != null && customTo != null) {
    return SeriesQuery(
      deviceId: deviceId,
      metric: metric,
      from: customFrom.toUtc(),
      to: customTo.toUtc(),
      maxPoints: maxPoints,
    );
  }
  final d = period == AnalyticsPeriod.custom ? AnalyticsPeriod.h24.duration : period.duration;
  final bucket = BucketPolicy.choose(d, maxPoints: maxPoints);
  final alignMs = (bucket.isRaw ? const Duration(minutes: 1) : bucket.width).inMilliseconds;
  final toMs = (now.toUtc().millisecondsSinceEpoch / alignMs).ceil() * alignMs;
  final to = DateTime.fromMillisecondsSinceEpoch(toMs, isUtc: true);
  return SeriesQuery(
    deviceId: deviceId,
    metric: metric,
    from: to.subtract(d),
    to: to,
    maxPoints: maxPoints,
  );
}

class AnalyticsController extends AutoDisposeFamilyNotifier<AnalyticsState, String> {
  int _generation = 0;

  @override
  AnalyticsState build(String deviceId) {
    Future.microtask(load);
    return const AnalyticsState(loading: true);
  }

  Future<void> load({bool forceRefresh = false}) async {
    final gen = ++_generation;
    final clock = ref.read(analyticsClockProvider);
    final s = state;
    state = s.copyWith(loading: true, error: () => null, rawTooLarge: false);
    final q = buildQuery(
      deviceId: arg,
      metric: s.metric,
      period: s.period,
      now: clock(),
      customFrom: s.customFrom,
      customTo: s.customTo,
    );
    final sw = Stopwatch()..start();
    try {
      final series =
          await ref.read(historyRepositoryProvider).getSeries(q, forceRefresh: forceRefresh);
      if (gen != _generation) return; // пользователь уже выбрал другой период
      state = state.copyWith(
        loading: false,
        series: () => series,
        anomalies: detectAnomalies(series.points),
        loadMs: () => sw.elapsedMilliseconds,
      );
    } on RawRangeTooLargeFailure {
      if (gen != _generation) return;
      state = state.copyWith(loading: false, rawTooLarge: true, series: () => null);
    } on Object catch (e) {
      if (gen != _generation) return;
      state = state.copyWith(loading: false, error: () => asFailure(e));
    }
  }

  void setPeriod(AnalyticsPeriod p) {
    if (p == AnalyticsPeriod.custom) return; // выбирается через setCustomRange
    state = state.copyWith(period: p);
    load();
  }

  void setCustomRange(DateTime from, DateTime to) {
    state = state.copyWith(
      period: AnalyticsPeriod.custom,
      customFrom: () => from,
      customTo: () => to,
    );
    load();
  }

  void setMetric(String m) {
    if (m == state.metric) return;
    state = state.copyWith(metric: m, series: () => null);
    load();
  }

  void toggleAnomalies(bool v) => state = state.copyWith(showAnomalies: v);

  Future<void> refresh() => load(forceRefresh: true);
}

final analyticsControllerProvider =
    NotifierProvider.autoDispose.family<AnalyticsController, AnalyticsState, String>(
  AnalyticsController.new,
);
