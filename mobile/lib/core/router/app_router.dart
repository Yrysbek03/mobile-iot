import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/sync/presentation/queue_screen.dart';
import '../../features/sync/presentation/sync_providers.dart';
import '../../features/sync/presentation/sync_widgets.dart';
import '../../features/auth/domain/auth_entities.dart';
import '../../features/auth/presentation/login_screen.dart';
import '../../features/analytics/presentation/analytics_screen.dart';
import '../../features/auth/presentation/sessions_screen.dart';
import '../../features/ble/presentation/ble_screen.dart';
import '../../features/devices/presentation/screens/device_detail_screen.dart';
import '../../features/devices/presentation/screens/device_list_screen.dart';
import '../../features/devices/presentation/screens/telemetry_history_screen.dart';
import '../../features/notifications/presentation/events_screen.dart';
import '../../features/notifications/presentation/notification_settings_screen.dart';
import '../../features/provisioning/presentation/add_device_screen.dart';
import '../../features/provisioning/presentation/device_config_screen.dart';
import '../../features/settings/presentation/app_settings_screen.dart';
import '../../features/settings/presentation/diagnostics_screen.dart';
import '../di/providers.dart';

const _publicPaths = {'/login', '/register'};

/// Guard (чистая функция — легко тестировать).
///  * AuthUnknown      -> /splash (ждём восстановления сессии)
///  * Unauthenticated  -> /login?from=<куда шёл>
///  * Authenticated на /login|/splash -> from или /devices
/// Плюс нормализация deep link myiot://device/{id} -> /devices/{id}.
String? authRedirect(AuthState auth, Uri uri) {
  if (uri.scheme == 'myiot' && uri.host == 'device' && uri.pathSegments.isNotEmpty) {
    return '/devices/${uri.pathSegments.first}';
  }
  final path = uri.path.isEmpty ? '/' : uri.path;
  final isPublic = _publicPaths.contains(path);
  final isSplash = path == '/splash';

  String target() {
    final from = uri.queryParameters['from'];
    return (from != null && from.startsWith('/') && !_publicPaths.contains(from) && from != '/splash')
        ? from
        : '/devices';
  }

  String withFrom(String base) {
    if (isSplash || isPublic) {
      final from = uri.queryParameters['from'];
      return from == null ? base : '$base?from=${Uri.encodeComponent(from)}';
    }
    return '$base?from=${Uri.encodeComponent(uri.toString())}';
  }

  switch (auth) {
    case AuthUnknown():
      return isSplash ? null : withFrom('/splash');
    case Unauthenticated():
      return isPublic ? null : withFrom('/login');
    case Authenticated():
      if (isPublic || isSplash || path == '/') return target();
      return null;
  }
}

final _rootKey = GlobalKey<NavigatorState>(debugLabel: 'root');

final routerProvider = Provider<GoRouter>((ref) {
  final auth = ValueNotifier<AuthState>(ref.read(authControllerProvider));
  ref.listen<AuthState>(authControllerProvider, (_, next) => auth.value = next);
  ref.onDispose(auth.dispose);

  final router = GoRouter(
    navigatorKey: _rootKey,
    initialLocation: '/devices',
    refreshListenable: auth,
    debugLogDiagnostics: false,
    redirect: (context, state) => authRedirect(auth.value, state.uri),
    routes: [
      GoRoute(path: '/', redirect: (_, _) => '/devices'),
      GoRoute(path: '/splash', builder: (_, _) => const SplashScreen()),
      GoRoute(path: '/login', builder: (_, _) => const LoginScreen()),
      GoRoute(path: '/register', builder: (_, _) => const RegisterScreen()),
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => HomeShell(shell: shell),
        branches: [
          StatefulShellBranch(routes: [
            GoRoute(
              path: '/devices',
              builder: (_, _) => const DeviceListScreen(),
              routes: [
                // Lab 10: раньше ':id', иначе «add» примется за id устройства
                GoRoute(
                  path: 'add',
                  parentNavigatorKey: _rootKey,
                  builder: (_, s) => AddDeviceScreen(resume: s.uri.queryParameters['resume'] == '1'),
                ),
                GoRoute(
                  path: ':id',
                  builder: (_, s) => DeviceDetailScreen(deviceId: s.pathParameters['id']!),
                  routes: [
                    GoRoute(
                      path: 'settings',
                      builder: (_, s) => DeviceConfigScreen(deviceId: s.pathParameters['id']!),
                    ),
                    GoRoute(
                      path: 'history',
                      builder: (_, s) => TelemetryHistoryScreen(deviceId: s.pathParameters['id']!),
                    ),
                    GoRoute(
                      path: 'analytics',
                      builder: (_, s) => AnalyticsScreen(deviceId: s.pathParameters['id']!),
                    ),
                  ],
                ),
              ],
            ),
          ]),
          // Lab 11: история событий
          StatefulShellBranch(routes: [
            GoRoute(path: '/events', builder: (_, _) => const EventsScreen()),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: '/settings',
              builder: (_, _) => const AppSettingsScreen(),
              routes: [
                GoRoute(path: 'diagnostics', builder: (_, _) => const DiagnosticsScreen()),
                GoRoute(path: 'sessions', builder: (_, _) => const SessionsScreen()),
                GoRoute(path: 'ble', builder: (_, _) => const BleScreen()),
                GoRoute(path: 'notifications', builder: (_, _) => const NotificationSettingsScreen()),
                GoRoute(path: 'queue', builder: (_, _) => const QueueScreen()),
              ],
            ),
          ]),
        ],
      ),
      // Deep link myiot://device/{id}: в зависимости от версии Flutter в роутер
      // приходит либо полный URI (обработан в authRedirect), либо только путь.
      GoRoute(path: '/device/:id', redirect: (_, s) => '/devices/${s.pathParameters['id']}'),
      // «myiot://device/d1» без host -> путь "/d1": последний маршрут-ловушка.
      GoRoute(path: '/:id', redirect: (_, s) => '/devices/${s.pathParameters['id']}'),
    ],
    errorBuilder: (context, state) => Scaffold(
      appBar: AppBar(title: const Text('Страница не найдена')),
      body: Center(child: Text('Нет маршрута: ${state.uri}')),
    ),
  );
  ref.onDispose(router.dispose);
  return router;
});

class SplashScreen extends StatelessWidget {
  const SplashScreen({super.key});
  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}

/// Нижняя навигация; StatefulShellRoute сохраняет стек и скролл вкладок.
class HomeShell extends StatelessWidget {
  const HomeShell({super.key, required this.shell});
  final StatefulNavigationShell shell;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // Lab 12: баннер сети над всеми вкладками
      body: Consumer(
        builder: (context, ref, _) {
          final banner = ref.watch(serverUnreachableProvider);
          return Column(children: [
            const NetworkBanner(),
            // баннер уже занял статус-бар — AppBar вкладки не должен отступать ещё раз
            // container: ModalBarrier маршрута вкладки даёт BlockSemantics, и без
            // своей границы он выкидывал баннер (нарисован раньше) из дерева
            // доступности — TalkBack/uiautomator его не видели (найдено на эмуляторе)
            Expanded(
              child: Semantics(
                container: true,
                child: MediaQuery.removePadding(context: context, removeTop: banner, child: shell),
              ),
            ),
          ]);
        },
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: shell.currentIndex,
        onDestinationSelected: (i) => shell.goBranch(i, initialLocation: i == shell.currentIndex),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.sensors), label: 'Устройства'),
          NavigationDestination(icon: Icon(Icons.notifications_outlined), label: 'События'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'Настройки'),
        ],
      ),
    );
  }
}
