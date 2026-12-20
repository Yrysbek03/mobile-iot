import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/theme/app_theme.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/presentation/widgets/device_card.dart';
import 'package:mobile/features/devices/presentation/widgets/grid_helpers.dart';
import 'package:mobile/features/devices/presentation/widgets/status_badge.dart';

import '../helpers.dart';

final now = DateTime.utc(2026, 10, 1, 12);

Widget card(Device d) => wrapApp(
      Center(
        child: SizedBox(width: 220, height: 220, child: DeviceCard(device: d, now: now)),
      ),
    );

void main() {
  for (final s in DeviceStatus.values) {
    testWidgets('статус ${s.name}: цвет + иконка + текст', (tester) async {
      await tester.pumpWidget(card(sampleDevice('d1', s)));
      expect(find.text(statusLabel(s)), findsOneWidget);
      // иконку ищем внутри бейджа статуса: та же иконка (часы) может быть у «возраста данных»
      final icon = tester.widget<Icon>(find.descendant(
          of: find.byType(StatusBadge), matching: find.byIcon(statusIcon(s))));
      expect(icon.color, StatusColors.light.of(s));
    });
  }

  testWidgets('нет данных -> «—», а не 0', (tester) async {
    await tester.pumpWidget(card(sampleDevice('d1', DeviceStatus.offline, temp: null)));
    expect(find.text('—'), findsOneWidget);
    expect(find.textContaining('0.0'), findsNothing);
  });

  testWidgets('возраст данных отображается', (tester) async {
    await tester.pumpWidget(card(sampleDevice('d1', DeviceStatus.online,
        lastSeen: now.subtract(const Duration(minutes: 3)))));
    expect(find.text('3 мин назад'), findsOneWidget);
  });

  testWidgets('textScaler 2.0 — без overflow в ячейке сетки', (tester) async {
    tester.view.physicalSize = const Size(400 * 3, 900 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrapApp(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2)),
        child: Builder(
          builder: (context) => SizedBox(
            width: 200,
            height: cardExtent(context),
            child: DeviceCard(
              device: sampleDevice('d1', DeviceStatus.stale, actuatorOn: true),
              now: now,
            ),
          ),
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
  });

  test('breakpoints колонок: 2/3/4/6', () {
    expect(columnsForWidth(390), 2);
    expect(columnsForWidth(700), 3);
    expect(columnsForWidth(1000), 4);
    expect(columnsForWidth(1400), 6);
  });
}
