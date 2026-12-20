/// GATT-профиль устройства курса (Lab 8, практика 9).
///
/// | Service                       | Characteristic        | Свойства | Формат                       |
/// |-------------------------------|-----------------------|----------|------------------------------|
/// | 0x181A Environmental Sensing  | 0x2A6E Temperature    | notify   | sint16 LE, 0.01 °C           |
/// |                               | 0x2A6F Humidity       | notify   | uint16 LE, 0.01 %            |
/// | 0x180F Battery                | 0x2A19 Battery Level  | read     | uint8, %                     |
/// | 0x180A Device Information     | 0x2A29/24/25/26       | read     | UTF-8                        |
/// | 6e400001-… (команды)          | …0002 Command         | write    | кадры Fragmenter + конверт   |
/// |                               | …0003 Result          | notify   | кадры Fragmenter + конверт   |
/// | a1b20001-… (provisioning)     | …0002 WiFiProvision   | write    | кадры + AES-GCM (Lab 10)     |
/// |                               | …0003 ProvStatus      | notify   | UTF-8 код шага               |
class GattUuids {
  const GattUuids._();

  /// 16-битный UUID Bluetooth SIG -> полный 128-битный (нижний регистр).
  static String sig(int short) =>
      '0000${short.toRadixString(16).padLeft(4, '0')}-0000-1000-8000-00805f9b34fb';

  /// Приводит «181A», «0x181a» и полный UUID к одному виду для сравнения.
  static String normalize(String uuid) {
    var u = uuid.trim().toLowerCase();
    if (u.startsWith('0x')) u = u.substring(2);
    if (u.length == 4) return '0000$u-0000-1000-8000-00805f9b34fb';
    if (u.length == 8) return '$u-0000-1000-8000-00805f9b34fb';
    return u;
  }

  static final envService = sig(0x181A);
  static final temperature = sig(0x2A6E);
  static final humidity = sig(0x2A6F);

  static final batteryService = sig(0x180F);
  static final batteryLevel = sig(0x2A19);

  static final deviceInfoService = sig(0x180A);
  static final modelNumber = sig(0x2A24);
  static final serialNumber = sig(0x2A25);
  static final firmwareRevision = sig(0x2A26);
  static final manufacturerName = sig(0x2A29);

  static const commandService = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
  static const commandRx = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';
  static const resultTx = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';

  static const provisioningService = 'a1b20001-5d3c-4f6e-9a7b-0c1d2e3f4a5b';
  static const wifiProvision = 'a1b20002-5d3c-4f6e-9a7b-0c1d2e3f4a5b';
  static const provisioningStatus = 'a1b20003-5d3c-4f6e-9a7b-0c1d2e3f4a5b';
}

/// Сведения об устройстве, прочитанные из Device Information + Battery.
class BleDeviceInfo {
  const BleDeviceInfo({
    required this.serial,
    required this.name,
    this.manufacturer,
    this.model,
    this.firmware,
    this.batteryPercent,
    this.rssi,
    this.mtu = 23,
  });

  /// Постоянный идентификатор устройства. НЕ MAC-адрес: на Android он
  /// рандомизируется, на iOS вместо него выдаётся локальный UUID.
  final String serial;
  final String name;
  final String? manufacturer;
  final String? model;
  final String? firmware;
  final int? batteryPercent;
  final int? rssi;
  final int mtu;

  BleDeviceInfo copyWith({int? batteryPercent, int? rssi, int? mtu}) => BleDeviceInfo(
        serial: serial,
        name: name,
        manufacturer: manufacturer,
        model: model,
        firmware: firmware,
        batteryPercent: batteryPercent ?? this.batteryPercent,
        rssi: rssi ?? this.rssi,
        mtu: mtu ?? this.mtu,
      );
}
