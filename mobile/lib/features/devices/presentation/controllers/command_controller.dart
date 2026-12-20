import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/di/providers.dart';
import '../../domain/entities/entities.dart';

class CommandState {
  const CommandState(this.phase, {this.message, this.commandId});
  final CommandPhase phase;
  final String? message;
  final String? commandId;

  static const idle = CommandState(CommandPhase.idle);
}

/// Таймаут ожидания подтверждения (Lab 3: 10 с имитация, Lab 6: 15 с).
final commandTimeoutProvider = Provider((_) => const Duration(seconds: 15));

/// Автомат команды: idle -> sending -> sent -> acked | failed | timeout -> idle.
/// «Выполнено» показываем ТОЛЬКО после ack от устройства.
class CommandController extends AutoDisposeFamilyNotifier<CommandState, String> {
  StreamSubscription<CommandUpdate>? _sub;
  Timer? _timeout;
  Timer? _reset;

  @override
  CommandState build(String deviceId) {
    ref.onDispose(_cancelAll);
    return CommandState.idle;
  }

  void _cancelAll() {
    _sub?.cancel();
    _timeout?.cancel();
    _reset?.cancel();
  }

  void setPower(bool on) => send('set_power', {'on': on});

  void send(String name, Map<String, Object?> params) {
    if (state.phase.isBusy) return; // защита от двойного тапа
    _cancelAll();
    final cmd = DeviceCommand(
      commandId: const Uuid().v4(),
      deviceId: arg,
      name: name,
      params: params,
      createdAt: DateTime.now().toUtc(),
    );
    state = CommandState(CommandPhase.sending, commandId: cmd.commandId);
    final timeout = ref.read(commandTimeoutProvider);
    void armTimeout(Duration d) {
      _timeout?.cancel();
      _timeout = Timer(d, () {
        _sub?.cancel();
        _finish(CommandState(
          CommandPhase.timeout,
          commandId: cmd.commandId,
          message: 'Нет подтверждения от устройства за ${d.inSeconds} с. '
              'Состояние неизвестно — проверьте устройство.',
        ));
      });
    }

    // Lab 12: «sending» через outbox включает push+pull — даём ему запас;
    // таймаут подтверждения отсчитывается от «отправлено».
    armTimeout(timeout * 2);
    _sub = ref.read(deviceRepositoryProvider).sendCommand(cmd).listen(
      (u) {
        if (u.commandId != cmd.commandId) return;
        if (u.phase == CommandPhase.sent && state.phase != CommandPhase.sent) armTimeout(timeout);
        if (u.phase.isTerminal) {
          _finish(CommandState(u.phase, commandId: u.commandId, message: u.message));
        } else {
          state = CommandState(u.phase, commandId: u.commandId, message: u.message);
        }
      },
      onError: (Object e) => _finish(CommandState(CommandPhase.failed,
          commandId: cmd.commandId, message: 'Ошибка отправки: $e')),
    );
  }

  void _finish(CommandState s) {
    _timeout?.cancel();
    state = s;
    _reset?.cancel();
    _reset = Timer(const Duration(seconds: 4), () => state = CommandState.idle);
  }
}

final commandControllerProvider =
    NotifierProvider.autoDispose.family<CommandController, CommandState, String>(
  CommandController.new,
);

String commandPhaseText(CommandPhase p) => switch (p) {
      CommandPhase.idle => '',
      CommandPhase.sending => 'Отправка…',
      CommandPhase.sent => 'Отправлено, ждём подтверждения устройства…',
      CommandPhase.acked => 'Выполнено',
      CommandPhase.failed => 'Не выполнено',
      CommandPhase.timeout => 'Нет ответа от устройства',
      CommandPhase.queued => 'Будет отправлено при появлении сети',
      CommandPhase.expired => 'Команда просрочена и не была выполнена',
    };
