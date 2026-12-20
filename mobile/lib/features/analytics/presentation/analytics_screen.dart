import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/widgets/formatters.dart';
import '../../../core/widgets/state_views.dart';
import '../../devices/presentation/controllers/devices_providers.dart';
import '../domain/csv_export.dart';
import '../domain/series.dart';
import '../domain/series_math.dart';
import 'analytics_controller.dart';
import 'series_chart.dart';

/// Как поделиться файлом — подменяется в тестах.
final csvSharerProvider = Provider<Future<void> Function(String name, String csv)>(
  (_) => (name, csv) async {
    final dir = await getTemporaryDirectory();
    final file = File(p.join(dir.path, name));
    await file.writeAsString(csv, flush: true);
    await SharePlus.instance.share(
      ShareParams(files: [XFile(file.path, mimeType: 'text/csv', name: name)], subject: name),
    );
  },
);

/// Экран аналитики (Lab 9): период, метрика, график, статистика, аномалии,
/// экспорт CSV, индикатор источника данных.
class AnalyticsScreen extends ConsumerStatefulWidget {
  const AnalyticsScreen({super.key, required this.deviceId});
  final String deviceId;

  @override
  ConsumerState<AnalyticsScreen> createState() => _AnalyticsScreenState();
}

class _AnalyticsScreenState extends ConsumerState<AnalyticsScreen> {
  final NiceAxis _axis = NiceAxis();
  String? _axisKey;

  Future<void> _pickRange(AnalyticsState s) async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: now.subtract(const Duration(days: 730)),
      lastDate: now,
      initialDateRange: s.customFrom != null && s.customTo != null
          ? DateTimeRange(start: s.customFrom!.toLocal(), end: s.customTo!.toLocal())
          : DateTimeRange(start: now.subtract(const Duration(days: 3)), end: now),
      helpText: 'Период графика',
      saveText: 'Показать',
    );
    if (picked == null) return;
    // даты выбираются в локальном поясе: с 00:00 первого дня по конец последнего
    final from = DateTime(picked.start.year, picked.start.month, picked.start.day);
    var to = DateTime(picked.end.year, picked.end.month, picked.end.day)
        .add(const Duration(days: 1));
    if (to.isAfter(now)) to = now;
    ref.read(analyticsControllerProvider(widget.deviceId).notifier).setCustomRange(from, to);
  }

  Future<void> _export(TelemetrySeries series) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(csvSharerProvider)(CsvExport.fileName(series), CsvExport.build(series));
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Не удалось экспортировать: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.deviceId;
    final s = ref.watch(analyticsControllerProvider(id));
    final ctrl = ref.read(analyticsControllerProvider(id).notifier);
    final device = ref.watch(deviceByIdProvider(id)).valueOrNull;
    final settings = ref.watch(deviceSettingsProvider(id)).valueOrNull;
    final metrics = <String>{...?device?.readings.keys, s.metric}.toList();
    final t = Theme.of(context);
    final series = s.series;

    // ось сбрасывается только при смене метрики; при смене периода работает гистерезис
    if (_axisKey != s.metric) {
      _axisKey = s.metric;
      _axis.reset();
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(device == null ? 'Аналитика' : 'Аналитика · ${device.name}',
            overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            key: const ValueKey('export-csv'),
            tooltip: 'Экспорт CSV',
            icon: const Icon(Icons.ios_share),
            onPressed: series == null || series.points.isEmpty ? null : () => _export(series),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: ctrl.refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final period in AnalyticsPeriod.values)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        key: ValueKey('period-${period.name}'),
                        label: Text(period == AnalyticsPeriod.custom && s.customFrom != null
                            ? _rangeLabel(s.customFrom!, s.customTo!)
                            : period.label),
                        avatar: period == AnalyticsPeriod.custom
                            ? const Icon(Icons.date_range, size: 16)
                            : null,
                        selected: s.period == period,
                        onSelected: (_) => period == AnalyticsPeriod.custom
                            ? _pickRange(s)
                            : ctrl.setPeriod(period),
                      ),
                    ),
                ],
              ),
            ),
            if (metrics.length > 1) ...[
              const SizedBox(height: 8),
              SizedBox(
                height: 40,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (final m in metrics)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: FilterChip(
                          key: ValueKey('metric-$m'),
                          label: Text(metricLabel(m)),
                          selected: s.metric == m,
                          showCheckmark: false,
                          onSelected: (_) => ctrl.setMetric(m),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 8),
            if (series != null) _SourceLine(series: series, loading: s.loading, loadMs: s.loadMs),
            const SizedBox(height: 8),
            if (s.error != null && series == null)
              SizedBox(height: 300, child: ErrorView(error: s.error!, onRetry: ctrl.load))
            else if (s.rawTooLarge)
              const SizedBox(
                height: 300,
                child: EmptyView(
                  icon: Icons.compress,
                  title: 'Слишком длинный период для сырых данных',
                  hint: 'Сервер отдаёт сырые точки не более чем за 6 часов. '
                      'Выберите период короче — или используйте агрегаты.',
                ),
              )
            else if (series == null)
              const SizedBox(height: 300, child: Center(child: CircularProgressIndicator()))
            else if (series.points.isEmpty)
              const SizedBox(
                height: 300,
                child: EmptyView(
                  icon: Icons.timeline,
                  title: 'За этот период данных нет',
                  hint: 'Устройство не присылало измерений. Выберите другой период.',
                ),
              )
            else ...[
              if (s.error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: OfflineBanner(message: 'Не удалось обновить: ${s.error!.userMessage}'),
                ),
              Opacity(
                opacity: s.loading ? 0.5 : 1,
                child: SeriesChart(
                  key: const ValueKey('series-chart'),
                  series: series,
                  axis: _axis,
                  lowThreshold: s.metric == _thresholdMetric(device?.readings.keys)
                      ? settings?.lowThreshold
                      : null,
                  highThreshold: s.metric == _thresholdMetric(device?.readings.keys)
                      ? settings?.highThreshold
                      : null,
                  anomalies: s.anomalies,
                  showAnomalies: s.showAnomalies,
                ),
              ),
              const SizedBox(height: 4),
              _Legend(
                series: series,
                anomalies: s.showAnomalies ? s.anomalies.length : null,
                hasThresholds: settings?.lowThreshold != null || settings?.highThreshold != null,
              ),
              SwitchListTile(
                key: const ValueKey('toggle-anomalies'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('Показать аномалии'),
                subtitle: Text(
                  s.anomalies.isEmpty
                      ? 'Резких отклонений от обычного уровня не найдено'
                      : 'Найдено: ${s.anomalies.length} (отклонение больше 4σ от скользящего среднего)',
                ),
                value: s.showAnomalies,
                onChanged: ctrl.toggleAnomalies,
              ),
              const SizedBox(height: 8),
              _StatsCard(series: series),
            ],
            if (settings?.lowThreshold == null && settings?.highThreshold == null && series != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  'Пороги не заданы. Их можно указать в настройках устройства — '
                  'тогда они появятся на графике.',
                  style: t.textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Пороги в конфигурации устройства относятся к его основной метрике
  /// (первой в списке показаний), а не ко всем сразу.
  static String? _thresholdMetric(Iterable<String>? metrics) =>
      metrics == null || metrics.isEmpty ? 'temperature' : metrics.first;

  static String _rangeLabel(DateTime from, DateTime to) {
    String d(DateTime x) {
      final l = x.toLocal();
      return '${l.day.toString().padLeft(2, '0')}.${l.month.toString().padLeft(2, '0')}';
    }

    return '${d(from)} – ${d(to.subtract(const Duration(seconds: 1)))}';
  }
}

/// «Загружено с сервера» / «Из кеша (обновлено 3 мин назад)» + бакет.
class _SourceLine extends StatelessWidget {
  const _SourceLine({required this.series, required this.loading, this.loadMs});
  final TelemetrySeries series;
  final bool loading;
  final int? loadMs;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final age = formatAge(series.fetchedAt, DateTime.now());
    final (icon, color, text) = switch (series.origin) {
      SeriesOrigin.network => (Icons.cloud_done_outlined, t.colorScheme.primary, 'Загружено с сервера'),
      SeriesOrigin.cache => (Icons.inventory_2_outlined, t.colorScheme.outline, 'Из кеша (обновлено $age)'),
      SeriesOrigin.staleCache => (
          Icons.cloud_off,
          t.colorScheme.error,
          'Нет связи — данные из кеша (обновлено $age)'
        ),
    };
    final step = series.bucket.isRaw ? 'без агрегации' : 'шаг ${series.bucket.label}';
    return Row(
      children: [
        if (loading)
          const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
        else
          Icon(icon, size: 16, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            '$text · $step · ${series.points.length} точек'
            '${series.payloadBytes == null ? '' : ' · ${(series.payloadBytes! / 1024).toStringAsFixed(1)} КБ'}'
            '${loadMs == null ? '' : ' · $loadMs мс'}',
            key: const ValueKey('series-source'),
            style: t.textTheme.bodySmall?.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

class _Legend extends StatelessWidget {
  const _Legend({required this.series, this.anomalies, required this.hasThresholds});
  final TelemetrySeries series;
  final int? anomalies;
  final bool hasThresholds;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    Widget item(Widget mark, String text) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [mark, const SizedBox(width: 6), Text(text, style: t.textTheme.labelSmall)],
        );
    return Wrap(
      spacing: 14,
      runSpacing: 4,
      children: [
        item(Container(width: 16, height: 2, color: cs.primary),
            series.bucket.isRaw ? 'значение' : 'среднее'),
        if (!series.bucket.isRaw)
          item(Container(width: 16, height: 10, color: cs.primary.withValues(alpha: 0.16)),
              'мин–макс за шаг'),
        if (hasThresholds) item(Container(width: 16, height: 2, color: cs.error), 'порог'),
        if (anomalies != null && anomalies! > 0)
          item(Icon(Icons.close, size: 12, color: cs.tertiary), 'аномалия'),
        item(const Text('╌ ╌', style: TextStyle(fontSize: 10)), 'разрыв = данных не было'),
      ],
    );
  }
}

class _StatsCard extends StatelessWidget {
  const _StatsCard({required this.series});
  final TelemetrySeries series;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final st = series.stats;
    final unit = series.unit;
    final missing = (st.missingRatio * 100);
    Widget tile(String k, String v, {Color? color, Key? key}) => SizedBox(
          width: 104,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(k, style: t.textTheme.labelSmall),
              Text(v,
                  key: key,
                  style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700, color: color)),
            ],
          ),
        );
    return Card(
      elevation: 0,
      color: t.colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Статистика за период', style: t.textTheme.titleSmall),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                tile('Минимум', formatValue(st.min, unit: unit, digits: 2), key: const ValueKey('stat-min')),
                tile('Максимум', formatValue(st.max, unit: unit, digits: 2), key: const ValueKey('stat-max')),
                tile('Среднее', formatValue(st.avg, unit: unit, digits: 2), key: const ValueKey('stat-avg')),
                tile(st.p95Approximate ? 'p95 (≈)' : 'p95', formatValue(st.p95, unit: unit, digits: 2),
                    key: const ValueKey('stat-p95')),
                tile('Измерений', '${st.count}', key: const ValueKey('stat-count')),
                tile(
                  'Пропуски',
                  '${missing.toStringAsFixed(missing < 10 ? 1 : 0)} %',
                  color: missing >= 5 ? t.colorScheme.error : null,
                  key: const ValueKey('stat-missing'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Ожидалось ${st.expected} измерений при интервале '
              '${series.intervalSec.toStringAsFixed(series.intervalSec < 10 ? 1 : 0)} с.'
              '${st.p95Approximate ? ' p95 оценён по средним за шаг.' : ''}',
              style: t.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
