/// Digital twin: желаемая (desired) и фактическая (reported) конфигурация.
enum ConfigSync {
  /// reported.version >= desired.version
  synced,

  /// отправлено, устройство в сети, ждём reported (до 60 с)
  applying,

  /// устройство ответило отказом на эту версию
  rejected,

  /// за 60 с подтверждения нет
  timeout,

  /// устройство offline: retained desired применится при подключении
  queued;

  static ConfigSync parse(String? s) =>
      ConfigSync.values.firstWhere((v) => v.name == s, orElse: () => ConfigSync.applying);

  /// Четыре состояния из силлабуса: rejected и timeout — оба «не приняло».
  String get label => switch (this) {
    ConfigSync.synced => 'Синхронизировано ✓',
    ConfigSync.applying => 'Применяется…',
    ConfigSync.rejected || ConfigSync.timeout => 'Устройство не приняло настройку ⚠',
    ConfigSync.queued => 'Будет применено при подключении ⏳',
  };

  bool get pending => this == ConfigSync.applying || this == ConfigSync.queued;
}

String configRejectReason(String? reason) => switch (reason) {
  'interval_out_of_range' => 'Устройство не поддерживает такой интервал (минимум 2 с).',
  'unsupported_by_firmware' => 'Прошивка устройства не поддерживает эту настройку. Обновите прошивку.',
  'no_report' => 'Устройство в сети, но за 60 секунд не подтвердило настройку.',
  null => 'Причина не сообщена.',
  _ => 'Причина: $reason',
};

class DeviceConfigState {
  const DeviceConfigState({
    required this.name,
    this.room,
    required this.online,
    required this.desired,
    required this.reported,
    required this.sync,
    this.reason,
    this.desiredAt,
    this.fromCache = false,
  });

  /// Lab 12: сервер недоступен — показан digital twin из локальной БД.
  final bool fromCache;

  final String name;
  final String? room;
  final bool online;
  final Map<String, dynamic> desired;
  final Map<String, dynamic> reported;
  final ConfigSync sync;
  final String? reason;
  final DateTime? desiredAt;

  int get desiredVersion => (desired['version'] as num?)?.toInt() ?? 0;
  int get reportedVersion => (reported['version'] as num?)?.toInt() ?? 0;

  /// Значение, которое реально действует на устройстве. UI показывает
  /// его, а не desired, пока устройство не подтвердило (типичная ошибка №9).
  num? applied(String key) => reported[key] as num?;
  num? wanted(String key) => desired[key] as num?;

  factory DeviceConfigState.fromJson(Map<String, dynamic> j) => DeviceConfigState(
    name: '${j['name'] ?? ''}',
    room: j['room'] as String?,
    online: j['online'] == true,
    desired: Map<String, dynamic>.from(j['desired'] as Map? ?? const {}),
    reported: Map<String, dynamic>.from(j['reported'] as Map? ?? const {}),
    sync: ConfigSync.parse(j['sync'] as String?),
    reason: j['reason'] as String?,
    desiredAt: DateTime.tryParse('${j['desired_at'] ?? ''}'),
  );
}

/// PATCH /devices/{id}/config. null — не менять; [clear] — сбросить порог.
class ConfigPatch {
  const ConfigPatch({
    this.name,
    this.room,
    this.setRoom = false,
    this.telemetryInterval,
    this.thresholdLow,
    this.thresholdHigh,
    this.clear = const [],
  });

  final String? name;
  final String? room;
  final bool setRoom;
  final int? telemetryInterval;
  final double? thresholdLow;
  final double? thresholdHigh;
  final List<String> clear;

  Map<String, dynamic> toJson() => {
    if (name != null) 'name': name,
    if (setRoom) 'room': room,
    if (telemetryInterval != null) 'telemetry_interval': telemetryInterval,
    if (thresholdLow != null) 'threshold_low': thresholdLow,
    if (thresholdHigh != null) 'threshold_high': thresholdHigh,
    if (clear.isNotEmpty) 'clear': clear,
  };
}

class UnclaimResult {
  const UnclaimResult({required this.transferQr, required this.expiresAt, required this.resetHint});
  final String transferQr;
  final DateTime expiresAt;
  final String resetHint;
}
