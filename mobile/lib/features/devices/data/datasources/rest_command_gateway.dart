import 'dart:async';

import '../../../../core/errors/app_failure.dart';
import '../../domain/entities/entities.dart';
import '../../domain/repositories/realtime_source.dart';
import 'device_remote_datasource.dart';

/// Команды через backend: POST с Idempotency-Key = command_id
/// (безопасно ретраить), затем опрос статуса до терминального.
class RestCommandGateway implements CommandGateway {
  RestCommandGateway(this._remote, {this.pollEvery = const Duration(seconds: 1)});

  final DeviceRemoteDataSource _remote;
  final Duration pollEvery;

  static CommandPhase? _phaseOf(Object? s) => switch ('$s'.toLowerCase()) {
        'acked' || 'ok' || 'done' || 'success' || 'executed' => CommandPhase.acked,
        'failed' || 'error' || 'rejected' => CommandPhase.failed,
        _ => null,
      };

  @override
  Stream<CommandUpdate> send(DeviceCommand c) async* {
    yield CommandUpdate(commandId: c.commandId, phase: CommandPhase.sending);
    try {
      final res = await _remote.postCommand(c.deviceId, c.toWire(),
          idempotencyKey: c.commandId);
      yield CommandUpdate(commandId: c.commandId, phase: CommandPhase.sent);
      final initial = _phaseOf(res['status']);
      if (initial != null) {
        yield CommandUpdate(
            commandId: c.commandId, phase: initial, message: res['message']?.toString());
        return;
      }
      // контроллер UI отменит подписку по таймауту — цикл не вечный
      while (true) {
        await Future<void>.delayed(pollEvery);
        final st = await _remote.getCommand(c.deviceId, c.commandId);
        final p = _phaseOf(st['status']);
        if (p != null) {
          yield CommandUpdate(
              commandId: c.commandId, phase: p, message: st['message']?.toString());
          return;
        }
      }
    } catch (e) {
      yield CommandUpdate(
          commandId: c.commandId, phase: CommandPhase.failed, message: asFailure(e).userMessage);
    }
  }
}
