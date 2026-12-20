import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';

import '../../../core/errors/app_failure.dart';
import '../../../core/network/api_error_mapper.dart';
import '../../../core/network/api_paths.dart';
import '../domain/device_config.dart';
import '../domain/device_qr.dart';
import '../domain/provisioning_models.dart';

/// Ошибка claim с машиночитаемым кодом backend (`detail.code`).
class ClaimFailure implements Exception {
  const ClaimFailure(this.code, {this.status, this.retryAfter, this.message});
  final String code;
  final int? status;
  final Duration? retryAfter;
  final String? message;

  /// Устройство ещё подключается — повторяем, пока не истечёт окно 90 с.
  bool get retryable => code == 'device_offline' || code == 'network';

  ProvisioningError get error => switch (code) {
    'already_claimed' => ProvisioningError.alreadyClaimed,
    'claim_expired' => ProvisioningError.claimExpired,
    'invalid_claim' => ProvisioningError.invalidClaim,
    'rate_limited' => ProvisioningError.rateLimited,
    'device_offline' => ProvisioningError.deviceTimeout,
    'network' => ProvisioningError.network,
    'unauthorized' => ProvisioningError.sessionExpired,
    _ => ProvisioningError.unknown,
  };

  @override
  String toString() => 'ClaimFailure($code, HTTP $status)';
}

abstract interface class ProvisioningApi {
  Future<ClaimedDevice> claim({
    required String deviceId,
    required String claimSecret,
    required String pop,
    String? name,
    String? room,
  });

  /// Переименовать/перенести сразу после claim (экран успеха).
  Future<DeviceConfigState> patchConfig(String deviceId, ConfigPatch patch);
  Future<DeviceConfigState> getConfig(String deviceId);
  Future<UnclaimResult> unclaim(String deviceId);
}

class RestProvisioningApi implements ProvisioningApi {
  RestProvisioningApi(this._dio, [this._mapper = const ApiErrorMapper()]);
  final Dio _dio;
  final ApiErrorMapper _mapper;

  @override
  Future<ClaimedDevice> claim({
    required String deviceId,
    required String claimSecret,
    required String pop,
    String? name,
    String? room,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        ApiPaths.claim,
        data: {'device_id': deviceId, 'claim_secret': claimSecret, 'pop': pop, 'name': ?name, 'room': ?room},
      );
      return ClaimedDevice.fromJson(res.data ?? const {});
    } on DioException catch (e) {
      final r = e.response;
      if (r == null) throw const ClaimFailure('network');
      final body = r.data;
      final detail = body is Map ? body['detail'] : null;
      final code = detail is Map ? '${detail['code']}' : null;
      if (r.statusCode == 401) throw const ClaimFailure('unauthorized', status: 401);
      throw ClaimFailure(
        code ?? 'http_${r.statusCode}',
        status: r.statusCode,
        retryAfter: ApiErrorMapper.parseRetryAfter(r.headers.value('retry-after')),
        message: detail is Map ? detail['message'] as String? : '$detail',
      );
    }
  }

  Future<T> _guard<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on DioException catch (e) {
      throw _mapper.map(e);
    }
  }

  @override
  Future<DeviceConfigState> getConfig(String deviceId) => _guard(() async {
    final r = await _dio.get<Map<String, dynamic>>(ApiPaths.config(deviceId));
    return DeviceConfigState.fromJson(r.data ?? const {});
  });

  @override
  Future<DeviceConfigState> patchConfig(String deviceId, ConfigPatch patch) => _guard(() async {
    final r = await _dio.patch<Map<String, dynamic>>(ApiPaths.config(deviceId), data: patch.toJson());
    return DeviceConfigState.fromJson(r.data ?? const {});
  });

  @override
  Future<UnclaimResult> unclaim(String deviceId) => _guard(() async {
    final r = await _dio.delete<Map<String, dynamic>>(ApiPaths.unclaim(deviceId));
    final j = r.data ?? const {};
    return UnclaimResult(
      transferQr: '${j['transfer_qr']}',
      expiresAt: DateTime.parse('${j['transfer_expires_at']}'),
      resetHint: '${j['factory_reset_hint'] ?? ''}',
    );
  });
}

/// Backend в памяти для USE_MOCK и тестов: те же коды ошибок, что у FastAPI,
/// и «устройство», которое применяет конфигурацию с задержкой.
class MockProvisioningApi implements ProvisioningApi {
  MockProvisioningApi({
    this.onlineAfter = 2,
    this.applyDelay = const Duration(milliseconds: 1200),
    this.minInterval = 2,
  });

  /// Сколько первых claim ответят device_offline (устройство «подключается»).
  int onlineAfter;
  final Duration applyDelay;
  final int minInterval;
  int claims = 0;

  /// device_id -> состояние; [claimedElsewhere] — привязаны «к другому аккаунту».
  final Map<String, MockDeviceTwin> devices = {};
  final Set<String> claimedElsewhere = {};
  final Set<String> expired = {};
  bool deviceOnline = true;
  final _rnd = Random(3);

  @override
  Future<ClaimedDevice> claim({
    required String deviceId,
    required String claimSecret,
    required String pop,
    String? name,
    String? room,
  }) async {
    claims++;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (claimedElsewhere.contains(deviceId)) throw const ClaimFailure('already_claimed', status: 409);
    if (expired.contains(deviceId)) throw const ClaimFailure('claim_expired', status: 410);
    if (devices.containsKey(deviceId)) return devices[deviceId]!.asClaimed(deviceId);
    if (claims <= onlineAfter) throw const ClaimFailure('device_offline', status: 409);
    final d = MockDeviceTwin(
      name ?? 'Датчик климата ${deviceId.substring(deviceId.length - 4).toUpperCase()}',
      room,
    );
    d.desired = {'telemetry_interval': 10, 'version': 1};
    d.reported = {'telemetry_interval': 10, 'version': 1};
    devices[deviceId] = d;
    return d.asClaimed(deviceId);
  }

  MockDeviceTwin _get(String id) => devices.putIfAbsent(
    id,
    () => MockDeviceTwin('Устройство $id', null)
      ..desired = {'telemetry_interval': 10, 'version': 1}
      ..reported = {'telemetry_interval': 10, 'version': 1},
  );

  @override
  Future<DeviceConfigState> getConfig(String deviceId) async {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    return _get(deviceId).state(deviceOnline);
  }

  @override
  Future<DeviceConfigState> patchConfig(String deviceId, ConfigPatch patch) async {
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final d = _get(deviceId);
    if (patch.name != null) d.name = patch.name!;
    if (patch.setRoom) d.room = patch.room;
    final next = Map<String, dynamic>.from(d.desired);
    if (patch.telemetryInterval != null) next['telemetry_interval'] = patch.telemetryInterval;
    if (patch.thresholdLow != null) next['threshold_low'] = patch.thresholdLow;
    if (patch.thresholdHigh != null) next['threshold_high'] = patch.thresholdHigh;
    for (final k in patch.clear) {
      next.remove(k);
    }
    final lo = next['threshold_low'] as num?, hi = next['threshold_high'] as num?;
    if (lo != null && hi != null && lo >= hi) {
      throw const ValidationFailure(
        debugMessage: 'threshold_order',
        fieldErrors: {'threshold_high': 'Нижний порог должен быть меньше верхнего'},
      );
    }
    final changed = [
      'telemetry_interval',
      'threshold_low',
      'threshold_high',
    ].any((k) => next[k] != d.desired[k]);
    if (changed) {
      final v = d.desiredVersion + 1;
      d.desired = {...next, 'version': v};
      d.desiredAt = DateTime.now();
      if (deviceOnline) {
        unawaited(
          Future<void>.delayed(applyDelay, () {
            if (d.desiredVersion != v || !deviceOnline) return;
            final interval = (d.desired['telemetry_interval'] as num?) ?? 10;
            d.reported = interval < minInterval
                ? {...d.reported, 'rejected_version': v, 'error': 'interval_out_of_range'}
                : Map<String, dynamic>.from(d.desired);
          }),
        );
      }
    }
    return d.state(deviceOnline);
  }

  @override
  Future<UnclaimResult> unclaim(String deviceId) async {
    await Future<void>.delayed(const Duration(milliseconds: 150));
    devices.remove(deviceId);
    final secret = List.generate(22, (_) => 'abcdefghijkmnpqrstuvwxyz23456789'[_rnd.nextInt(32)]).join();
    return UnclaimResult(
      transferQr: DeviceQrPayload.encode(
        deviceId.length == 36 ? deviceId : '00000000-0000-4000-8000-${deviceId.padLeft(12, '0')}',
        secret,
        'ENV-1',
      ),
      expiresAt: DateTime.now().add(const Duration(hours: 24)),
      resetHint: 'Удерживайте кнопку SETUP 10 секунд до мигания индикатора.',
    );
  }
}

class MockDeviceTwin {
  MockDeviceTwin(this.name, this.room);
  String name;
  String? room;
  Map<String, dynamic> desired = {};
  Map<String, dynamic> reported = {};
  DateTime? desiredAt;

  int get desiredVersion => (desired['version'] as num?)?.toInt() ?? 0;

  ClaimedDevice asClaimed(String id) => ClaimedDevice(id: id, name: name, room: room, model: 'ENV-1');

  DeviceConfigState state(bool online) {
    final dv = desiredVersion, rv = (reported['version'] as num?)?.toInt() ?? 0;
    ConfigSync sync;
    String? reason;
    if (rv >= dv) {
      sync = ConfigSync.synced;
    } else if (reported['rejected_version'] == dv) {
      sync = ConfigSync.rejected;
      reason = reported['error'] as String?;
    } else if (!online) {
      sync = ConfigSync.queued;
    } else if (desiredAt != null && DateTime.now().difference(desiredAt!) > const Duration(seconds: 60)) {
      sync = ConfigSync.timeout;
      reason = 'no_report';
    } else {
      sync = ConfigSync.applying;
    }
    return DeviceConfigState(
      name: name,
      room: room,
      online: online,
      desired: desired,
      reported: reported,
      sync: sync,
      reason: reason,
      desiredAt: desiredAt,
    );
  }
}
