import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/errors/app_failure.dart';
import '../../../core/widgets/state_views.dart';
import '../domain/app_alert.dart';
import 'notifications_providers.dart';

/// Lab 11, п. 9: история событий с фильтром по уровню и подтверждением.
class EventsScreen extends ConsumerWidget {
  const EventsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final filter = ref.watch(eventsLevelFilterProvider);
    final async = ref.watch(eventsProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('События'),
        actions: [
          IconButton(
            tooltip: 'Настройки уведомлений',
            icon: const Icon(Icons.notifications_outlined),
            onPressed: () => context.go('/settings/notifications'),
          ),
        ],
      ),
      body: Column(
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(
              children: [
                for (final l in [null, ...AlertLevel.values])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      key: ValueKey('level-${l?.name ?? 'all'}'),
                      label: Text(l?.label ?? 'Все'),
                      selected: filter == l,
                      onSelected: (_) => ref.read(eventsLevelFilterProvider.notifier).state = l,
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => ref.refresh(eventsProvider.future),
              child: switch (async) {
                AsyncData(:final value) => _List(result: value),
                AsyncError(:final error) => ErrorView(error: error, onRetry: () => ref.invalidate(eventsProvider)),
                _ => const Center(child: CircularProgressIndicator()),
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _List extends ConsumerWidget {
  const _List({required this.result});
  final EventsResult result;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (result.items.isEmpty) {
      return ListView(children: const [
        SizedBox(height: 120),
        Center(child: Text('Событий нет')),
      ]);
    }
    return ListView.separated(
      itemCount: result.items.length + (result.offline ? 1 : 0),
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        if (result.offline && i == 0) {
          return const OfflineBanner(message: 'Нет связи с сервером — показаны полученные уведомления.');
        }
        final a = result.items[i - (result.offline ? 1 : 0)];
        return _AlertTile(alert: a, canAck: !result.offline);
      },
    );
  }
}

class _AlertTile extends ConsumerStatefulWidget {
  const _AlertTile({required this.alert, required this.canAck});
  final AppAlert alert;
  final bool canAck;

  @override
  ConsumerState<_AlertTile> createState() => _AlertTileState();
}

class _AlertTileState extends ConsumerState<_AlertTile> {
  bool _busy = false;

  Future<void> _ack() async {
    setState(() => _busy = true);
    try {
      await ref.read(alertsApiProvider).ack(widget.alert.id);
      ref.invalidate(eventsProvider);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(asFailure(e).userMessage)));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.alert;
    final cs = Theme.of(context).colorScheme;
    final (icon, color) = switch (a.level) {
      AlertLevel.critical => (Icons.crisis_alert, cs.error),
      AlertLevel.warning => (Icons.warning_amber, Colors.orange),
      AlertLevel.info => (Icons.info_outline, cs.primary),
    };
    final t = TimeOfDay.fromDateTime(a.ts).format(context);
    final date = '${a.ts.day.toString().padLeft(2, '0')}.${a.ts.month.toString().padLeft(2, '0')}';
    return ListTile(
      key: ValueKey('alert-${a.id}'),
      leading: Icon(icon, color: color),
      title: Text(a.title, style: TextStyle(fontWeight: a.acked ? FontWeight.normal : FontWeight.w600)),
      subtitle: Text([
        a.body,
        '$date $t',
        if (a.count > 1) '×${a.count}',
        if (a.state == 'resolved') 'завершено',
        if (a.escalation > 0) 'эскалация ${a.escalation}',
      ].join(' · ')),
      isThreeLine: true,
      onTap: a.deviceId.isEmpty ? null : () => context.go(a.route),
      trailing: a.acked
          ? const Icon(Icons.done_all, color: Colors.green)
          : widget.canAck
              ? IconButton(
                  key: ValueKey('ack-${a.id}'),
                  tooltip: 'Подтвердить',
                  onPressed: _busy ? null : _ack,
                  icon: _busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.check_circle_outline),
                )
              : null,
    );
  }
}
