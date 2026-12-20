import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../domain/app_alert.dart';
import 'alert_store.dart';
import 'notification_presenter.dart';

/// Background handler FCM (п. 4). ОБЯЗАТЕЛЬНО top-level и с @pragma: в release
/// tree-shaking иначе выбросит функцию, которую вызывает только нативный код.
/// Работает в ОТДЕЛЬНОМ изоляте: провайдеров, роутера и состояния приложения
/// здесь нет — свой Firebase.initializeApp, своё подключение к БД.
@pragma('vm:entry-point')
Future<void> firebaseBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();
  if (message.data['type'] != 'alert') return;
  final alert = AppAlert.fromPush(message.data);
  logPush('bg', alert);
  final db = AlertsDatabase.open();
  try {
    await db.upsert(alert, 'fcm-bg');
  } finally {
    await db.close();
  }
  await NotificationPresenter.show(alert);
}

/// Строка для журнала (таблица 12 сценариев, задержка доставки):
/// `PUSH <fg|bg> <type> <dedup_key> id=<notification_id> latency=<мс>`.
void logPush(String state, AppAlert a) => debugPrint('PUSH $state ${a.type} ${a.dedupKey} '
    'id=${a.notificationId} latency=${DateTime.now().difference(a.ts).inMilliseconds}ms');

class AlertsApi {
  AlertsApi(this._dio);
  final Dio _dio;

  Future<void> register({
    required String installId,
    required String token,
    required String platform,
    String? appVersion,
  }) =>
      _dio.post<void>('/push/register', data: {
        'install_id': installId,
        'token': token,
        'platform': platform,
        'app_version': ?appVersion,
      });

  Future<void> unregister(String installId) => _dio.delete<void>('/push/register/$installId');

  Future<List<AppAlert>> list({AlertLevel? level}) async {
    final r = await _dio.get<List<dynamic>>('/alerts', queryParameters: {'level': ?level?.name});
    return [for (final j in r.data ?? const []) AppAlert.fromApi(Map<String, dynamic>.from(j as Map))];
  }

  Future<void> ack(int id) => _dio.post<void>('/alerts/$id/ack');

  Future<NotificationPrefs> prefs() async {
    final r = await _dio.get<Map<String, dynamic>>('/notifications/prefs');
    return NotificationPrefs.fromJson(r.data ?? const {});
  }

  Future<void> savePrefs(NotificationPrefs p) => _dio.put<void>('/notifications/prefs', data: p.toJson());
}

enum PushStatus { unknown, unavailable, denied, ready }

/// Push в приложении (п. 2, 5, 10). Состояния приложения:
///  * foreground — FCM не рисует ничего: критичное — системное уведомление,
///    остальное — in-app баннер ([banners]);
///  * background / terminated — [firebaseBackgroundHandler];
///  * нажатие — onDidReceiveNotificationResponse (живое приложение) или
///    getNotificationAppLaunchDetails (холодный старт). Для data-only
///    сообщений onMessageOpenedApp/getInitialMessage не срабатывают — но
///    подключены на случай notification-payload из консоли Firebase.
class PushService {
  PushService({
    required this.api,
    required this.installId,
    required this.navigate,
    AlertsDatabase? db,
  }) : db = db ?? AlertsDatabase.open();

  final AlertsApi api;
  final String installId;
  final void Function(String route) navigate;
  final AlertsDatabase db;

  final _banners = StreamController<AppAlert>.broadcast();
  final _changes = StreamController<void>.broadcast();
  final List<StreamSubscription<Object?>> _subs = [];
  PushStatus status = PushStatus.unknown;
  String? token;
  String? lastError;

  /// In-app баннеры для некритичных событий в foreground.
  Stream<AppAlert> get banners => _banners.stream;

  /// Пришло новое событие — экрану «События» пора перечитать список.
  Stream<void> get changes => _changes.stream;

  static Future<bool> ensureFirebase() async {
    if (Firebase.apps.isNotEmpty) return true;
    try {
      await Firebase.initializeApp();
      return true;
    } catch (e) {
      debugPrint('Firebase недоступен (нет google-services.json?): $e');
      return false;
    }
  }

  Future<void> init() async {
    NotificationPresenter.onTap = navigate;
    await NotificationPresenter.init();
    if (!await ensureFirebase()) {
      status = PushStatus.unavailable;
      return;
    }
    final fm = FirebaseMessaging.instance;
    // Android 13+: системный диалог POST_NOTIFICATIONS
    final settings = await fm.requestPermission(alert: true, badge: true, sound: true);
    if (settings.authorizationStatus == AuthorizationStatus.denied) {
      status = PushStatus.denied;
    }

    _subs
      ..add(FirebaseMessaging.onMessage.listen(_onForeground))
      ..add(FirebaseMessaging.onMessageOpenedApp.listen(_open))
      // getToken/onTokenRefresh помечены deprecated в firebase_messaging 17:
      // новый onRegistered отдаёт Firebase Installation ID, а firebase-admin
      // (HTTP v1 messages:send) адресует сообщения по registration token.
      // ignore: deprecated_member_use
      ..add(fm.onTokenRefresh.listen(_onToken));

    final initial = await fm.getInitialMessage();
    if (initial != null) _open(initial);
    final launch = await NotificationPresenter.launchRoute();
    debugPrint('PUSH launch-route=$launch initial=${initial?.data['route']}');
    if (launch != null) navigate(launch);

    try {
      // ignore: deprecated_member_use
      final t = await fm.getToken();
      if (t != null) await _onToken(t);
    } catch (e) {
      lastError = '$e';
      status = PushStatus.unavailable;
    }
  }

  Future<void> _onToken(String t) async {
    try {
      await _register(t);
      if (status != PushStatus.denied) status = PushStatus.ready;
    } catch (e) {
      lastError = '$e';
    }
  }

  Future<void> _register(String t) async {
    token = t;
    if (status == PushStatus.denied) return;
    final info = await PackageInfo.fromPlatform();
    await api.register(
      installId: installId,
      token: t,
      platform: Platform.isIOS ? 'ios' : 'android',
      appVersion: '${info.version}+${info.buildNumber}',
    );
  }

  Future<void> _onForeground(RemoteMessage m) async {
    if (m.data['type'] != 'alert') return;
    final a = AppAlert.fromPush(m.data);
    logPush('fg', a);
    await db.upsert(a, 'fcm-fg');
    _changes.add(null);
    if (a.isCritical || a.escalation > 0) {
      await NotificationPresenter.show(a); // критичное — всегда системное
    } else {
      _banners.add(a);
    }
  }

  void _open(RemoteMessage m) {
    final route = m.data['route'];
    if (route is String && route.startsWith('/')) navigate(route);
  }

  /// Logout (п. 10): сначала отвязать на backend (нужен ещё живой access-токен),
  /// потом удалить токен у FCM и убрать уведомления и локальную историю.
  Future<void> onLogout() async {
    try {
      await api.unregister(installId);
    } finally {
      if (Firebase.apps.isNotEmpty) {
        try {
          // ignore: deprecated_member_use
          await FirebaseMessaging.instance.deleteToken();
        } catch (_) {}
      }
      token = null;
      await NotificationPresenter.clearAll();
      await db.clear();
    }
  }

  Future<void> dispose() async {
    for (final s in _subs) {
      await s.cancel();
    }
    await _banners.close();
    await _changes.close();
  }
}
