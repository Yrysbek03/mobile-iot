import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/di/providers.dart';
import '../../../core/widgets/formatters.dart';
import '../data/network_monitor.dart';
import '../domain/conflicts.dart';
import '../domain/outbox.dart';
import 'sync_providers.dart';

/// Lab 12, п. 8: постоянный баннер, пока нет связи с сервером.
/// «Нет соединения — показаны сохранённые данные (обновлено 5 мин назад)».
class NetworkBanner extends ConsumerWidget {
  const NetworkBanner({super.key});

  static String text(NetworkState s, DateTime? lastSync, DateTime now) =>
      '${s.banner} — показаны сохранённые данные '
      '(${lastSync == null ? 'ещё не синхронизировано' : 'обновлено ${formatAge(lastSync, now)}'})';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final net = ref.watch(networkStateProvider).valueOrNull ?? NetworkState.unknown;
    if (net == NetworkState.online || net == NetworkState.unknown) return const SizedBox.shrink();
    ref.watch(clockTickProvider);
    final last = ref.watch(lastSyncProvider).valueOrNull;
    final pending = ref.watch(outboxPendingCountProvider).valueOrNull ?? 0;
    final cs = Theme.of(context).colorScheme;
    // Без явного контейнера баннер не попадал в дерево доступности Android
    // (uiautomator/TalkBack его не видели — найдено на эмуляторе). liveRegion:
    // TalkBack сам произнесёт «Нет соединения…» при пропаже сети.
    return Semantics(
      container: true,
      liveRegion: true,
      child: Material(
        key: ValueKey('net-banner-${net.name}'),
        color: net == NetworkState.captivePortal ? cs.errorContainer : cs.tertiaryContainer,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
            child: Row(
              children: [
                Icon(switch (net) {
                  NetworkState.captivePortal => Icons.wifi_lock,
                  NetworkState.serverUnreachable => Icons.cloud_off,
                  _ => Icons.wifi_off,
                }, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    text(net, last, DateTime.now()),
                    key: const ValueKey('net-banner-text'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                if (pending > 0)
                  TextButton(
                    key: const ValueKey('net-banner-queue'),
                    onPressed: () => context.go('/settings/queue'),
                    child: Text('Очередь: $pending'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Сколько показывать завершённый статус на карточке.
const _showDone = Duration(seconds: 10);
const _showProblem = Duration(minutes: 30);

/// Показывать ли запись очереди на карточке (п. 9).
bool outboxVisible(OutboxEntry? e, DateTime now) {
  if (e == null) return false;
  final age = now.toUtc().difference(e.updatedAt.toUtc());
  return switch (e.status) {
    OutboxStatus.queued || OutboxStatus.sending || OutboxStatus.sent || OutboxStatus.conflict => true,
    OutboxStatus.confirmed => age < _showDone,
    OutboxStatus.failed || OutboxStatus.expired => age < _showProblem,
    OutboxStatus.cancelled => false,
  };
}

IconData outboxIcon(OutboxStatus s) => switch (s) {
  OutboxStatus.queued => Icons.schedule_send,
  OutboxStatus.sending => Icons.upload,
  OutboxStatus.sent => Icons.hourglass_top,
  OutboxStatus.confirmed => Icons.check_circle,
  OutboxStatus.failed => Icons.error_outline,
  OutboxStatus.expired => Icons.timer_off,
  OutboxStatus.conflict => Icons.call_split,
  OutboxStatus.cancelled => Icons.block,
};

Color outboxColor(BuildContext context, OutboxStatus s) {
  final cs = Theme.of(context).colorScheme;
  return switch (s) {
    OutboxStatus.confirmed => Colors.green.shade700,
    OutboxStatus.failed || OutboxStatus.expired || OutboxStatus.conflict => cs.error,
    _ => cs.onSurfaceVariant,
  };
}

/// Что за запись: «Выключить», «Настройки: интервал»…
String outboxTitle(OutboxEntry e) {
  if (e.kind == OutboxKind.config) {
    final keys = [
      ...(e.payload['changes'] as Map? ?? const {}).keys,
      ...(e.payload['clear'] as List? ?? const []),
      if (e.payload['name'] != null) 'name',
    ];
    return 'Настройки: ${keys.map((k) => configFieldLabel('$k')).join(', ')}';
  }
  final p = e.payload['params'] as Map? ?? const {};
  return switch (e.type) {
    'relay' => p['on'] == true ? 'Включить' : 'Выключить',
    'identify' => 'Помигать',
    'reboot' => 'Перезагрузить',
    _ => e.type,
  };
}

String configFieldLabel(String k) => switch (k) {
  'telemetry_interval' => 'интервал',
  'threshold_low' => 'нижний порог',
  'threshold_high' => 'верхний порог',
  'name' => 'имя',
  'room' => 'помещение',
  _ => k,
};

/// Статус последней записи очереди устройства (карточка — compact, деталь — с кнопками).
class OutboxStatusLine extends ConsumerWidget {
  const OutboxStatusLine({super.key, required this.deviceId, this.compact = false});
  final String deviceId;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(clockTickProvider);
    final e = ref.watch(latestOutboxProvider(deviceId)).valueOrNull;
    if (!outboxVisible(e, DateTime.now())) return const SizedBox.shrink();
    return OutboxEntryStatus(entry: e!, compact: compact);
  }
}

class OutboxEntryStatus extends ConsumerWidget {
  const OutboxEntryStatus({super.key, required this.entry, this.compact = false});
  final OutboxEntry entry;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final e = entry;
    final color = outboxColor(context, e.status);
    final style = (compact ? Theme.of(context).textTheme.labelSmall : Theme.of(context).textTheme.bodySmall)?.copyWith(
      color: color,
    );
    final label = Text(
      compact ? e.statusText : '${outboxTitle(e)}: ${e.statusText}',
      key: ValueKey('outbox-status-${e.deviceId}-${e.status.name}'),
      maxLines: compact ? 1 : 3,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    final icon = Icon(outboxIcon(e.status), size: compact ? 14 : 18, color: color);
    if (compact) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Row(
          children: [
            icon,
            const SizedBox(width: 4),
            Expanded(child: label),
          ],
        ),
      );
    }
    return Row(
      children: [
        icon,
        const SizedBox(width: 8),
        Expanded(child: label),
        ...outboxActions(context, ref, e),
      ],
    );
  }
}

/// Кнопки записи: отменить (queued/conflict), повторить (expired/failed команда).
List<Widget> outboxActions(BuildContext context, WidgetRef ref, OutboxEntry e) {
  final engine = ref.read(syncEngineProvider);
  return [
    if (e.status == OutboxStatus.queued)
      TextButton(
        key: ValueKey('outbox-cancel-${e.id}'),
        onPressed: () => unawaited(engine.cancel(e.id)),
        child: const Text('Отменить'),
      ),
    if (e.kind == OutboxKind.command && (e.status == OutboxStatus.expired || e.status == OutboxStatus.failed))
      TextButton(
        key: ValueKey('outbox-retry-${e.id}'),
        onPressed: () => unawaited(engine.retry(e.id)),
        child: const Text('Повторить'),
      ),
    if (e.status == OutboxStatus.conflict)
      TextButton(
        key: ValueKey('outbox-resolve-${e.id}'),
        onPressed: () => context.go('/devices/${e.deviceId}/settings'),
        child: const Text('Решить'),
      ),
  ];
}

/// Lab 12, п. 10: конфликт конфигурации — выбор пользователя.
class ConfigConflictCard extends StatelessWidget {
  const ConfigConflictCard({super.key, required this.conflict, required this.onKeepMine, required this.onAcceptServer});

  final ConfigConflict conflict;
  final VoidCallback onKeepMine;
  final VoidCallback onAcceptServer;

  static String show(Object? v) => v == null ? 'не задано' : '$v';

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('config-conflict'),
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.call_split, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Настройку изменили на сервере, пока вы были без сети',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final f in conflict.fields)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '${configFieldLabel(f)}: ваше ${show(conflict.mine[f])} / на сервере ${show(conflict.server[f])}',
                  key: ValueKey('conflict-field-$f'),
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  key: const ValueKey('conflict-keep-mine'),
                  onPressed: onKeepMine,
                  child: const Text('Оставить моё'),
                ),
                OutlinedButton(
                  key: const ValueKey('conflict-accept-server'),
                  onPressed: onAcceptServer,
                  child: const Text('Принять с сервера'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
