import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/di/providers.dart';
import '../../../core/storage/app_prefs.dart';

class ThemeModeController extends StateNotifier<ThemeMode> {
  ThemeModeController(this._prefs) : super(_prefs.themeMode);
  final AppPrefs _prefs;

  Future<void> set(ThemeMode m) async {
    state = m;
    await _prefs.setThemeMode(m);
  }
}

final themeModeProvider = StateNotifierProvider<ThemeModeController, ThemeMode>(
  (ref) => ThemeModeController(ref.watch(appPrefsProvider)),
);

class BiometricSettingController extends StateNotifier<bool> {
  BiometricSettingController(this._prefs) : super(_prefs.biometricEnabled);
  final AppPrefs _prefs;

  Future<void> set(bool v) async {
    state = v;
    await _prefs.setBiometricEnabled(v);
  }
}

final biometricEnabledProvider = StateNotifierProvider<BiometricSettingController, bool>(
  (ref) => BiometricSettingController(ref.watch(appPrefsProvider)),
);
