import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/di/providers.dart';
import '../../../core/widgets/formatters.dart';
import '../../../core/widgets/state_views.dart';
import '../domain/auth_entities.dart';

final sessionsProvider = FutureProvider.autoDispose<List<SessionInfo>>(
  (ref) => ref.watch(authRepositoryProvider).sessions(),
);

class SessionsScreen extends ConsumerWidget {
  const SessionsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(sessionsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Активные сессии')),
      body: async.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => ErrorView(error: e, onRetry: () => ref.invalidate(sessionsProvider)),
        data: (list) => ListView(
          children: [
            for (final s in list)
              ListTile(
                leading: Icon(s.current ? Icons.smartphone : Icons.devices_other),
                title: Text(s.device ?? 'Неизвестное устройство'),
                subtitle: Text([
                  if (s.ip != null) s.ip!,
                  'активность: ${formatAge(s.lastUsedAt, DateTime.now())}',
                ].join(' · ')),
                trailing: s.current ? const Chip(label: Text('Это устройство')) : null,
              ),
            const Divider(),
            Padding(
              padding: const EdgeInsets.all(16),
              child: FilledButton.tonalIcon(
                icon: const Icon(Icons.logout),
                label: const Text('Выйти на всех устройствах'),
                onPressed: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (c) => AlertDialog(
                      title: const Text('Выйти везде?'),
                      content: const Text('Все сессии, включая эту, будут завершены.'),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
                        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Выйти')),
                      ],
                    ),
                  );
                  if (ok == true) {
                    await ref.read(authControllerProvider.notifier).signOut(allDevices: true);
                  }
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
