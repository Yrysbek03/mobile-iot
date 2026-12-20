import 'dart:async';
import 'dart:io';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

class MqttIncoming {
  const MqttIncoming(this.topic, this.payload, {this.retained = false});
  final String topic;
  final String payload;
  final bool retained;
}

class MqttConnectFailure implements Exception {
  const MqttConnectFailure(this.code, this.message, {this.fatal = false});
  final String code;
  final String message;
  /// fatal — нет смысла переподключаться (неверный логин, нет прав).
  final bool fatal;
  @override
  String toString() => 'MqttConnectFailure($code: $message)';
}

/// Тонкая обёртка над mqtt_client — подменяется фейком в тестах.
abstract interface class MqttTransport {
  Future<void> connect({
    required String clientId,
    String? username,
    String? password,
    Duration keepAlive = const Duration(seconds: 60),
  });
  void subscribe(String topic, int qos);
  void publish(String topic, String payload, {int qos = 1, bool retain = false});
  Stream<MqttIncoming> get messages;
  set onDisconnected(void Function()? cb);
  bool get isConnected;
  void disconnect();
}

/// Понятные сообщения для каждой причины отказа (MqttConnectReturnCode).
(String, bool) describeReturnCode(MqttConnectReturnCode? rc) => switch (rc) {
      MqttConnectReturnCode.badUsernameOrPassword =>
        ('Неверный логин или пароль MQTT', true),
      MqttConnectReturnCode.notAuthorized =>
        ('Нет прав на подключение к брокеру (ACL)', true),
      MqttConnectReturnCode.identifierRejected =>
        ('Брокер отклонил clientId', true),
      MqttConnectReturnCode.unacceptedProtocolVersion =>
        ('Брокер не поддерживает версию протокола MQTT', true),
      MqttConnectReturnCode.brokerUnavailable =>
        ('Брокер временно недоступен', false),
      _ => ('Не удалось подключиться к брокеру', false),
    };

class MqttClientTransport implements MqttTransport {
  MqttClientTransport({
    required this.host,
    required this.port,
    this.secure = false,
    this.caCertBytes,
  });

  final String host;
  final int port;
  final bool secure;
  /// Самоподписанный CA для MQTT over TLS (8883).
  final List<int>? caCertBytes;

  MqttServerClient? _client;
  StreamSubscription<dynamic>? _updates;
  final _messages = StreamController<MqttIncoming>.broadcast();
  void Function()? _onDisconnected;

  @override
  Stream<MqttIncoming> get messages => _messages.stream;

  @override
  set onDisconnected(void Function()? cb) => _onDisconnected = cb;

  @override
  bool get isConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  @override
  Future<void> connect({
    required String clientId,
    String? username,
    String? password,
    Duration keepAlive = const Duration(seconds: 60),
  }) async {
    final c = MqttServerClient.withPort(host, clientId, port)
      ..logging(on: false)
      ..keepAlivePeriod = keepAlive.inSeconds
      ..autoReconnect = false // реконнект — свой, с backoff + jitter
      ..connectTimeoutPeriod = 10000
      ..secure = secure;
    if (secure && caCertBytes != null) {
      c.securityContext = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(caCertBytes!);
    }
    var msg = MqttConnectMessage().withClientIdentifier(clientId).startClean();
    if (username != null) msg = msg.authenticateAs(username, password ?? '');
    c.connectionMessage = msg;

    try {
      await c.connect();
    } catch (e) {
      final (text, fatal) = describeReturnCode(c.connectionStatus?.returnCode);
      c.disconnect();
      throw MqttConnectFailure(
          c.connectionStatus?.returnCode?.name ?? 'transport', '$text ($e)',
          fatal: fatal);
    }
    if (c.connectionStatus?.state != MqttConnectionState.connected) {
      final (text, fatal) = describeReturnCode(c.connectionStatus?.returnCode);
      c.disconnect();
      throw MqttConnectFailure(c.connectionStatus?.returnCode?.name ?? 'unknown', text,
          fatal: fatal);
    }
    c.onDisconnected = () => _onDisconnected?.call();
    _client = c;
    await _updates?.cancel();
    _updates = c.updates?.listen((messages) {
      for (final m in messages) {
        final pub = m.payload;
        if (pub is! MqttPublishMessage) continue;
        final text = MqttPublishPayload.bytesToStringAsString(pub.payload.message);
        _messages.add(MqttIncoming(m.topic, text, retained: pub.header?.retain ?? false));
      }
    });
  }

  @override
  void subscribe(String topic, int qos) =>
      _client?.subscribe(topic, qos == 0 ? MqttQos.atMostOnce : MqttQos.atLeastOnce);

  @override
  void publish(String topic, String payload, {int qos = 1, bool retain = false}) {
    final b = MqttClientPayloadBuilder()..addUTF8String(payload);
    _client?.publishMessage(
      topic,
      qos == 0 ? MqttQos.atMostOnce : MqttQos.atLeastOnce,
      b.payload!,
      retain: retain,
    );
  }

  @override
  void disconnect() {
    _updates?.cancel();
    _updates = null;
    _client?.onDisconnected = null;
    _client?.disconnect();
    _client = null;
  }
}
