import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'core/di/providers.dart';
import 'features/notifications/data/push_service.dart';
import 'features/sync/data/background_sync.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Lab 11: background handler регистрируется ДО runApp (иначе push в
  // terminated-состоянии не обработается)
  if (await PushService.ensureFirebase()) {
    FirebaseMessaging.onBackgroundMessage(firebaseBackgroundHandler);
  }
  // Lab 12: фоновая синхронизация раз в 15 мин (WorkManager, только при сети)
  try {
    await registerBackgroundSync();
  } catch (e) {
    debugPrint('workmanager: $e');
  }
  final prefs = await SharedPreferences.getInstance();
  runApp(
    ProviderScope(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
      child: const MiotApp(),
    ),
  );
}
