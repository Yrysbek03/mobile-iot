// Golden-тест карточки: 4 статуса x 2 темы.
// Первый запуск (создать эталоны):  flutter test --update-goldens test/golden
// Дальше: flutter test test/golden — сравнивает пиксели с эталоном.
// Эталоны сняты на macOS; на Linux шрифты растеризуются иначе (CI: 4,85 % пикселей) —
// поэтому тег golden, а CI запускает тесты с --exclude-tags golden.
@Tags(['golden'])
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/core/theme/app_theme.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/presentation/widgets/device_card.dart';

import '../helpers.dart';

void main() {
  final now = DateTime.utc(2026, 10, 1, 12);

  for (final (name, theme) in [('light', AppTheme.light()), ('dark', AppTheme.dark())]) {
    testWidgets('DeviceCard golden — $name', (tester) async {
      tester.view.physicalSize = const Size(960, 260);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider.overrideWithValue(owner),
          realtimeSourceProvider.overrideWithValue(null),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          home: Scaffold(
            body: RepaintBoundary(
              key: const ValueKey('golden'),
              child: Row(
                children: [
                  for (final s in DeviceStatus.values)
                    SizedBox(
                      width: 240,
                      height: 240,
                      child: DeviceCard(
                        device: sampleDevice('d-${s.name}', s,
                            temp: s == DeviceStatus.offline ? null : 21.5,
                            actuatorOn: s == DeviceStatus.online ? true : null),
                        now: now,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      await expectLater(
        find.byKey(const ValueKey('golden')),
        matchesGoldenFile('goldens/device_card_$name.png'),
      );
    });
  }
}
