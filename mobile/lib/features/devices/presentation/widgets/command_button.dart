import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/di/providers.dart';
import '../../domain/entities/entities.dart';
import '../controllers/command_controller.dart';

/// Кнопка актуатора с переходными состояниями команды.
/// Для роли viewer — неактивна (это UX; права проверяет сервер).
class CommandButton extends ConsumerWidget {
  const CommandButton({
    super.key,
    required this.deviceId,
    required this.isOn,
    this.compact = false,
  });

  final String deviceId;
  final bool isOn;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cmd = ref.watch(commandControllerProvider(deviceId));
    final role = ref.watch(currentUserProvider)?.role;
    final canControl = role?.canControl ?? false;
    final scheme = Theme.of(context).colorScheme;
    final text = commandPhaseText(cmd.phase);

    final Widget child;
    switch (cmd.phase) {
      case CommandPhase.sending:
      case CommandPhase.sent:
        child = _Busy(key: const ValueKey('busy'), text: text, compact: compact);
      case CommandPhase.acked:
        child = _Result(
            key: const ValueKey('acked'),
            icon: Icons.check_circle,
            color: Colors.green,
            text: text,
            compact: compact);
      case CommandPhase.failed:
      case CommandPhase.timeout:
      case CommandPhase.expired:
        child = _Result(
            key: ValueKey(cmd.phase),
            icon: cmd.phase == CommandPhase.failed ? Icons.error : Icons.timer_off,
            color: scheme.error,
            text: cmd.message ?? text,
            compact: compact);
      case CommandPhase.queued:
        // Lab 12: не ошибка — команда в очереди и уйдёт, когда появится сеть
        child = _Result(
            key: ValueKey(cmd.phase),
            icon: Icons.schedule_send,
            color: scheme.tertiary,
            text: cmd.message ?? text,
            compact: compact);
      case CommandPhase.idle:
        final label = isOn ? 'Выключить' : 'Включить';
        final onPressed = canControl
            ? () => ref.read(commandControllerProvider(deviceId).notifier).setPower(!isOn)
            : null;
        child = Tooltip(
          key: const ValueKey('idle'),
          message: canControl ? label : 'Только просмотр: управление недоступно',
          child: compact
              ? IconButton.filledTonal(
                  onPressed: onPressed,
                  icon: Icon(isOn ? Icons.power_settings_new : Icons.power_outlined),
                  tooltip: null,
                )
              : FilledButton.icon(
                  onPressed: onPressed,
                  icon: Icon(isOn ? Icons.power_off : Icons.power),
                  label: Text(label),
                ),
        );
    }

    return Semantics(
      liveRegion: true,
      label: text.isEmpty ? null : 'Команда: $text',
      child: AnimatedSwitcher(duration: const Duration(milliseconds: 200), child: child),
    );
  }
}

class _Busy extends StatelessWidget {
  const _Busy({super.key, required this.text, required this.compact});
  final String text;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    const spinner = SizedBox(
        width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2));
    if (compact) return Tooltip(message: text, child: const Padding(padding: EdgeInsets.all(10), child: spinner));
    return Row(mainAxisSize: MainAxisSize.min, children: [
      spinner,
      const SizedBox(width: 8),
      Flexible(child: Text(text)),
    ]);
  }
}

class _Result extends StatelessWidget {
  const _Result({
    super.key,
    required this.icon,
    required this.color,
    required this.text,
    required this.compact,
  });
  final IconData icon;
  final Color color;
  final String text;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return Tooltip(message: text, child: Padding(padding: const EdgeInsets.all(8), child: Icon(icon, color: color)));
    }
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, color: color),
      const SizedBox(width: 8),
      Flexible(child: Text(text, style: TextStyle(color: color))),
    ]);
  }
}
