import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/features/ble/data/fake_ble_service.dart';
import 'package:mobile/features/provisioning/data/ble_provisioner.dart';
import 'package:mobile/features/provisioning/data/provisioning_api.dart';
import 'package:mobile/features/provisioning/presentation/add_device_screen.dart';
import 'package:mobile/features/provisioning/presentation/device_config_screen.dart';
import 'package:mobile/features/provisioning/presentation/provisioning_controller.dart';

import '../helpers.dart';
import 'provisioning_flow_test.dart' show MemoryKv, ScriptedApi, peripheral, qrRaw;

Widget _app(Widget child, List<Override> overrides) => ProviderScope(
      overrides: [
        secureStorageProvider.overrideWithValue(MemoryKv()),
        deviceRepositoryProvider.overrideWithValue(mockRepo()),
        currentUserProvider.overrideWithValue(owner),
        ...syncUiOverrides(),
        ...overrides,
      ],
      child: MaterialApp(home: child),
    );

Future<void> pumpUntil(WidgetTester t, Finder f, {int maxSteps = 100}) async {
  for (var i = 0; i < maxSteps && f.evaluate().isEmpty; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  expect(f, findsWidgets);
}

void main() {
  testWidgets('QR → Wi-Fi → неверный пароль: конкретный текст и кнопка «Изменить Wi-Fi»', (t) async {
    late FakePeripheral p;
    await t.runAsync(() async => p = await peripheral(outcome: FakeWifiOutcome.wrongPassword));
    await t.pumpWidget(_app(
      AddDeviceScreen(
        scanner: (onCode) => Center(
          child: ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onCode(qrRaw),
            child: const Text('scan'),
          ),
        ),
      ),
      [
        bleProvisionerProvider.overrideWithValue(BleProvisioner(
          ble: FakeBleService(peripherals: [p], scanLatency: const Duration(milliseconds: 50)),
          permissions: FakeBlePermissions(),
        )),
        provisioningApiProvider.overrideWithValue(ScriptedApi()),
      ],
    ));

    // чужой код — ошибка прямо на экране сканера
    await t.tap(find.byKey(const ValueKey('manual-entry')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('manual-qr')), 'https://example.com');
    await t.tap(find.byKey(const ValueKey('manual-qr-ok')));
    await t.pumpAndSettle();
    expect(find.textContaining('Это не QR-код устройства'), findsOneWidget);

    await t.tap(find.byKey(const ValueKey('fake-scan')));
    await t.pumpAndSettle();
    expect(find.text('Устройство ENV-1'), findsOneWidget);
    expect(find.textContaining('только Wi-Fi 2.4 ГГц'), findsOneWidget);

    await t.enterText(find.byKey(const ValueKey('wifi-ssid')), 'Home_5G');
    await t.pump();
    expect(find.textContaining('Похоже, это сеть 5 ГГц'), findsOneWidget);

    await t.enterText(find.byKey(const ValueKey('wifi-ssid')), 'MIoT-Lab');
    await t.enterText(find.byKey(const ValueKey('wifi-psk')), 'wrong-pass');
    await t.tap(find.byKey(const ValueKey('wifi-submit')));
    // cryptography (AES/HKDF) — настоящие async-операции: даём им реальное время
    for (var i = 0; i < 40 && find.byKey(const ValueKey('prov-error-title')).evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Неверный пароль Wi-Fi'), findsOneWidget);
    expect(find.textContaining('пароль Wi-Fi не подошёл'), findsOneWidget);
    expect(find.byKey(const ValueKey('prov-action-editWifi')), findsOneWidget);
    expect(find.textContaining('Что-то пошло не так'), findsNothing);

    await t.tap(find.byKey(const ValueKey('prov-action-editWifi')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('wifi-psk')), findsOneWidget);
  });

  testWidgets('конфигурация: Синхронизировано → Применяется… → Синхронизировано', (t) async {
    final api = MockProvisioningApi(applyDelay: const Duration(milliseconds: 1500));
    await t.pumpWidget(_app(const DeviceConfigScreen(deviceId: 'd1'), [
      provisioningApiProvider.overrideWithValue(api),
    ]));
    await pumpUntil(t, find.byKey(const ValueKey('sync-synced')));
    expect(find.text('Синхронизировано ✓'), findsOneWidget);

    await t.enterText(find.byKey(const ValueKey('cfg-interval')), '5');
    await t.ensureVisible(find.byKey(const ValueKey('cfg-save')));
    await t.tap(find.byKey(const ValueKey('cfg-save')));
    await pumpUntil(t, find.byKey(const ValueKey('sync-applying')));
    expect(find.text('Применяется…'), findsOneWidget);
    expect(find.text('Сейчас на устройстве: 10'), findsOneWidget, reason: 'до подтверждения — старое');

    await t.pump(const Duration(seconds: 2)); // устройство применило, опрос через 2 с
    await pumpUntil(t, find.byKey(const ValueKey('sync-synced')));
    expect(find.text('Сейчас на устройстве: 10'), findsNothing);
  });

  testWidgets('конфигурация: отказ устройства и offline', (t) async {
    final api = MockProvisioningApi(applyDelay: const Duration(milliseconds: 300));
    await t.pumpWidget(_app(const DeviceConfigScreen(deviceId: 'd1'), [
      provisioningApiProvider.overrideWithValue(api),
    ]));
    await pumpUntil(t, find.byKey(const ValueKey('sync-synced')));

    await t.enterText(find.byKey(const ValueKey('cfg-interval')), '1');
    await t.ensureVisible(find.byKey(const ValueKey('cfg-save')));
    await t.tap(find.byKey(const ValueKey('cfg-save')));
    await t.pump(const Duration(seconds: 3));
    await pumpUntil(t, find.byKey(const ValueKey('sync-rejected')));
    expect(find.text('Устройство не приняло настройку ⚠'), findsOneWidget);
    expect(find.textContaining('минимум 2 с'), findsOneWidget);

    api.deviceOnline = false;
    await t.enterText(find.byKey(const ValueKey('cfg-interval')), '30');
    await t.tap(find.byKey(const ValueKey('cfg-save')));
    await pumpUntil(t, find.byKey(const ValueKey('sync-queued')));
    expect(find.text('Будет применено при подключении ⏳'), findsOneWidget);
    await t.pumpWidget(const SizedBox()); // остановить опрос
  });
}
