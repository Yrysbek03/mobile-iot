import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/devices/domain/repositories/realtime_source.dart';
import '../di/providers.dart';

/// Индикатор live-соединения в AppBar: иконка + tooltip (5+1 состояний).
class ConnectionIndicator extends ConsumerWidget {
  const ConnectionIndicator({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(connectionStatusProvider).valueOrNull ??
        ConnectionStatus.disconnected;
    final source = ref.watch(realtimeSourceProvider);
    final (icon, color, text) = describe(context, status);
    final err = source?.lastError;
    return Tooltip(
      message: err == null ? text : '$text\n$err',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Semantics(
          label: 'Соединение: $text',
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 250),
            child: status == ConnectionStatus.connecting ||
                    status == ConnectionStatus.catchingUp
                ? SizedBox(
                    key: ValueKey(status),
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: color),
                  )
                : Icon(icon, key: ValueKey(status), color: color),
          ),
        ),
      ),
    );
  }

  static (IconData, Color, String) describe(
      BuildContext context, ConnectionStatus s) {
    final c = Theme.of(context).colorScheme;
    return switch (s) {
      ConnectionStatus.connected => (Icons.cloud_done, Colors.green, 'Онлайн: данные в реальном времени'),
      ConnectionStatus.connecting => (Icons.cloud_sync, c.primary, 'Подключение…'),
      ConnectionStatus.catchingUp => (Icons.cloud_download, c.primary, 'Догружаем пропущенные данные…'),
      ConnectionStatus.backoff => (Icons.cloud_queue, Colors.orange, 'Нет связи, повторная попытка…'),
      ConnectionStatus.polling => (Icons.sync_problem, Colors.orange, 'Live недоступен: обновление раз в 30 с'),
      ConnectionStatus.disconnected => (Icons.cloud_off, c.outline, 'Отключено'),
    };
  }
}
