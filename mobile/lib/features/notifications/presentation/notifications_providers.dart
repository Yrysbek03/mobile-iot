import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../../../core/router/app_router.dart';
import '../data/alert_store.dart';
import '../data/push_service.dart';
import '../domain/app_alert.dart';

final alertsApiProvider = Provider<AlertsApi>((ref) => AlertsApi(ref.watch(apiDioProvider)));

/// Lab 12: алерты — в общей AppDatabase (тот же файл, одно подключение).
final alertsDbProvider = Provider<AlertsDatabase>((ref) => ref.watch(appDatabaseProvider));

String? _lastRoute;
DateTime _lastAt = DateTime(0);

/// Push живёт, пока пользователь вошёл; при смене пользователя пересоздаётся.
final Provider<PushService?> pushServiceProvider = Provider<PushService?>((ref) {
  final user = ref.watch(currentUserProvider);
  if (user == null || Env.useMock) return null;
  final svc = PushService(
    api: ref.watch(alertsApiProvider),
    installId: ref.watch(appPrefsProvider).installId,
    db: ref.watch(alertsDbProvider),
    navigate: (route) {
      // холодный старт из уведомления: один тап приходит и колбэком, и через
      // getNotificationAppLaunchDetails — второй переход подавляем
      final now = DateTime.now();
      if (route == _lastRoute && now.difference(_lastAt) < const Duration(seconds: 3)) return;
      _lastRoute = route;
      _lastAt = now;
      debugPrint('PUSH navigate $route');
      ref.read(routerProvider).go(route);
    },
  );
  unawaited(svc.init().then((_) => ref.invalidate(pushStatusProvider)).catchError((Object e) {
    svc.lastError = '$e';
  }));
  // выход: отвязать токен, пока access ещё действует
  Future.microtask(() => ref.read(beforeSignOutProvider.notifier).state = svc.onLogout);
  ref.onDispose(() {
    unawaited(svc.dispose());
  });
  return svc;
});

final Provider<PushStatus> pushStatusProvider = Provider<PushStatus>(
  (ref) => ref.watch(pushServiceProvider)?.status ?? PushStatus.unavailable,
);

/// Фильтр экрана «События»: null — все уровни.
final eventsLevelFilterProvider = StateProvider<AlertLevel?>((_) => null);

class EventsResult {
  const EventsResult(this.items, {this.offline = false});
  final List<AppAlert> items;

  /// Сервер недоступен — показаны полученные push (drift).
  final bool offline;
}

final eventsProvider = FutureProvider.autoDispose<EventsResult>((ref) async {
  final level = ref.watch(eventsLevelFilterProvider);
  final push = ref.watch(pushServiceProvider);
  final sub = push?.changes.listen((_) => ref.invalidateSelf());
  ref.onDispose(() => sub?.cancel());
  try {
    return EventsResult(await ref.watch(alertsApiProvider).list(level: level));
  } catch (_) {
    final local = await ref.watch(alertsDbProvider).recent();
    return EventsResult([for (final a in local) if (level == null || a.level == level) a], offline: true);
  }
});

final notificationPrefsProvider =
    FutureProvider.autoDispose<NotificationPrefs>((ref) => ref.watch(alertsApiProvider).prefs());
