import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/errors/app_failure.dart';
import '../../../core/widgets/state_views.dart';
import '../data/notification_presenter.dart';
import '../data/push_service.dart';
import '../domain/app_alert.dart';
import 'notifications_providers.dart';

/// Состояние уведомлений на уровне ОС: пользователь мог выключить их все или
/// отдельный канал в системных настройках — приложение об этом не узнает,
/// если не спросит (п. 11).
final osNotificationStateProvider =
    FutureProvider.autoDispose((ref) => NotificationPresenter.osState());

class NotificationSettingsScreen extends ConsumerWidget {
  const NotificationSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = ref.watch(notificationPrefsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Уведомления')),
      body: switch (prefs) {
        AsyncData(:final value) => _Body(initial: value),
        AsyncError(:final error) => ErrorView(error: error, onRetry: () => ref.invalidate(notificationPrefsProvider)),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}

class _Body extends ConsumerStatefulWidget {
  const _Body({required this.initial});
  final NotificationPrefs initial;

  @override
  ConsumerState<_Body> createState() => _BodyState();
}

class _BodyState extends ConsumerState<_Body> with WidgetsBindingObserver {
  late NotificationPrefs _p = widget.initial;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Вернулись из системных настроек — перечитать состояние каналов.
  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) ref.invalidate(osNotificationStateProvider);
  }

  Future<void> _save(NotificationPrefs next) async {
    final prev = _p;
    setState(() {
      _p = next;
      _error = null;
    });
    try {
      await ref.read(alertsApiProvider).savePrefs(next);
    } catch (e) {
      if (mounted) {
        setState(() {
          _p = prev; // не врём, что сохранено
          _error = asFailure(e).userMessage;
        });
      }
    }
  }

  Future<void> _pickTime(bool start) async {
    final cur = (start ? _p.quietStart : _p.quietEnd) ?? (start ? '23:00' : '07:00');
    final parts = cur.split(':').map(int.parse).toList();
    final t = await showTimePicker(context: context, initialTime: TimeOfDay(hour: parts[0], minute: parts[1]));
    if (t == null) return;
    final v = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    await _save(start ? _p.copyWith(quietStart: () => v) : _p.copyWith(quietEnd: () => v));
  }

  @override
  Widget build(BuildContext context) {
    final os = ref.watch(osNotificationStateProvider).valueOrNull;
    final status = ref.watch(pushStatusProvider);
    final cs = Theme.of(context).colorScheme;
    return ListView(
      children: [
        if (status != PushStatus.ready)
          Card(
            key: const ValueKey('push-status'),
            margin: const EdgeInsets.all(12),
            color: cs.errorContainer,
            child: ListTile(
              leading: const Icon(Icons.notifications_off_outlined),
              title: Text(switch (status) {
                PushStatus.denied => 'Уведомления запрещены',
                PushStatus.unavailable => 'Push недоступен на этом устройстве',
                _ => 'Push ещё подключается…',
              }),
              subtitle: const Text('Об аварии вы узнаете, только открыв приложение.'),
            ),
          ),
        if (os != null && !os.appEnabled)
          const _OsWarning(
            key: ValueKey('os-all-off'),
            text: 'Уведомления приложения выключены в настройках телефона. '
                'Даже об аварии (протечка, дым) телефон не сообщит.',
          ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text('Типы уведомлений', style: TextStyle(fontWeight: FontWeight.w600)),
        ),
        for (final c in AlertChannel.values)
          _ChannelTile(
            channel: c,
            enabled: c == AlertChannel.criticalAlert || !_p.disabled.contains(c),
            osBlocked: os?.blocked.contains(c.id) ?? false,
            onChanged: c == AlertChannel.criticalAlert
                ? null
                : (v) => _save(_p.copyWith(disabled: v ? ({..._p.disabled}..remove(c)) : {..._p.disabled, c})),
          ),
        const Divider(),
        SwitchListTile(
          key: const ValueKey('quiet-switch'),
          title: const Text('Тихие часы'),
          subtitle: const Text('Ночью приходят только аварии; остальное — в «Событиях».'),
          value: _p.quietEnabled,
          onChanged: (v) => _save(v
              ? _p.copyWith(quietStart: () => '23:00', quietEnd: () => '07:00')
              : _p.copyWith(quietStart: () => null, quietEnd: () => null)),
        ),
        if (_p.quietEnabled)
          Row(
            children: [
              const SizedBox(width: 16),
              OutlinedButton(onPressed: () => _pickTime(true), child: Text('с ${_p.quietStart}')),
              const SizedBox(width: 8),
              OutlinedButton(onPressed: () => _pickTime(false), child: Text('до ${_p.quietEnd}')),
            ],
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        const SizedBox(height: 24),
      ],
    );
  }
}

class _ChannelTile extends StatelessWidget {
  const _ChannelTile({required this.channel, required this.enabled, required this.osBlocked, this.onChanged});
  final AlertChannel channel;
  final bool enabled;
  final bool osBlocked;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        SwitchListTile(
          key: ValueKey('channel-${channel.id}'),
          title: Text(channel.title),
          subtitle: Text(channel == AlertChannel.criticalAlert
              ? '${channel.description}.'
              : channel.description),
          value: enabled,
          onChanged: onChanged,
        ),
        if (osBlocked)
          _OsWarning(
            key: ValueKey('os-blocked-${channel.id}'),
            text: 'Канал «${channel.title}» выключен в настройках телефона — '
                'эти уведомления не появятся, даже если включены здесь.',
          ),
      ],
    );
  }
}

class _OsWarning extends StatelessWidget {
  const _OsWarning({super.key, required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        color: Theme.of(context).colorScheme.errorContainer,
        child: ListTile(
          leading: const Icon(Icons.warning_amber),
          title: Text(text),
          trailing: const TextButton(onPressed: openAppSettings, child: Text('Открыть')),
        ),
      );
}
