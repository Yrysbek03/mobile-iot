import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Color;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../domain/app_alert.dart';

/// Рисует уведомления сами (FCM шлёт data-only): канал по типу, стабильный id,
/// группировка по устройству. Без состояния приложения — работает и в
/// background-изоляте FCM.
class NotificationPresenter {
  NotificationPresenter._();

  static final plugin = FlutterLocalNotificationsPlugin();
  static bool _ready = false;

  static const _importance = {
    AlertChannel.info: Importance.low, // без звука
    AlertChannel.deviceStatus: Importance.defaultImportance,
    AlertChannel.thresholdWarning: Importance.high, // heads-up
    AlertChannel.criticalAlert: Importance.max,
  };

  /// Колбэк нажатия, пока приложение живо (foreground/background).
  static void Function(String route)? onTap;

  static Future<void> init({bool foreground = true}) async {
    if (_ready) return;
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      ),
      onDidReceiveNotificationResponse: foreground
          ? (r) {
              debugPrint('PUSH tap payload=${r.payload} handler=${onTap != null}');
              if (r.payload?.isNotEmpty ?? false) onTap?.call(r.payload!);
            }
          : null,
    );
    await createChannels();
    _ready = true;
  }

  /// 4 канала (п. 3). Повторный вызов безопасен: importance существующего
  /// канала Android не меняет.
  static Future<void> createChannels() async {
    final android = plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return;
    for (final c in AlertChannel.values) {
      await android.createNotificationChannel(AndroidNotificationChannel(
        c.id,
        c.title,
        description: c.description,
        importance: _importance[c]!,
        enableVibration: c != AlertChannel.info,
        playSound: c != AlertChannel.info,
        enableLights: c == AlertChannel.criticalAlert,
        ledColor: c == AlertChannel.criticalAlert ? const Color(0xFFFF0000) : null,
      ));
    }
  }

  static Future<void> show(AppAlert a) async {
    await init(foreground: false);
    final critical = a.isCritical;
    await plugin.show(
      id: a.notificationId, // стабильный: повтор заменяет, а не добавляет
      title: a.title,
      body: a.count > 1 && !a.body.contains('повторилось') ? '${a.body} · ×${a.count}' : a.body,
      payload: a.route,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          a.channel.id,
          a.channel.title,
          channelDescription: a.channel.description,
          importance: _importance[a.channel]!,
          priority: critical ? Priority.max : Priority.defaultPriority,
          category: critical ? AndroidNotificationCategory.alarm : AndroidNotificationCategory.status,
          groupKey: 'miot.device.${a.deviceId}', // группировка по устройству (п. 8)
          tag: a.dedupKey,
          when: a.ts.millisecondsSinceEpoch,
          showWhen: true,
          onlyAlertOnce: !critical && a.count > 1, // обновление не звенит повторно
          ongoing: critical && a.state == 'active',
          autoCancel: !critical,
          visibility: NotificationVisibility.private,
          styleInformation: BigTextStyleInformation(a.body),
        ),
        iOS: DarwinNotificationDetails(
          threadIdentifier: a.deviceId, // группировка на iOS
          interruptionLevel: critical ? InterruptionLevel.timeSensitive : InterruptionLevel.active,
        ),
      ),
    );
  }

  /// Logout: убрать всё, что показывало данные этого пользователя.
  static Future<void> clearAll() async {
    try {
      await plugin.cancelAll();
    } catch (e) {
      debugPrint('cancelAll: $e');
    }
  }

  /// Каналы, выключенные пользователем в настройках ОС (п. 11).
  static Future<({bool appEnabled, Set<String> blocked})> osState() async {
    final android = plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return (appEnabled: true, blocked: <String>{});
    final enabled = await android.areNotificationsEnabled() ?? true;
    final channels = await android.getNotificationChannels() ?? const [];
    return (
      appEnabled: enabled,
      blocked: {for (final c in channels) if (c.importance == Importance.none) c.id},
    );
  }

  static Future<String?> launchRoute() async {
    final d = await plugin.getNotificationAppLaunchDetails();
    if (d?.didNotificationLaunchApp ?? false) return d!.notificationResponse?.payload;
    return null;
  }
}
