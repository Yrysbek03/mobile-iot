import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/core/theme/app_theme.dart';
import 'package:mobile/features/auth/domain/auth_entities.dart';
import 'package:mobile/features/devices/data/datasources/mock_device_datasource.dart';
import 'package:mobile/features/devices/data/live_device_store.dart';
import 'package:mobile/features/devices/data/repositories_impl/mock_device_repository.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/sync/data/network_monitor.dart';
import 'package:mobile/features/sync/domain/conflicts.dart';
import 'package:mobile/features/sync/domain/outbox.dart';
import 'package:mobile/features/sync/presentation/sync_providers.dart';

const owner = User(id: 'u1', email: 'owner@test.io', role: UserRole.owner);
const viewer = User(id: 'u2', email: 'viewer@test.io', role: UserRole.viewer);

Device sampleDevice(
  String id,
  DeviceStatus status, {
  double? temp = 21.5,
  bool? actuatorOn,
  DateTime? lastSeen,
}) =>
    Device(
      id: id,
      name: 'Device $id',
      type: DeviceType.climate,
      status: status,
      lastSeen: lastSeen ?? DateTime.utc(2026, 10, 1, 11, 59),
      readings: {
        'temperature': MetricReading(metric: 'temperature', value: temp, unit: '°C'),
      },
      actuatorOn: actuatorOn,
    );

const mockJson = '''
[
 {"id":"d1","name":"Гостиная","type":"climate","status":"online","last_seen_offset_sec":5,
  "readings":{"temperature":{"value":22.4,"unit":"°C"}}},
 {"id":"d2","name":"Спальня","type":"climate","status":"stale","last_seen_offset_sec":600,
  "readings":{"temperature":{"value":20.1,"unit":"°C"}}},
 {"id":"d3","name":"Теплица","type":"sensor","status":"offline","last_seen_offset_sec":86400,
  "readings":{"temperature":{"value":null,"unit":"°C"}}},
 {"id":"d4","name":"Новое","type":"x","status":"maintenance","readings":{}},
 {"id":"d5","name":"Насос","type":"relay","status":"online","last_seen_offset_sec":3,
  "readings":{"power":{"value":120,"unit":"W"}},"actuator_on":true}
]''';

MockDeviceRepository mockRepo({
  MockFailMode mode = MockFailMode.none,
  Duration delay = Duration.zero,
  String json = mockJson,
}) =>
    MockDeviceRepository(
      datasource: MockDeviceDatasource(() async => json),
      delay: delay,
      failMode: mode,
      store: LiveDeviceStore(throttleEnabled: false),
    );

/// Lab 12: UI очереди/сети без БД и плагинов — «сеть есть, очередь пуста».
/// Тесты самого offline-UI подменяют эти провайдеры своими значениями.
List<Override> syncUiOverrides({
  NetworkState net = NetworkState.online,
  OutboxEntry? latest,
  int pending = 0,
  DateTime? lastSync,
  ConfigConflict? conflict,
}) =>
    [
      networkStateProvider.overrideWith((ref) => Stream.value(net)),
      latestOutboxProvider.overrideWith((ref, id) => Stream.value(latest)),
      outboxPendingCountProvider.overrideWith((ref) => Stream.value(pending)),
      lastSyncProvider.overrideWith((ref) => Stream.value(lastSync)),
      clockTickProvider.overrideWith((ref) => const Stream.empty()),
      configConflictProvider.overrideWith((ref, id) => Stream.value(conflict)),
    ];

/// Обёртка для widget-тестов: подменяем репозиторий и пользователя
/// через overrides ProviderScope (DI без моков платформы).
Widget wrapApp(
  Widget child, {
  List<Override> overrides = const [],
  User user = owner,
  ThemeData? theme,
}) =>
    ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(user),
        realtimeSourceProvider.overrideWithValue(null),
        ...syncUiOverrides(),
        ...overrides,
      ],
      child: MaterialApp(
        theme: theme ?? AppTheme.light(),
        home: Scaffold(body: child),
      ),
    );

// ------------------------------------------------------------ dio fakes

class FakeAdapter implements HttpClientAdapter {
  FakeAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions o) handler;
  final List<RequestOptions> requests = [];

  int get calls => requests.length;

  @override
  Future<ResponseBody> fetch(
      RequestOptions o, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) {
    requests.add(o);
    return handler(o);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody jsonBody(int status, Object? body, {Map<String, String> headers = const {}}) =>
    ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      status,
      headers: {
        if (body != null) Headers.contentTypeHeader: [Headers.jsonContentType],
        for (final e in headers.entries) e.key: [e.value],
      },
    );
