import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/core/router/app_router.dart';
import 'package:mobile/core/theme/app_theme.dart';
import 'package:mobile/features/auth/data/mock_auth_repository.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/presentation/screens/device_settings_screen.dart';

import '../helpers.dart';

void main() {
  group('форма настроек: валидация', () {
    Future<void> pumpForm(WidgetTester t, {bool asViewer = false}) async {
      await t.pumpWidget(wrapApp(
        const DeviceSettingsForm(
          deviceId: 'd1',
          initial: DeviceSettings(name: 'Гостиная', telemetryIntervalSec: 10),
        ),
        user: asViewer ? viewer : owner,
        overrides: [deviceRepositoryProvider.overrideWithValue(mockRepo())],
      ));
    }

    testWidgets('пустое имя и интервал 0 — ошибки, сохранения нет', (t) async {
      await pumpForm(t);
      await t.enterText(find.byKey(const ValueKey('field-name')), '');
      await t.enterText(find.byKey(const ValueKey('field-interval')), '0');
      await t.tap(find.byKey(const ValueKey('save-settings')));
      await t.pump();
      expect(find.text('Введите имя'), findsOneWidget);
      expect(find.text('От 1 до 3600 с'), findsOneWidget);
    });

    testWidgets('нижний порог >= верхнего — ошибка', (t) async {
      await pumpForm(t);
      await t.enterText(find.byKey(const ValueKey('field-low')), '30');
      await t.enterText(find.byKey(const ValueKey('field-high')), '20');
      await t.tap(find.byKey(const ValueKey('save-settings')));
      await t.pump();
      expect(find.text('Нижний порог должен быть меньше верхнего'), findsOneWidget);
    });

    testWidgets('viewer: поля и кнопка недоступны (UX, не безопасность)', (t) async {
      await pumpForm(t, asViewer: true);
      final btn = t.widget<FilledButton>(find.byKey(const ValueKey('save-settings')));
      expect(btn.onPressed, isNull);
    });

    test('валидаторы как чистые функции', () {
      expect(SettingsValidators.name('A'), 'Минимум 2 символа');
      expect(SettingsValidators.interval('abc'), 'Целое число секунд');
      expect(SettingsValidators.optionalNumber('28,5'), isNull);
      expect(SettingsValidators.optionalNumber('NaN'), isNotNull);
    });
  });

  testWidgets('навигация: тап по карточке открывает деталь, back возвращает', (t) async {
    t.view.physicalSize = const Size(1200, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    final auth = MockAuthRepository();
    await t.runAsync(() => auth.signIn(email: 'owner@test.io', password: 'x'));
    final repo = mockRepo();

    await t.pumpWidget(ProviderScope(
      overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        deviceRepositoryProvider.overrideWithValue(repo),
        realtimeSourceProvider.overrideWithValue(null),
        ...syncUiOverrides(),
      ],
      child: Consumer(
        builder: (context, ref, _) => MaterialApp.router(
          theme: AppTheme.light(),
          routerConfig: ref.watch(routerProvider),
        ),
      ),
    ));
    for (var i = 0; i < 15; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Устройства'), findsWidgets);

    await t.tap(find.byKey(const ValueKey('card-d1')));
    for (var i = 0; i < 15; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Гостиная'), findsWidgets); // заголовок детали
    expect(find.text('История'), findsOneWidget);

    await t.pageBack();
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.byKey(const ValueKey('card-d1')), findsOneWidget);
  });
}
