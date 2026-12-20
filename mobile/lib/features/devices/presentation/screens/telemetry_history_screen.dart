import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/widgets/formatters.dart';
import '../../../../core/widgets/state_views.dart';
import '../controllers/devices_providers.dart';
import '../controllers/history_controller.dart';

class TelemetryHistoryScreen extends ConsumerStatefulWidget {
  const TelemetryHistoryScreen({super.key, required this.deviceId});
  final String deviceId;

  @override
  ConsumerState<TelemetryHistoryScreen> createState() => _TelemetryHistoryScreenState();
}

class _TelemetryHistoryScreenState extends ConsumerState<TelemetryHistoryScreen> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      // подгрузка следующей страницы за 400 px до конца
      if (_scroll.position.extentAfter < 400) {
        ref.read(historyControllerProvider(widget.deviceId).notifier).loadMore();
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(historyControllerProvider(widget.deviceId));
    final ctrl = ref.read(historyControllerProvider(widget.deviceId).notifier);
    final metrics = ref.watch(deviceByIdProvider(widget.deviceId)).valueOrNull?.readings.keys.toList() ??
        const <String>[];
    final metricOptions = {...metrics, s.metric}.toList();
    final t = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('История телеметрии')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedButton<HistoryPeriod>(
                  segments: [
                    for (final p in HistoryPeriod.values)
                      ButtonSegment(value: p, label: Text(p.label)),
                  ],
                  selected: {s.period},
                  onSelectionChanged: (v) => ctrl.setPeriod(v.first),
                ),
                DropdownButton<String>(
                  value: s.metric,
                  items: [
                    for (final m in metricOptions)
                      DropdownMenuItem(value: m, child: Text(metricLabel(m))),
                  ],
                  onChanged: (m) {
                    if (m != null) ctrl.setMetric(m);
                  },
                ),
              ],
            ),
          ),
          Expanded(
            child: Builder(builder: (context) {
              if (s.loadingFirst) return const Center(child: CircularProgressIndicator());
              if (s.error != null) {
                return ErrorView(error: s.error!, onRetry: ctrl.loadFirst);
              }
              if (s.items.isEmpty) {
                return const EmptyView(
                  icon: Icons.timeline,
                  title: 'Нет данных за период',
                  hint: 'Выберите другой период или метрику.',
                );
              }
              return RefreshIndicator(
                onRefresh: ctrl.loadFirst,
                child: ListView.builder(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  itemCount: s.items.length + 1,
                  itemBuilder: (context, i) {
                    if (i == s.items.length) {
                      if (s.loadingMore) {
                        return const Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(child: CircularProgressIndicator()),
                        );
                      }
                      if (s.moreError != null) {
                        return ListTile(
                          leading: Icon(Icons.error_outline, color: t.colorScheme.error),
                          title: Text(s.moreError!.userMessage),
                          trailing: TextButton(onPressed: ctrl.loadMore, child: const Text('Повторить')),
                        );
                      }
                      return Padding(
                        padding: const EdgeInsets.all(16),
                        child: Center(
                          child: Text(s.hasMore ? '' : 'Конец истории (${s.items.length} точек)',
                              style: t.textTheme.bodySmall),
                        ),
                      );
                    }
                    final p = s.items[i];
                    final local = p.ts.toLocal();
                    return ListTile(
                      dense: true,
                      title: Text(formatValue(p.value, unit: p.unit, digits: 2)),
                      subtitle: Text(
                          '${local.year}-${_pad(local.month)}-${_pad(local.day)} ${_pad(local.hour)}:${_pad(local.minute)}:${_pad(local.second)}'),
                    );
                  },
                ),
              );
            }),
          ),
        ],
      ),
    );
  }

  static String _pad(int v) => v.toString().padLeft(2, '0');
}
