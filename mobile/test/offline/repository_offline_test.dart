// Lab 12, п. 3–4: DeviceRepositoryImpl поверх drift — pull и live-поток пишут
// в БД, UI читает watch(); команда без сети уходит в очередь.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/network/interceptors.dart';
import 'package:mobile/features/devices/data/datasources/device_remote_datasource.dart';
import 'package:mobile/features/devices/data/repositories_impl/device_repository_impl.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';
import 'package:mobile/features/sync/data/drift_device_store.dart';
import 'package:mobile/features/sync/data/drift_sync_local.dart';
import 'package:mobile/features/sync/data/sync_engine.dart';
import 'package:mobile/features/sync/domain/outbox.dart';

import '../helpers.dart';
import 'fakes.dart';

class FakeRealtime implements RealtimeSource {
  final _events = StreamController<RealtimeEvent>.broadcast();
  void emit(RealtimeEvent e) => _events.add(e);

  @override
  Stream<RealtimeEvent> get events => _events.stream;
  @override
  Stream<ConnectionStatus> get status => const Stream.empty();
  @override
  ConnectionStatus get currentStatus => ConnectionStatus.connected;
  @override
  RealtimeStats get stats => RealtimeStats();
  @override
  String? get lastError => null;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  void setInterest(Set<String> deviceIds) {}
  @override
  Future<void> dispose() => _events.close();
}

void main() {
  late SyncHarness h;
  late FakeRealtime rt;
  late DeviceRepositoryImpl repo;

  setUp(() {
    h = SyncHarness();
    rt = FakeRealtime();
    final dio = createDio(baseUrl: 'http://test', adapter: FakeAdapter((o) async => jsonBody(200, {'items': []})));
    repo = DeviceRepositoryImpl(remote: DeviceRemoteDataSource(dio), realtime: rt, store: h.devices, sync: h.engine);
  });
  tearDown(() async {
    await repo.dispose();
    await rt.dispose();
    await h.dispose();
  });

  test('pull (/sync) → drift → watchDevices; live-точка WS → та же таблица', () async {
    h.remote.pages.add(page(devices: [serverDevice('dev-000', name: 'Гостиная')]));
    final snaps = <DevicesSnapshot>[];
    final sub = repo.watchDevices().listen(snaps.add);
    await repo.refresh();
    await pumpUntil(() => snaps.any((s) => s.devices.isNotEmpty));
    expect(snaps.last.devices.single.name, 'Гостиная');
    expect(snaps.last.fromCache, isFalse);

    rt.emit(TelemetryEvent(TelemetryPoint(
        deviceId: 'dev-000', metric: 'temperature', value: 23.4, unit: '°C', ts: DateTime.now().toUtc())));
    await pumpUntil(() => snaps.last.devices.single.readings['temperature']?.value == 23.4);
    final rows = await h.db.select(h.db.cachedDevices).get();
    expect(rows.single.readingsJson, contains('23.4'), reason: 'источник для UI — БД, а не память');
    await sub.cancel();
  });

  test('нет сети: refresh падает, но список из кеша остаётся с fromCache', () async {
    h.remote.pages.add(page(devices: [serverDevice('dev-000')]));
    await repo.refresh();
    h.remote.pullError = network;
    await expectLater(repo.refresh(), throwsA(anything));
    final s = await repo.watchDevices().firstWhere((s) => s.fromCache);
    expect(s.devices.single.id, 'dev-000');
  });

  test('холодный старт с кешем → pull без изменений снимает «показаны сохранённые»', () async {
    h.remote.pages.add(page(devices: [serverDevice('dev-000')]));
    await repo.refresh();
    // «перезапуск»: новый store на той же БД — сначала кеш (fromCache)
    final store2 = DriftDeviceStore(h.db, throttleEnabled: false, flushDelay: Duration.zero);
    final engine2 = SyncEngine(
        remote: h.remote, outbox: h.outbox, local: DriftSyncLocal(h.db, store2), autoSchedule: false);
    expect((await store2.watch().first).fromCache, isTrue);
    h.remote.pages.add(page(cursor: 'c2')); // по курсору: ничего не изменилось
    final r = await engine2.sync();
    expect(r.pulledDevices, 0);
    expect((await store2.watch().first).fromCache, isFalse);
    await engine2.dispose();
    await store2.dispose();
  });

  test('команда без сети → фаза queued «Будет отправлено…», запись в outbox', () async {
    h.remote.onCommand = (_, _) => throw network;
    final cmd = DeviceCommand(
        commandId: 'c-1', deviceId: 'dev-000', name: 'set_power', params: {'on': true}, createdAt: DateTime.now().toUtc());
    final phases = await repo.sendCommand(cmd).map((u) => u.phase).toList();
    expect(phases, [CommandPhase.sending, CommandPhase.queued]);
    final e = (await h.outbox.byId('c-1'))!;
    expect((e.status, e.type), (OutboxStatus.queued, 'relay'));
    expect(e.payload['params'], {'on': true});
  });

  test('команда онлайн → sending → sent → acked (ack пришёл в pull)', () async {
    final cmd = DeviceCommand(
        commandId: 'c-2', deviceId: 'dev-000', name: 'set_power', params: {'on': false}, createdAt: DateTime.now().toUtc());
    final phases = <CommandPhase>[];
    final done = repo.sendCommand(cmd).map((u) => u.phase).forEach(phases.add);
    await pumpUntil(() => phases.contains(CommandPhase.sent));
    h.remote.pages.add(page(commands: [{'command_id': 'c-2', 'status': 'acked'}]));
    await h.engine.sync();
    await done;
    expect(phases, [CommandPhase.sending, CommandPhase.sent, CommandPhase.acked]);
  });
}

Future<void> pumpUntil(bool Function() ok, {Duration timeout = const Duration(seconds: 3)}) async {
  final sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsed > timeout) throw TimeoutException('условие не выполнилось');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
