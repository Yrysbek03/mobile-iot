import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/features/devices/data/datasources/mock_realtime_source.dart';
import 'package:mobile/features/devices/data/repositories_impl/mock_device_repository.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';
import 'package:mobile/features/devices/presentation/screens/device_list_screen.dart';

import '../helpers.dart';

Future<void> settle(WidgetTester t) async {
  // не pumpAndSettle: shimmer анимируется бесконечно
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('1. loading -> shimmer-заглушка', (tester) async {
    final repo = mockRepo(delay: const Duration(seconds: 1));
    await tester.pumpWidget(wrapApp(const DeviceListScreen(),
        overrides: [deviceRepositoryProvider.overrideWithValue(repo)]));
    await tester.pump();
    expect(find.byKey(const ValueKey('state-loading')), findsOneWidget);
    await tester.pump(const Duration(seconds: 2)); // дождаться таймеров
    await settle(tester);
  });

  testWidgets('2. data -> карточки, 4 разных статуса', (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = mockRepo();
    await tester.pumpWidget(wrapApp(const DeviceListScreen(),
        overrides: [deviceRepositoryProvider.overrideWithValue(repo)]));
    await settle(tester);
    Finder inCard(String id, String text) => find.descendant(
        of: find.byKey(ValueKey('card-$id')), matching: find.text(text));
    expect(inCard('d1', 'В сети'), findsOneWidget);
    expect(inCard('d2', 'Данные устарели'), findsOneWidget);
    expect(inCard('d3', 'Не в сети'), findsOneWidget);
    expect(inCard('d4', 'Неизвестно'), findsOneWidget); // "maintenance" -> unknown
    expect(inCard('d3', '—'), findsOneWidget); // нет данных -> прочерк
  });

  testWidgets('3. empty -> подсказка', (tester) async {
    final repo = mockRepo(mode: MockFailMode.empty);
    await tester.pumpWidget(wrapApp(const DeviceListScreen(),
        overrides: [deviceRepositoryProvider.overrideWithValue(repo)]));
    await settle(tester);
    expect(find.text('Устройств пока нет'), findsOneWidget);
  });

  testWidgets('4. error -> сообщение, request_id и «Повторить»', (tester) async {
    final repo = mockRepo(mode: MockFailMode.error);
    await tester.pumpWidget(wrapApp(const DeviceListScreen(),
        overrides: [deviceRepositoryProvider.overrideWithValue(repo)]));
    await settle(tester);
    expect(find.text('Повторить'), findsOneWidget);
    expect(find.textContaining('mock-req-500'), findsOneWidget);

    repo.failMode = MockFailMode.none;
    await tester.tap(find.text('Повторить'));
    await settle(tester);
    expect(find.byKey(const ValueKey('card-d1')), findsOneWidget);
  });

  testWidgets('5. offline -> баннер + кешированные данные', (tester) async {
    final repo = mockRepo();
    await tester.pumpWidget(wrapApp(const DeviceListScreen(),
        overrides: [deviceRepositoryProvider.overrideWithValue(repo)]));
    await settle(tester);
    repo.failMode = MockFailMode.offline;
    // не await: в testWidgets время идёт только через pump (иначе тест зависает)
    repo.refresh().catchError((_) {});
    await settle(tester);
    expect(find.byKey(const ValueKey('offline-banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-d1')), findsOneWidget);
  });

  testWidgets('фильтр по статусу и поиск', (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = mockRepo();
    await tester.pumpWidget(wrapApp(const DeviceListScreen(),
        overrides: [deviceRepositoryProvider.overrideWithValue(repo)]));
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('search-field')), 'тепл');
    await settle(tester);
    expect(find.byKey(const ValueKey('card-d3')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-d1')), findsNothing);
  });

  test('мок live-поток не «оживляет» устаревшие и офлайн-устройства', () {
    fakeAsync((async) {
      final src = MockRealtimeSource();
      final ids = <String>{};
      src.events.listen((e) {
        if (e is TelemetryEvent) ids.add(e.point.deviceId);
      });
      src.setInterest({'d1', 'd2', 'd3', 'd4', 'd5', 'd6', 'd7', 'd8'});
      src.start();
      async.elapse(const Duration(seconds: 3));
      expect(ids, MockRealtimeSource.liveIds);
      src.dispose();
      async.flushMicrotasks();
    });
  });
}
