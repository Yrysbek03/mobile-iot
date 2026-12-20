import 'device_qr.dart';

/// Шаги ввода устройства в эксплуатацию — то, что видит пользователь.
enum ProvisioningStep {
  scan,
  wifi,
  searching,
  connecting,
  sending,
  joiningWifi,
  waitingOnline,
  success,
  failed;

  /// Текст текущего шага под прогресс-индикатором.
  String get label => switch (this) {
    ProvisioningStep.scan => 'Сканирование QR-кода',
    ProvisioningStep.wifi => 'Сеть Wi-Fi',
    ProvisioningStep.searching => 'Ищем устройство рядом…',
    ProvisioningStep.connecting => 'Подключаемся по Bluetooth…',
    ProvisioningStep.sending => 'Передаём настройки Wi-Fi (зашифровано)…',
    ProvisioningStep.joiningWifi => 'Устройство подключается к Wi-Fi…',
    ProvisioningStep.waitingOnline => 'Устройство выходит в интернет и привязывается к аккаунту…',
    ProvisioningStep.success => 'Готово',
    ProvisioningStep.failed => 'Не получилось',
  };

  /// Номер шага для индикатора «3 из 5».
  int get index1 => switch (this) {
    ProvisioningStep.scan => 1,
    ProvisioningStep.wifi => 2,
    ProvisioningStep.searching || ProvisioningStep.connecting => 3,
    ProvisioningStep.sending || ProvisioningStep.joiningWifi => 4,
    _ => 5,
  };
}

/// Что предложить пользователю на экране ошибки.
enum ProvisioningAction {
  /// Повторить с того же шага (те же данные).
  retry,

  /// Вернуться к вводу Wi-Fi (пароль, другая сеть).
  editWifi,

  /// Сканировать QR заново.
  rescan,

  /// Показать инструкцию (сброс, режим настройки).
  instructions,
  cancel,
}

/// Все исходы, которые различает UI. Шесть сценариев практики 11 — первые
/// шесть; остальные — защитные (без них пользователь увидит «что-то пошло не так»).
enum ProvisioningError {
  wifiAuthFailed,
  wifiBandUnsupported,
  alreadyClaimed,
  claimExpired,
  noInternet,
  bleNotFound,
  // ---
  deviceTimeout,
  bleUnavailable,
  bleLinkLost,
  credentialsRejected,
  invalidClaim,
  rateLimited,
  network,
  sessionExpired,
  unknown;

  String get title => switch (this) {
    ProvisioningError.wifiAuthFailed => 'Неверный пароль Wi-Fi',
    ProvisioningError.wifiBandUnsupported => 'Сеть не найдена',
    ProvisioningError.alreadyClaimed => 'Устройство уже привязано',
    ProvisioningError.claimExpired => 'Код устройства устарел',
    ProvisioningError.noInternet => 'Нет доступа в интернет',
    ProvisioningError.bleNotFound => 'Устройство не найдено',
    ProvisioningError.deviceTimeout => 'Устройство не вышло на связь',
    ProvisioningError.bleUnavailable => 'Bluetooth недоступен',
    ProvisioningError.bleLinkLost => 'Связь с устройством прервалась',
    ProvisioningError.credentialsRejected => 'Устройство не приняло данные',
    ProvisioningError.invalidClaim => 'Код не подходит',
    ProvisioningError.rateLimited => 'Слишком много попыток',
    ProvisioningError.network => 'Нет связи с сервером',
    ProvisioningError.sessionExpired => 'Сессия истекла',
    ProvisioningError.unknown => 'Не удалось добавить устройство',
  };

  String get message => switch (this) {
    ProvisioningError.wifiAuthFailed =>
      'Устройство не смогло подключиться: пароль Wi-Fi не подошёл. '
          'Проверьте раскладку и регистр букв и введите пароль ещё раз.',
    ProvisioningError.wifiBandUnsupported =>
      'Устройство не видит эту сеть. Оно работает только в диапазоне 2.4 ГГц — '
          'выберите сеть без «5G» в названии или включите 2.4 ГГц на роутере.',
    ProvisioningError.alreadyClaimed =>
      'Устройство привязано к другому аккаунту. Попросите прежнего владельца удалить '
          'его из приложения или сбросьте устройство к заводским настройкам: '
          'удерживайте кнопку SETUP 10 секунд.',
    ProvisioningError.claimExpired =>
      'Срок действия кода истёк. Сбросьте устройство (кнопка SETUP 10 секунд) — '
          'и отсканируйте новый код или код передачи от прежнего владельца.',
    ProvisioningError.noInternet =>
      'Устройство подключилось к Wi-Fi, но у роутера нет доступа в интернет. '
          'Проверьте интернет на другом устройстве в этой же сети и повторите.',
    ProvisioningError.bleNotFound =>
      'За 20 секунд устройство не появилось рядом. Убедитесь, что оно включено и '
          'мигает синим (режим настройки). Если нет — удерживайте SETUP 5 секунд. '
          'Поднесите телефон ближе (до 2 м).',
    ProvisioningError.deviceTimeout =>
      'Устройство не вышло на связь за 90 секунд. Проверьте: сеть 2.4 ГГц, '
          'правильность пароля, наличие интернета у роутера.',
    ProvisioningError.bleUnavailable =>
      'Включите Bluetooth и разрешите приложению поиск устройств поблизости.',
    ProvisioningError.bleLinkLost =>
      'Связь по Bluetooth прервалась во время настройки. Поднесите телефон ближе и повторите.',
    ProvisioningError.credentialsRejected =>
      'Устройство не смогло расшифровать настройки — возможно, это другое устройство '
          'с похожим именем. Отсканируйте QR именно с этого устройства.',
    ProvisioningError.invalidClaim =>
      'Код с наклейки не подходит к этому устройству. Отсканируйте QR ещё раз.',
    ProvisioningError.rateLimited =>
      'Слишком много неудачных попыток привязки. Подождите немного и повторите.',
    ProvisioningError.network =>
      'Устройство в сети, но приложение не достучалось до сервера. '
          'Проверьте интернет на телефоне и повторите — Wi-Fi вводить заново не нужно.',
    ProvisioningError.sessionExpired => 'Войдите в аккаунт снова и повторите добавление.',
    ProvisioningError.unknown => 'Повторите попытку. Если не поможет — сбросьте устройство.',
  };

  List<ProvisioningAction> get actions => switch (this) {
    ProvisioningError.wifiAuthFailed ||
    ProvisioningError.wifiBandUnsupported => const [ProvisioningAction.editWifi, ProvisioningAction.cancel],
    ProvisioningError.noInternet || ProvisioningError.deviceTimeout => const [
      ProvisioningAction.retry,
      ProvisioningAction.editWifi,
      ProvisioningAction.cancel,
    ],
    ProvisioningError.alreadyClaimed || ProvisioningError.claimExpired => const [
      ProvisioningAction.instructions,
      ProvisioningAction.rescan,
      ProvisioningAction.cancel,
    ],
    ProvisioningError.bleNotFound => const [
      ProvisioningAction.retry,
      ProvisioningAction.instructions,
      ProvisioningAction.cancel,
    ],
    ProvisioningError.credentialsRejected ||
    ProvisioningError.invalidClaim => const [ProvisioningAction.rescan, ProvisioningAction.cancel],
    _ => const [ProvisioningAction.retry, ProvisioningAction.cancel],
  };
}

/// Коды ProvStatus от устройства (≤ 20 байт — один пакет при MTU 23).
class ProvStatusCode {
  const ProvStatusCode._();
  static const connecting = 'connecting';
  static const wifiOk = 'wifi_ok';
  static const mqttOk = 'mqtt_ok';

  static ProvisioningError? errorOf(String code) => switch (code) {
    'e:auth_failed' => ProvisioningError.wifiAuthFailed,
    'e:ap_not_found' => ProvisioningError.wifiBandUnsupported,
    'e:no_internet' => ProvisioningError.noInternet,
    'e:mqtt_failed' => ProvisioningError.noInternet,
    'e:bad_auth' || 'e:replay' || 'e:bad_request' => ProvisioningError.credentialsRejected,
    _ when code.startsWith('e:') => ProvisioningError.unknown,
    _ => null,
  };
}

class WifiCredentials {
  const WifiCredentials({required this.ssid, required this.password});
  final String ssid;
  final String password;

  /// Подсказка до отправки: имя сети намекает на 5 ГГц.
  bool get looksLike5GHz => RegExp(r'(5g|5ghz|_5|-5)$', caseSensitive: false).hasMatch(ssid.trim());
}

/// Устройство, привязанное к аккаунту (ответ claim).
class ClaimedDevice {
  const ClaimedDevice({required this.id, required this.name, this.room, this.model});

  final String id;
  final String name;
  final String? room;
  final String? model;

  factory ClaimedDevice.fromJson(Map<String, dynamic> j) => ClaimedDevice(
    // id в приложении — device_key (по нему список хранит устройства с Lab 4)
    id: '${j['device_key'] ?? j['id']}',
    name: '${j['name'] ?? ''}',
    room: j['room'] as String?,
    model: j['model'] as String?,
  );
}

class ProvisioningState {
  const ProvisioningState({
    this.step = ProvisioningStep.scan,
    this.qr,
    this.qrError,
    this.wifi,
    this.error,
    this.errorDetail,
    this.failedAt,
    this.device,
    this.claimAttempts = 0,
    this.startedAt,
    this.elapsed,
  });

  final ProvisioningStep step;
  final DeviceQrPayload? qr;
  final QrError? qrError;
  final WifiCredentials? wifi;
  final ProvisioningError? error;

  /// Техническая деталь (код BLE/HTTP) — мелким шрифтом, для поддержки.
  final String? errorDetail;

  /// На каком шаге упали: «Повторить» возвращает именно туда.
  final ProvisioningStep? failedAt;
  final ClaimedDevice? device;
  final int claimAttempts;
  final DateTime? startedAt;

  /// Полное время provisioning (п. 14 лабораторной).
  final Duration? elapsed;

  bool get busy => const {
    ProvisioningStep.searching,
    ProvisioningStep.connecting,
    ProvisioningStep.sending,
    ProvisioningStep.joiningWifi,
    ProvisioningStep.waitingOnline,
  }.contains(step);

  ProvisioningState copyWith({
    ProvisioningStep? step,
    DeviceQrPayload? qr,
    QrError? Function()? qrError,
    WifiCredentials? wifi,
    ProvisioningError? Function()? error,
    String? Function()? errorDetail,
    ProvisioningStep? Function()? failedAt,
    ClaimedDevice? device,
    int? claimAttempts,
    DateTime? Function()? startedAt,
    Duration? elapsed,
  }) => ProvisioningState(
    step: step ?? this.step,
    qr: qr ?? this.qr,
    qrError: qrError != null ? qrError() : this.qrError,
    wifi: wifi ?? this.wifi,
    error: error != null ? error() : this.error,
    errorDetail: errorDetail != null ? errorDetail() : this.errorDetail,
    failedAt: failedAt != null ? failedAt() : this.failedAt,
    device: device ?? this.device,
    claimAttempts: claimAttempts ?? this.claimAttempts,
    startedAt: startedAt != null ? startedAt() : this.startedAt,
    elapsed: elapsed ?? this.elapsed,
  );
}
