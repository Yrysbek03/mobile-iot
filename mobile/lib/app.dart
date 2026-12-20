import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/router/app_router.dart';
import 'core/theme/app_theme.dart';
import 'features/auth/presentation/biometric_gate.dart';
import 'features/devices/presentation/widgets/realtime_lifecycle.dart';
import 'features/notifications/presentation/push_banner_host.dart';
import 'features/settings/presentation/settings_controllers.dart';
import 'features/sync/presentation/sync_providers.dart';

class MiotApp extends ConsumerWidget {
  const MiotApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return MaterialApp.router(
      title: 'Mobile IoT',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: ref.watch(themeModeProvider),
      routerConfig: ref.watch(routerProvider),
      scaffoldMessengerKey: rootMessengerKey,
      builder: (context, child) => SyncTriggers(
        child: RealtimeLifecycleBinder(
          child: PushBannerHost(child: BiometricGate(child: child ?? const SizedBox.shrink())),
        ),
      ),
    );
  }
}
