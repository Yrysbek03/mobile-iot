import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/di/providers.dart';
import '../../../../core/errors/app_failure.dart';
import '../../domain/entities/entities.dart';

enum HistoryPeriod {
  hour(Duration(hours: 1), '1 ч'),
  day(Duration(hours: 24), '24 ч'),
  week(Duration(days: 7), '7 дн');

  const HistoryPeriod(this.duration, this.label);
  final Duration duration;
  final String label;
}

class HistoryState {
  const HistoryState({
    this.items = const [],
    this.nextCursor,
    this.loadingFirst = false,
    this.loadingMore = false,
    this.error,
    this.moreError,
    this.period = HistoryPeriod.day,
    this.metric = 'temperature',
    this.to,
  });

  final List<TelemetryPoint> items;
  final String? nextCursor;
  final bool loadingFirst;
  final bool loadingMore;
  final AppFailure? error;
  final AppFailure? moreError;
  final HistoryPeriod period;
  final String metric;
  final DateTime? to;

  bool get hasMore => nextCursor != null;

  HistoryState copyWith({
    List<TelemetryPoint>? items,
    String? Function()? nextCursor,
    bool? loadingFirst,
    bool? loadingMore,
    AppFailure? Function()? error,
    AppFailure? Function()? moreError,
    HistoryPeriod? period,
    String? metric,
    DateTime? to,
  }) =>
      HistoryState(
        items: items ?? this.items,
        nextCursor: nextCursor != null ? nextCursor() : this.nextCursor,
        loadingFirst: loadingFirst ?? this.loadingFirst,
        loadingMore: loadingMore ?? this.loadingMore,
        error: error != null ? error() : this.error,
        moreError: moreError != null ? moreError() : this.moreError,
        period: period ?? this.period,
        metric: metric ?? this.metric,
        to: to ?? this.to,
      );
}

/// История телеметрии с keyset-пагинацией: следующая страница
/// запрашивается курсором (ts последней точки), а не offset —
/// новые точки, пришедшие во время прокрутки, не сдвигают страницы,
/// и запрос не деградирует на глубоких страницах.
class HistoryController extends AutoDisposeFamilyNotifier<HistoryState, String> {
  int _generation = 0;

  @override
  HistoryState build(String deviceId) {
    Future.microtask(loadFirst);
    return const HistoryState(loadingFirst: true);
  }

  TelemetryQuery _query(HistoryState s, {String? cursor}) {
    final to = s.to ?? DateTime.now().toUtc();
    return TelemetryQuery(
      deviceId: arg,
      metric: s.metric,
      from: to.subtract(s.period.duration),
      to: to,
      cursor: cursor,
      limit: 50,
    );
  }

  Future<void> loadFirst() async {
    final gen = ++_generation;
    state = HistoryState(
      loadingFirst: true,
      period: state.period,
      metric: state.metric,
      to: DateTime.now().toUtc(),
    );
    try {
      final page = await ref.read(deviceRepositoryProvider).getTelemetry(_query(state));
      if (gen != _generation) return;
      state = state.copyWith(
        items: page.items,
        nextCursor: () => page.nextCursor,
        loadingFirst: false,
        error: () => null,
      );
    } catch (e) {
      if (gen != _generation) return;
      state = state.copyWith(loadingFirst: false, error: () => asFailure(e));
    }
  }

  Future<void> loadMore() async {
    final s = state;
    if (s.loadingFirst || s.loadingMore || !s.hasMore) return;
    final gen = _generation;
    state = s.copyWith(loadingMore: true, moreError: () => null);
    try {
      final page = await ref
          .read(deviceRepositoryProvider)
          .getTelemetry(_query(state, cursor: s.nextCursor));
      if (gen != _generation) return;
      state = state.copyWith(
        items: [...state.items, ...page.items],
        nextCursor: () => page.nextCursor,
        loadingMore: false,
      );
    } catch (e) {
      if (gen != _generation) return;
      state = state.copyWith(loadingMore: false, moreError: () => asFailure(e));
    }
  }

  void setPeriod(HistoryPeriod p) {
    state = state.copyWith(period: p);
    loadFirst();
  }

  void setMetric(String m) {
    state = state.copyWith(metric: m);
    loadFirst();
  }
}

final historyControllerProvider =
    NotifierProvider.autoDispose.family<HistoryController, HistoryState, String>(
  HistoryController.new,
);
