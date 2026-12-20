import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/di/providers.dart';
import '../../../core/widgets/formatters.dart';
import '../../../core/widgets/state_views.dart';
import '../domain/outbox.dart';
import 'sync_providers.dart';
import 'sync_widgets.dart';

/// Lab 12, п. 8: экран «Очередь» — что ждёт отправки, что ушло, что просрочено.
/// Отмена (пока не отправлено), «Повторить» (просрочено/ошибка), «Решить» (конфликт).
class QueueScreen extends ConsumerWidget {
  const QueueScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(outboxQueueProvider);
    ref.watch(clockTickProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Очередь'),
        actions: [
          IconButton(
            key: const ValueKey('queue-sync'),
            tooltip: 'Синхронизировать сейчас',
            icon: const Icon(Icons.sync),
            onPressed: () => unawaited(ref.read(syncEngineProvider).sync(reason: 'queue', now: true)),
          ),
        ],
      ),
      body: switch (async) {
        AsyncData(:final value) when value.isEmpty => const EmptyView(
            key: ValueKey('queue-empty'),
            icon: Icons.done_all,
            title: 'Очередь пуста',
            hint: 'Команды и настройки, сделанные без сети, появятся здесь и уйдут автоматически.',
          ),
        AsyncData(:final value) => ListView.separated(
            key: const ValueKey('queue-list'),
            itemCount: value.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) => _QueueTile(entry: value[i]),
          ),
        AsyncError(:final error) => ErrorView(error: error),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}

class _QueueTile extends ConsumerWidget {
  const _QueueTile({required this.entry});
  final OutboxEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final e = entry;
    final now = DateTime.now();
    final color = outboxColor(context, e.status);
    final details = [
      'создано ${formatAge(e.createdAt, now)}',
      if (e.expiresAt != null && e.status.isPending)
        now.isBefore(e.expiresAt!) ? 'истекает через ${e.expiresAt!.difference(now).inSeconds} с' : 'срок истёк',
      if (e.attempts > 0) 'попыток: ${e.attempts}',
      // ошибка последней попытки важна, пока запись не завершилась успешно
      if (e.lastError != null && e.status != OutboxStatus.failed && e.status != OutboxStatus.confirmed &&
          e.status != OutboxStatus.cancelled)
        e.lastError!,
    ].join(' · ');
    return ListTile(
      key: ValueKey('queue-${e.id}'),
      leading: Icon(outboxIcon(e.status), color: color),
      title: Text('${e.deviceId} · ${outboxTitle(e)}'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(e.statusText, style: TextStyle(color: color)),
          Text(details, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
      isThreeLine: true,
      trailing: Column(
        mainAxisSize: MainAxisSize.min,
        children: outboxActions(context, ref, e),
      ),
    );
  }
}
