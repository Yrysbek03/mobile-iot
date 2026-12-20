import '../entities/entities.dart';

/// Состояния live-соединения (индикатор в AppBar, Lab 6/7).
enum ConnectionStatus {
  disconnected,
  connecting,
  catchingUp,
  connected,
  backoff,
  /// WS недоступен — деградация до REST-polling раз в 30 с.
  polling,
}

sealed class RealtimeEvent {
  const RealtimeEvent();
}

final class TelemetryEvent extends RealtimeEvent {
  const TelemetryEvent(this.point, {this.serverTs});
  final TelemetryPoint point;
  final DateTime? serverTs;
}

final class StatusEvent extends RealtimeEvent {
  const StatusEvent(this.deviceId, this.status, this.ts, {this.relayOn});
  final String deviceId;
  final DeviceStatus status;
  final DateTime ts;
  /// Состояние реле из status-сообщения симулятора ({"online":true,"relay":false}).
  final bool? relayOn;
}

class RealtimeStats {
  int messagesReceived = 0;
  int bytesReceived = 0;
  int reconnects = 0;
  int duplicatesDropped = 0;
  DateTime? lastMessageAt;
  DateTime? connectedSince;

  void reset() {
    messagesReceived = 0;
    bytesReceived = 0;
    reconnects = 0;
    duplicatesDropped = 0;
  }
}

/// Источник live-данных: MQTT (Lab 6) или backend-WebSocket (Lab 7).
abstract interface class RealtimeSource {
  Stream<RealtimeEvent> get events;
  Stream<ConnectionStatus> get status;
  ConnectionStatus get currentStatus;
  RealtimeStats get stats;

  /// Человекочитаемая причина последней ошибки соединения.
  String? get lastError;

  Future<void> start();
  Future<void> stop();

  /// Подписка по видимости: какие устройства сейчас нужны UI.
  void setInterest(Set<String> deviceIds);

  Future<void> dispose();
}

/// Канал команд (MQTT commands/req|res или REST).
abstract interface class CommandGateway {
  Stream<CommandUpdate> send(DeviceCommand command);
}
