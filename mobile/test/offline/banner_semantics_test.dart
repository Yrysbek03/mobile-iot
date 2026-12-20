// Lab 12 (найдено на эмуляторе): баннер «Нет соединения» над вкладками был
// нарисован, но отсутствовал в дереве доступности — ModalBarrier маршрута
// вкладки (BlockSemantics) выкидывал всё, что нарисовано раньше него.
// Тест собирает настоящий router (HomeShell + StatefulShellRoute).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/core/router/app_router.dart';
import 'package:mobile/core/theme/app_theme.dart';
import 'package:mobile/features/auth/data/mock_auth_repository.dart';
import 'package:mobile/features/sync/data/network_monitor.dart';

import '../helpers.dart';

void main() {
  testWidgets('баннер сети и «Очередь: N» доступны TalkBack (в дереве семантики)', (t) async {
    final sem = t.ensureSemantics();
    final auth = MockAuthRepository();
    await t.runAsync(() => auth.signIn(email: 'owner@test.io', password: 'x'));
    await t.pumpWidget(ProviderScope(
      overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        deviceRepositoryProvider.overrideWithValue(mockRepo()),
        realtimeSourceProvider.overrideWithValue(null),
        ...syncUiOverrides(net: NetworkState.offline, pending: 2),
      ],
      child: Consumer(
        builder: (context, ref, _) =>
            MaterialApp.router(theme: AppTheme.light(), routerConfig: ref.watch(routerProvider)),
      ),
    ));
    for (var i = 0; i < 15; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.bySemanticsLabel(RegExp('^Нет соединения — показаны сохранённые данные')), findsOneWidget);
    expect(find.bySemanticsLabel('Очередь: 2'), findsOneWidget);
    // и содержимое вкладки при этом никуда не делось
    expect(find.bySemanticsLabel('Устройства'), findsWidgets);
    sem.dispose();
  });
}
