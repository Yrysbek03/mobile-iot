/// Событие rule engine (Lab 11). Один формат для push-payload (все поля —
/// строки) и для ответа GET /alerts.
enum AlertLevel {
  info,
  warning,
  critical;

  static AlertLevel parse(Object? s) =>
      AlertLevel.values.firstWhere((v) => v.name == s, orElse: () => AlertLevel.info);

  String get label => switch (this) {
        AlertLevel.info => 'Инфо',
        AlertLevel.warning => 'Предупреждение',
        AlertLevel.critical => 'Авария',
      };
}

/// Android notification channels. importance задаётся при СОЗДАНИИ канала;
/// потом её меняет только пользователь в настройках ОС.
enum AlertChannel {
  info('info', 'Информация', 'Необычные показания и прочие некритичные события'),
  deviceStatus('device_status', 'Статус устройств', 'Устройство не в сети / снова в сети'),
  thresholdWarning('threshold_warning', 'Пороги', 'Выход показаний за заданные пороги'),
  criticalAlert('critical_alert', 'Аварии', 'Протечка, дым, газ. Нельзя отключить в приложении');

  const AlertChannel(this.id, this.title, this.description);
  final String id;
  final String title;
  final String description;

  static AlertChannel parse(Object? s) =>
      AlertChannel.values.firstWhere((c) => c.id == s, orElse: () => AlertChannel.info);
}

class AppAlert {
  const AppAlert({
    required this.id,
    required this.type,
    required this.level,
    required this.channel,
    required this.title,
    required this.body,
    required this.deviceId,
    required this.dedupKey,
    required this.notificationId,
    required this.ts,
    this.count = 1,
    this.state = 'active',
    this.acked = false,
    this.escalation = 0,
  });

  final int id;
  final String type;
  final AlertLevel level;
  final AlertChannel channel;
  final String title;
  final String body;

  /// device_key — так устройство адресуется в приложении (/devices/{id}).
  final String deviceId;
  final String dedupKey;

  /// Стабильный id из backend (crc32 от dedup_key): повтор события заменяет
  /// уведомление, а не добавляет новое.
  final int notificationId;
  final DateTime ts;
  final int count;
  final String state;
  final bool acked;
  final int escalation;

  bool get isCritical => level == AlertLevel.critical;
  String get route => '/devices/$deviceId';

  /// data-only payload FCM / WebSocket.
  factory AppAlert.fromPush(Map<String, dynamic> d) => AppAlert(
        id: int.tryParse('${d['alert_id']}') ?? 0,
        type: '${d['alert_type'] ?? ''}',
        level: AlertLevel.parse(d['level']),
        channel: AlertChannel.parse(d['channel']),
        title: '${d['title'] ?? ''}',
        body: '${d['body'] ?? ''}',
        deviceId: '${d['device_id'] ?? ''}',
        dedupKey: '${d['dedup_key'] ?? ''}',
        notificationId: int.tryParse('${d['notification_id']}') ?? '${d['dedup_key']}'.hashCode & 0x7fffffff,
        ts: DateTime.tryParse('${d['ts']}')?.toLocal() ?? DateTime.now(),
        count: int.tryParse('${d['count']}') ?? 1,
        state: '${d['state'] ?? 'active'}',
        escalation: int.tryParse('${d['escalation']}') ?? 0,
      );

  factory AppAlert.fromApi(Map<String, dynamic> j) => AppAlert(
        id: (j['id'] as num).toInt(),
        type: '${j['type']}',
        level: AlertLevel.parse(j['level']),
        channel: AlertChannel.parse(j['channel']),
        title: '${j['title']}',
        body: '${j['body']}',
        deviceId: '${j['device_key'] ?? ''}',
        dedupKey: '${j['dedup_key']}',
        notificationId: (j['notification_id'] as num).toInt(),
        ts: DateTime.parse('${j['last_ts']}').toLocal(),
        count: (j['count'] as num?)?.toInt() ?? 1,
        state: '${j['state']}',
        acked: j['acked_at'] != null,
        escalation: (j['escalations'] as num?)?.toInt() ?? 0,
      );
}

/// Настройки уведомлений пользователя (хранятся на backend — фильтрует сервер).
class NotificationPrefs {
  const NotificationPrefs({this.disabled = const {}, this.quietStart, this.quietEnd});

  final Set<AlertChannel> disabled;
  final String? quietStart;
  final String? quietEnd;

  bool get quietEnabled => quietStart != null && quietEnd != null;

  NotificationPrefs copyWith({Set<AlertChannel>? disabled, String? Function()? quietStart, String? Function()? quietEnd}) =>
      NotificationPrefs(
        disabled: disabled ?? this.disabled,
        quietStart: quietStart != null ? quietStart() : this.quietStart,
        quietEnd: quietEnd != null ? quietEnd() : this.quietEnd,
      );

  factory NotificationPrefs.fromJson(Map<String, dynamic> j) {
    final q = j['quiet'] as Map?;
    return NotificationPrefs(
      disabled: {for (final c in (j['disabled'] as List? ?? const [])) AlertChannel.parse(c)}
        ..remove(AlertChannel.criticalAlert),
      quietStart: q?['start'] as String?,
      quietEnd: q?['end'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        'disabled': [for (final c in disabled) if (c != AlertChannel.criticalAlert) c.id],
        'quiet': quietEnabled
            ? {'start': quietStart, 'end': quietEnd, 'tz_offset_min': DateTime.now().timeZoneOffset.inMinutes}
            : null,
      };
}
