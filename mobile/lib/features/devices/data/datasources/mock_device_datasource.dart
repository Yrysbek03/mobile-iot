import 'dart:convert';

import '../dto/device_dto.dart';

/// Читает assets/mock_devices.json. Загрузчик внедряется, поэтому
/// в тестах можно подать любую строку без rootBundle.
class MockDeviceDatasource {
  MockDeviceDatasource(this._load);

  final Future<String> Function() _load;

  Future<List<DeviceDto>> loadDevices() async {
    final raw = jsonDecode(await _load());
    if (raw is! List) return const [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map(DeviceDto.fromJson)
        .toList();
  }
}
