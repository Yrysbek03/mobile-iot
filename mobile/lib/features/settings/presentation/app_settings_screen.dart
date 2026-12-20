import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/di/providers.dart';
import '../../auth/domain/auth_entities.dart';
import 'settings_controllers.dart';
import '../../sync/presentation/sync_providers.dart';

String roleLabel(UserRole r) => switch (r) {
      UserRole.owner => 'Владелец — полный доступ',
      UserRole.operator => 'Оператор — управление устройствами',
      UserRole.viewer => 'Наблюдатель — только просмотр',
      UserRole.unknown => 'Роль неизвестна',
    };

class AppSettingsScreen extends ConsumerWidget {
  const AppSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(themeModeProvider);
    final bio = ref.watch(biometricEnabledProvider);
    final user = ref.watch(currentUserProvider);
    final t = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Настройки')),
      body: ListView(
        children: [
          if (user != null)
            ListTile(
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(user.email),
              subtitle: Text(roleLabel(user.role)),
              trailing: IconButton(
                tooltip: 'Обновить роль с сервера',
                icon: const Icon(Icons.refresh),
                onPressed: () => ref.read(authControllerProvider.notifier).refreshUser(),
              ),
            ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text('Тема', style: t.textTheme.titleSmall),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SegmentedButton<ThemeMode>(
              segments: const [
                ButtonSegment(value: ThemeMode.system, label: Text('Система'), icon: Icon(Icons.brightness_auto)),
                ButtonSegment(value: ThemeMode.light, label: Text('Светлая'), icon: Icon(Icons.light_mode)),
                ButtonSegment(value: ThemeMode.dark, label: Text('Тёмная'), icon: Icon(Icons.dark_mode)),
              ],
              selected: {mode},
              onSelectionChanged: (s) => ref.read(themeModeProvider.notifier).set(s.first),
            ),
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            secondary: const Icon(Icons.fingerprint),
            title: const Text('Биометрическая блокировка'),
            subtitle: const Text('Запрашивать при возврате после 5 минут в фоне'),
            value: bio,
            onChanged: (v) => ref.read(biometricEnabledProvider.notifier).set(v),
          ),
          const Divider(),
          ListTile(
            key: const ValueKey('open-queue'),
            leading: const Icon(Icons.schedule_send),
            title: const Text('Очередь'),
            subtitle: Text(switch (ref.watch(outboxPendingCountProvider).valueOrNull ?? 0) {
              0 => 'Команды и настройки, сделанные без сети',
              final n => 'Ждут отправки: $n',
            }),
            onTap: () => context.go('/settings/queue'),
          ),
          ListTile(
            leading: const Icon(Icons.monitor_heart_outlined),
            title: const Text('Диагностика'),
            subtitle: const Text('Версия, соединения, задержки, синхронизация'),
            onTap: () => context.go('/settings/diagnostics'),
          ),
          ListTile(
            key: const ValueKey('open-ble'),
            leading: const Icon(Icons.bluetooth),
            title: const Text('Локальное подключение (BLE)'),
            subtitle: const Text('Работа с устройством напрямую, без интернета'),
            onTap: () => context.go('/settings/ble'),
          ),
          ListTile(
            key: const ValueKey('open-notifications'),
            leading: const Icon(Icons.notifications_outlined),
            title: const Text('Уведомления'),
            subtitle: const Text('Типы, тихие часы, состояние в настройках телефона'),
            onTap: () => context.go('/settings/notifications'),
          ),
          ListTile(
            leading: const Icon(Icons.devices),
            title: const Text('Активные сессии'),
            onTap: () => context.go('/settings/sessions'),
          ),
          const AboutListTile(
            icon: Icon(Icons.info_outline),
            applicationName: 'Mobile IoT',
            applicationLegalese: 'Курс Mobile IoT, лабораторные 1–10',
          ),
          const Divider(),
          ListTile(
            leading: Icon(Icons.logout, color: t.colorScheme.error),
            title: Text('Выйти', style: TextStyle(color: t.colorScheme.error)),
            onTap: () => ref.read(authControllerProvider.notifier).signOut(),
          ),
        ],
      ),
    );
  }
}
