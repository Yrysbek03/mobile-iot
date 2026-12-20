import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/metrics/latency_recorder.dart';
import 'package:mobile/core/network/backoff.dart';
import 'package:mobile/features/ble/data/ble_local_device_repository.dart';
import 'package:mobile/features/ble/data/ble_telemetry_source.dart';
import 'package:mobile/features/ble/data/fake_ble_service.dart';
import 'package:mobile/features/ble/data/secure_envelope.dart';
import 'package:mobile/features/ble/domain/ble_link_fsm.dart';
import 'package:mobile/features/ble/domain/ble_service.dart';
import 'package:mobile/features/ble/domain/fragmenter.dart';
import 'package:mobile/features/ble/domain/gatt_profile.dart';
import 'package:mobile/features/devices/data/live_device_store.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';

final key = List<int>.generate(32, (i) => i);

const scanHit = BleScanResult(remoteId: 'FA:KE:00:00:00:01', name: 'MIoT-EnvSensor', rssi: -58);

FakePeripheral peripheral({int maxMtu = 247, List<int>? commandKey}) => FakePeripheral(
      maxMtu: maxMtu,
      commandKey: commandKey ?? key,
      notifyEvery: const Duration(milliseconds: 20),
      connectDelay: const Duration(milliseconds: 5),
      execDelay: const Duration(milliseconds: 5),
    );

BleTelemetrySource source(
  FakeBleService ble, {
  FakeBlePermissions? perms,
  List<int>? commandKey,
  LatencyRecorder? commandLatency,
  LatencyRecorder? firstValue,
}) =>
    BleTelemetrySource(
      ble: ble,
      permissions: perms ?? FakeBlePermissions(),
      commandKey: commandKey ?? key,
      commandLatency: commandLatency,
      firstValueLatency: firstValue,
      backoff: Backoff(base: const Duration(milliseconds: 5), max: const Duration(milliseconds: 20)),
      gatt133Pause: const Duration(milliseconds: 5),
      connectTimeout: const Duration(milliseconds: 300),
      commandTimeout: const Duration(seconds: 2),
    );

DeviceCommand relay(String deviceId, bool on, {String id = '11111111-2222-3333-4444-555555555555'}) =>
    DeviceCommand(
      commandId: id,
      deviceId: deviceId,
      name: 'set_power',
      params: {'on': on},
      createdAt: DateTime.utc(2026, 11, 10),
    );

void main() {
  group('подключение и телеметрия', () {
    test('connect -> discovery -> notify: температура и влажность декодированы', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final first = LatencyRecorder();
      final src = source(ble, firstValue: first);
      final events = <RealtimeEvent>[];
      src.events.listen(events.add);

      await src.connectTo(scanHit);
      expect(src.currentStatus, ConnectionStatus.connected);
      expect(src.linkState.value, BleLinkState.ready);

      final info = src.deviceInfo.value!;
      expect(info.serial, 'MIOT-ENV-0001'); // идентичность — серийник, не MAC
      expect(info.manufacturer, 'MIoT Lab');
      expect(info.firmware, '1.4.2-fake');
      expect(info.batteryPercent, 87);
      expect(info.mtu, 185); // согласован запрошенный MTU

      await Future<void>.delayed(const Duration(milliseconds: 80));
      final points = events.whereType<TelemetryEvent>().map((e) => e.point).toList();
      final temp = points.firstWhere((x) => x.metric == 'temperature');
      final hum = points.firstWhere((x) => x.metric == 'humidity');
      expect(temp.deviceId, 'MIOT-ENV-0001');
      expect(temp.unit, '°C');
      expect(temp.value, inInclusiveRange(21.0, 24.0)); // не 2250 и не -138
      expect(hum.value, inInclusiveRange(38.0, 44.0));
      expect(points.any((x) => x.metric == 'battery' && x.value == 87), isTrue);
      expect(p.cccdWrites, 3); // temperature, humidity, result — setNotifyValue(true)
      expect(first.count, 1);

      await src.dispose();
      await ble.dispose();
    });

    test('Android GATT 133: две неудачи, третья попытка успешна', () async {
      final p = peripheral()..failConnects = 2;
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await src.connectTo(scanHit);
      expect(src.currentStatus, ConnectionStatus.connected);
      expect(p.connects, 1);
      expect(src.stats.reconnects, 2);
      await src.dispose();
      await ble.dispose();
    });

    test('ретраи исчерпаны -> BleException, состояние failed, без утечки соединения', () async {
      final p = peripheral()..failConnects = 10;
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await expectLater(
        src.connectTo(scanHit),
        throwsA(isA<BleException>().having((e) => e.isGatt133, 'gatt133', isTrue)),
      );
      expect(src.linkState.value, BleLinkState.failed);
      expect(src.currentStatus, ConnectionStatus.disconnected);
      expect(src.lastError, isNotNull);
      expect(p.activeConnections, 0);
      await src.dispose();
      await ble.dispose();
    });

    test('чужое устройство без сервиса 0x181A — profileMismatch без повторов', () async {
      final p = _NoEnvPeripheral();
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await expectLater(
        src.connectTo(scanHit),
        throwsA(isA<BleException>().having((e) => e.code, 'code', BleErrorCode.profileMismatch)),
      );
      expect(p.connects, 1); // не ретраим то, что повтором не лечится
      expect(p.activeConnections, 0);
      await src.dispose();
      await ble.dispose();
    });
  });

  group('разрешения и адаптер', () {
    test('denied -> запрос -> granted: подключение продолжается', () async {
      final ble = FakeBleService(peripherals: [peripheral()]);
      final perms = FakeBlePermissions(
        current: BlePermissionStatus.denied,
        afterRequest: BlePermissionStatus.granted,
      );
      final src = source(ble, perms: perms);
      await src.connectTo(scanHit);
      expect(perms.requests, 1);
      expect(src.currentStatus, ConnectionStatus.connected);
      await src.dispose();
      await ble.dispose();
    });

    test('отказ в диалоге -> permissionDenied, состояние needPermission', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final perms = FakeBlePermissions(current: BlePermissionStatus.denied);
      final src = source(ble, perms: perms);
      await expectLater(
        src.connectTo(scanHit),
        throwsA(isA<BleException>().having((e) => e.code, 'code', BleErrorCode.permissionDenied)),
      );
      expect(src.linkState.value, BleLinkState.needPermission);
      expect(p.connects, 0); // до радио дело не дошло
      await src.dispose();
      await ble.dispose();
    });

    test('permanentlyDenied: диалог не показывается, код — «открыть настройки»', () async {
      final ble = FakeBleService(peripherals: [peripheral()]);
      final perms = FakeBlePermissions(current: BlePermissionStatus.permanentlyDenied);
      final src = source(ble, perms: perms);
      await expectLater(
        src.connectTo(scanHit),
        throwsA(isA<BleException>()
            .having((e) => e.code, 'code', BleErrorCode.permissionPermanentlyDenied)
            .having((e) => e.userMessage, 'text', contains('настройках'))),
      );
      expect(perms.requests, 0); // повторно не дёргаем систему
      expect(src.linkState.value, BleLinkState.needPermission);
      await src.dispose();
      await ble.dispose();
    });

    test('адаптер выключен -> adapterOff; после включения — автоподключение', () async {
      final ble = FakeBleService(peripherals: [peripheral()], adapter: BleAdapterState.off);
      final src = source(ble);
      await expectLater(
        src.connectTo(scanHit),
        throwsA(isA<BleException>().having((e) => e.code, 'code', BleErrorCode.adapterOff)),
      );
      expect(src.linkState.value, BleLinkState.adapterOff);

      ble.setAdapter(BleAdapterState.on);
      await src.linkState.firstWhere((s) => s == BleLinkState.ready).timeout(const Duration(seconds: 2));
      expect(src.currentStatus, ConnectionStatus.connected);
      await src.dispose();
      await ble.dispose();
    });
  });

  group('команды', () {
    test('MTU 185: команда реле — одна запись, ack, состояние реле обновлено', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final latency = LatencyRecorder();
      final src = source(ble, commandLatency: latency);
      await src.connectTo(scanHit);
      final statuses = <StatusEvent>[];
      src.events.where((e) => e is StatusEvent).cast<StatusEvent>().listen(statuses.add);

      final phases = await src.send(relay('MIOT-ENV-0001', true)).map((u) => u.phase).toList();
      expect(phases, [CommandPhase.sending, CommandPhase.sent, CommandPhase.acked]);
      expect(p.relayOn, isTrue);
      expect(p.writes, 1);
      expect(p.executed.single['name'], 'relay');
      expect(latency.count, 1);
      await Future<void>.delayed(Duration.zero);
      expect(statuses.last.relayOn, isTrue);
      await src.dispose();
      await ble.dispose();
    });

    test('MTU 23: та же команда фрагментируется на несколько записей', () async {
      final p = peripheral(maxMtu: 23);
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await src.connectTo(scanHit);
      expect(src.deviceInfo.value!.mtu, 23);

      final last = await src.send(relay('MIOT-ENV-0001', true)).last;
      expect(last.phase, CommandPhase.acked);
      expect(p.writes, greaterThan(2)); // > 20 байт -> несколько кадров
      expect(p.relayOn, isTrue);
      await src.dispose();
      await ble.dispose();
    });

    test('две команды подряд не накладываются (очередь записей)', () async {
      final p = peripheral(maxMtu: 23);
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await src.connectTo(scanHit);
      final results = await Future.wait([
        src.send(relay('MIOT-ENV-0001', true, id: 'aaaaaaaa-0000-0000-0000-000000000001')).last,
        src.send(relay('MIOT-ENV-0001', false, id: 'bbbbbbbb-0000-0000-0000-000000000002')).last,
      ]);
      // без очереди fake вернул бы «GATT busy», как стек Android
      expect(results.map((r) => r.phase), everyElement(CommandPhase.acked));
      expect(p.executed.length, 2);
      await src.dispose();
      await ble.dispose();
    });

    test('нет соединения -> failed сразу, без ожидания таймаута', () async {
      final ble = FakeBleService(peripherals: [peripheral()]);
      final src = source(ble);
      final last = await src.send(relay('MIOT-ENV-0001', true)).last;
      expect(last.phase, CommandPhase.failed);
      expect(last.message, contains('соединения'));
      await src.dispose();
      await ble.dispose();
    });

    test('неверный ключ: устройство отклоняет команду, реле не переключается', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble, commandKey: List<int>.filled(32, 9));
      await src.connectTo(scanHit);
      final updates = await src.send(relay('MIOT-ENV-0001', true)).toList();
      // ответ устройства зашифрован другим ключом и не содержит id команды —
      // подтверждения нет; «выполнено» не показываем
      expect(updates.map((u) => u.phase), isNot(contains(CommandPhase.acked)));
      expect(p.relayOn, isFalse);
      expect(p.executed, isEmpty);
      await src.dispose();
      await ble.dispose();
    });

    test('replay: перехваченный кадр команды повторно не исполняется', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final conn = await ble.connect(p.remoteId);
      await conn.requestMtu(185);
      final results = await conn.subscribe(GattUuids.commandService, GattUuids.resultTx);
      final env = SecureEnvelope(key);
      final answers = <Map<String, Object?>>[];
      final sub = results.listen((frame) async {
        final opened = await env.open(Reassembler().add(frame)!,
            direction: EnvelopeDirection.deviceToApp);
        answers.add(Map<String, Object?>.from(jsonDecode(utf8.decode(opened.payload)) as Map));
      });

      final sealed = await env.seal(
        utf8.encode(jsonEncode({'id': 'c0ffee01', 'name': 'relay', 'on': true})),
        direction: EnvelopeDirection.appToDevice,
        counter: 1000,
      );
      final frame = Fragmenter.split(sealed, mtu: 185).single;
      await conn.write(GattUuids.commandService, GattUuids.commandRx, frame);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      p.relayOn = false; // «злоумышленник» хочет включить снова тем же кадром
      await conn.write(GattUuids.commandService, GattUuids.commandRx, frame);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(p.executed.length, 1);
      expect(p.replaysRejected, 1);
      expect(p.relayOn, isFalse);
      expect(answers.last, containsPair('err', 'replay'));
      await sub.cancel();
      await conn.disconnect();
      await ble.dispose();
    });

    test('открытая команда на устройство с ключом отклоняется (нет downgrade)', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble, commandKey: null);
      // источник без ключа шлёт конверт версии 0 — устройство обязано отказать
      final plain = BleTelemetrySource(
        ble: ble,
        permissions: FakeBlePermissions(),
        commandTimeout: const Duration(milliseconds: 300),
      );
      await plain.connectTo(scanHit);
      final updates = await plain.send(relay('MIOT-ENV-0001', true)).toList();
      expect(updates.map((u) => u.phase), isNot(contains(CommandPhase.acked)));
      expect(p.relayOn, isFalse);
      await plain.dispose();
      await src.dispose();
      await ble.dispose();
    });
  });

  group('потеря связи и закрытие', () {
    test('обрыв -> offline + backoff -> автопереподключение -> снова данные', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      final statuses = <ConnectionStatus>[];
      final events = <RealtimeEvent>[];
      src.status.listen(statuses.add);
      src.events.listen(events.add);
      await src.connectTo(scanHit);

      p.dropLink(); // «отошли на 15 м»
      await src.status.firstWhere((s) => s == ConnectionStatus.backoff).timeout(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero); // события и статус — разные потоки
      expect(
        events.whereType<StatusEvent>().any((e) => e.status == DeviceStatus.offline),
        isTrue,
      );

      await src.status
          .firstWhere((s) => s == ConnectionStatus.connected)
          .timeout(const Duration(seconds: 2));
      events.clear();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(events.whereType<TelemetryEvent>(), isNotEmpty);
      expect(p.connects, 2);
      expect(statuses, containsAllInOrder([
        ConnectionStatus.connecting,
        ConnectionStatus.connected,
        ConnectionStatus.backoff,
        ConnectionStatus.connecting,
        ConnectionStatus.connected,
      ]));
      await src.dispose();
      await ble.dispose();
    });

    test('команда в момент обрыва завершается failed, а не висит', () async {
      final p = FakePeripheral(
        commandKey: key,
        connectDelay: const Duration(milliseconds: 5),
        execDelay: const Duration(milliseconds: 300),
      );
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await src.connectTo(scanHit);
      final done = src.send(relay('MIOT-ENV-0001', true)).last;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      p.dropLink();
      final last = await done.timeout(const Duration(seconds: 1));
      expect(last.phase, CommandPhase.failed);
      await src.dispose();
      await ble.dispose();
    });

    test('stop(): соединение закрыто, подписки освобождены, реконнекта нет', () async {
      final p = peripheral();
      final ble = FakeBleService(peripherals: [p]);
      final src = source(ble);
      await src.connectTo(scanHit);
      expect(p.activeConnections, 1);

      await src.stop();
      expect(p.activeConnections, 0);
      expect(src.currentStatus, ConnectionStatus.disconnected);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(p.connects, 1); // сами отключились — onLost не запускает reconnect

      await src.start(); // вернулись из фона: устройство запомнено
      await src.status.firstWhere((s) => s == ConnectionStatus.connected).timeout(const Duration(seconds: 1));
      expect(p.connects, 2);
      await src.dispose();
      expect(p.activeConnections, 0);
      await ble.dispose();
    });
  });

  test('репозиторий «Локально»: устройство и показания доходят до стора без backend', () async {
    final p = peripheral();
    final ble = FakeBleService(peripherals: [p]);
    final src = source(ble);
    final repo = BleLocalDeviceRepository(
      source: src,
      store: LiveDeviceStore(throttleEnabled: false),
    );
    final snapshots = <DevicesSnapshot>[];
    final sub = repo.watchDevices().listen(snapshots.add);
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last.devices, isEmpty); // ещё не подключены — пустой список, не ошибка

    await src.connectTo(scanHit);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final d = snapshots.last.devices.single;
    expect(d.id, 'MIOT-ENV-0001');
    expect(d.status, DeviceStatus.online);
    expect(d.readings.keys, containsAll(['temperature', 'humidity', 'battery']));
    expect(d.hasActuator, isTrue);

    final last = await repo.sendCommand(relay(d.id, true)).last;
    expect(last.phase, CommandPhase.acked);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(snapshots.last.devices.single.actuatorOn, isTrue);

    final now = DateTime.now().toUtc();
    final page = await repo.getTelemetry(TelemetryQuery(
      deviceId: d.id,
      metric: 'temperature',
      from: now.subtract(const Duration(minutes: 1)),
      to: now.add(const Duration(minutes: 1)),
      limit: 2,
    ));
    expect(page.items.length, 2);
    expect(page.hasMore, isTrue);

    await sub.cancel();
    await repo.dispose();
    await src.dispose();
    await ble.dispose();
  });
}

class _NoEnvPeripheral extends FakePeripheral {
  _NoEnvPeripheral() : super(connectDelay: const Duration(milliseconds: 5));

  @override
  Map<String, List<String>> get services => {
        GattUuids.batteryService: [GattUuids.batteryLevel],
      };
}
