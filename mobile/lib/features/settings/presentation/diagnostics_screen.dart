import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../../../core/metrics/latency_recorder.dart';
import '../../../core/widgets/connection_indicator.dart';
import '../../../core/widgets/formatters.dart';
import '../../devices/data/repositories_impl/mock_device_repository.dart';
import '../../devices/domain/repositories/realtime_source.dart';
import '../../devices/presentation/controllers/devices_providers.dart';

final packageInfoProvider = FutureProvider((_) => PackageInfo.fromPlatform());

/// Экран диагностики: версия, соединения, синхронизация, задержки,
/// трафик (для экспериментов Lab 6/7) и «Скопировать диагностику».
class DiagnosticsScreen extends ConsumerStatefulWidget {
  const DiagnosticsScreen({super.key});

  @override
  ConsumerState<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends ConsumerState<DiagnosticsScreen> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // экран живой: обновляем счётчики раз в секунду
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  String _lat(LatencyRecorder r) =>
      r.count == 0 ? noData : 'p50 ${r.p50} мс · p95 ${r.p95} мс · n=${r.count}';

  Map<String, String> _collect() {
    final info = ref.read(packageInfoProvider).valueOrNull;
    final src = ref.read(realtimeSourceProvider);
    final status = ref.read(connectionStatusProvider).valueOrNull ?? ConnectionStatus.disconnected;
    final snap = ref.read(devicesProvider).valueOrNull;
    final stats = src?.stats;
    final user = ref.read(currentUserProvider);
    final breaker = Env.useMock ? null : ref.read(circuitBreakerProvider);
    final etag = Env.useMock ? null : ref.read(deviceRemoteProvider).etagStats;
    return {
      'Версия': info == null ? noData : '${info.version}+${info.buildNumber}',
      'Пакет': info?.packageName ?? noData,
      'Режим': Env.useMock ? 'MOCK' : 'REST + ${Env.realtime.toUpperCase()}',
      'API': '${Env.apiBaseUrl}${Env.apiPrefix}',
      'Пользователь': user == null ? noData : '${user.email} (${user.role.name})',
      'Live-соединение': status.name,
      'Последняя ошибка': src?.lastError ?? noData,
      'Последняя синхронизация': snap?.syncedAt?.toLocal().toString() ?? noData,
      'Данные из кеша': '${snap?.fromCache ?? false}',
      'Сообщений получено': '${stats?.messagesReceived ?? 0}',
      'Байт получено': '${stats?.bytesReceived ?? 0}',
      'Переподключений': '${stats?.reconnects ?? 0}',
      'Дублей отброшено': '${stats?.duplicatesDropped ?? 0}',
      'Последнее сообщение': stats?.lastMessageAt?.toLocal().toString() ?? noData,
      'Latency backend→UI': _lat(ref.read(transportLatencyProvider)),
      'Latency device→UI': _lat(ref.read(e2eLatencyProvider)),
      'Команда→ack': _lat(ref.read(commandLatencyProvider)),
      if (breaker != null) 'Circuit breaker': '${breaker.state.name} (ошибок подряд: ${breaker.consecutiveFailures})',
      if (etag != null)
        'ETag': 'запросов ${etag.requests}, 304: ${etag.notModified}, '
            'получено ${etag.bytesReceived} Б, сэкономлено ~${etag.bytesSavedEstimate} Б',
    };
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(packageInfoProvider);
    final status = ref.watch(connectionStatusProvider).valueOrNull ?? ConnectionStatus.disconnected;
    final data = _collect();
    final t = Theme.of(context);
    final e2e = ref.watch(e2eLatencyProvider);
    final (icon, color, text) = ConnectionIndicator.describe(context, status);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Диагностика'),
        actions: [
          IconButton(
            tooltip: 'Скопировать диагностику',
            icon: const Icon(Icons.copy_all),
            onPressed: () async {
              final txt = data.entries.map((e) => '${e.key}: ${e.value}').join('\n');
              await Clipboard.setData(ClipboardData(text: txt));
              if (context.mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('Диагностика скопирована')));
              }
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          ListTile(
            leading: Icon(icon, color: color),
            title: Text(text),
            subtitle: Text('Состояние: ${status.name}'),
          ),
          for (final e in data.entries)
            ListTile(
              dense: true,
              title: Text(e.key, style: t.textTheme.labelMedium),
              subtitle: SelectableText(e.value, style: t.textTheme.bodyMedium),
            ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text('Гистограмма latency device→UI (корзины по 50 мс)',
                style: t.textTheme.titleSmall),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: LatencyHistogram(recorder: e2e),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              OutlinedButton(
                onPressed: () {
                  ref.read(transportLatencyProvider).clear();
                  ref.read(e2eLatencyProvider).clear();
                  ref.read(commandLatencyProvider).clear();
                  ref.read(realtimeSourceProvider)?.stats.reset();
                  setState(() {});
                },
                child: const Text('Сбросить счётчики'),
              ),
            ],
          ),
          if (Env.useMock) ...[
            const Divider(),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text('Демо состояний (мок)', style: t.textTheme.titleSmall),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final m in MockFailMode.values)
                    ChoiceChip(
                      label: Text(m.name),
                      selected: ref.watch(mockFailModeProvider) == m,
                      onSelected: (_) {
                        ref.read(mockFailModeProvider.notifier).state = m;
                        final repo = ref.read(mockDeviceRepositoryProvider)..failMode = m;
                        repo.refresh().catchError((_) {});
                      },
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class LatencyHistogram extends StatelessWidget {
  const LatencyHistogram({super.key, required this.recorder, this.bucketMs = 50, this.buckets = 10});
  final LatencyRecorder recorder;
  final int bucketMs;
  final int buckets;

  @override
  Widget build(BuildContext context) {
    final h = recorder.histogram(bucketMs: bucketMs, buckets: buckets);
    final maxV = h.fold<int>(1, (a, b) => b > a ? b : a);
    final t = Theme.of(context);
    if (recorder.count == 0) {
      return Text('Нет замеров ($noData)', style: t.textTheme.bodySmall);
    }
    return SizedBox(
      height: 140,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < h.length; i++)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text('${h[i]}', style: t.textTheme.labelSmall),
                    const SizedBox(height: 2),
                    Container(
                      height: 90 * h[i] / maxV,
                      color: t.colorScheme.primary,
                    ),
                    const SizedBox(height: 2),
                    FittedBox(
                      child: Text(i == h.length - 1 ? '≥${i * bucketMs}' : '${i * bucketMs}',
                          style: t.textTheme.labelSmall),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
