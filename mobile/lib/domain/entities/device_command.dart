import 'package:freezed_annotation/freezed_annotation.dart';

part 'device_command.freezed.dart';

@freezed
abstract class DeviceCommand with _$DeviceCommand {
  @Assert('commandId.length > 0', 'commandId required')
  @Assert('deviceId.length > 0', 'deviceId required')
  const factory DeviceCommand({
    /// UUID, по нему сопоставляется ответ устройства (Lab 6).
    required String commandId,
    required String deviceId,
    required String name,
    @Default(<String, Object?>{}) Map<String, Object?> params,
    required DateTime createdAt,
  }) = _DeviceCommand;

  const DeviceCommand._();

  Map<String, Object?> toWire() => {
        'command_id': commandId,
        'device_id': deviceId,
        'name': name,
        'params': params,
        'ts': createdAt.toUtc().toIso8601String(),
      };
}

/// Фазы выполнения команды: sending -> sent -> acked | failed | timeout.
/// Lab 12: queued — нет сети, команда в offline-очереди (уйдёт сама);
/// expired — срок команды вышел, устройство её НЕ выполняло.
enum CommandPhase { idle, sending, sent, acked, failed, timeout, queued, expired }

extension CommandPhaseX on CommandPhase {
  /// Для кнопки: дальше ждать нечего (queued — очередь работает без кнопки).
  bool get isTerminal =>
      this == CommandPhase.acked ||
      this == CommandPhase.failed ||
      this == CommandPhase.timeout ||
      this == CommandPhase.queued ||
      this == CommandPhase.expired;
  bool get isBusy => this == CommandPhase.sending || this == CommandPhase.sent;
}

@freezed
abstract class CommandUpdate with _$CommandUpdate {
  const factory CommandUpdate({
    required String commandId,
    required CommandPhase phase,
    String? message,
  }) = _CommandUpdate;
}
