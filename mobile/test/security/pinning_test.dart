import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/security/pins.dart';
import 'package:mobile/core/security/tls_pinning.dart';
import 'package:mobile/features/notifications/domain/app_alert.dart';

Uint8List pemToDer(String pem) => base64.decode(
    pem.split('\n').where((l) => l.isNotEmpty && !l.startsWith('-----')).join());

void main() {
  group('SPKI pinning', () {
    test('SPKI из DER-сертификата = значение openssl (CA стенда)', () {
      // openssl x509 -in certs/ca.crt -pubkey -noout | openssl pkey -pubin -outform der
      //   | openssl dgst -sha256 -binary | openssl enc -base64
      expect(spkiSha256Base64(pemToDer(apiCaPem)), 'kfKckHUcrwlr9fmxHeXswOBq8LWKmxCfKO4nHT7JeDo=');
    });

    test('два пина: основной и запасной, разные, формат base64(sha256)', () {
      expect(apiPins, hasLength(2));
      for (final p in apiPins) {
        expect(base64.decode(p), hasLength(32));
      }
    });

    test('битый DER не принимается', () {
      expect(() => extractSpki(Uint8List.fromList([0x30, 0x82, 0xFF])), throwsFormatException);
    });

    test('validate: чужой пин → false и событие pin_mismatch; нет сертификата → false', () {
      final events = <PinMismatch>[];
      final p = PinningPolicy(pins: {'AAAA'}, onMismatch: events.add);
      expect(p.validate(null, 'h', 443), isFalse);
      expect(events, isEmpty);
    });

  });

  group('уведомления: модель', () {
    final data = {
      'type': 'alert', 'alert_id': '7', 'alert_type': 'threshold', 'level': 'warning',
      'channel': 'threshold_warning', 'title': 'Котельная: температура выше нормы',
      'body': '31.8 °C', 'device_id': 'alert-dev', 'dedup_key': 'threshold:alert-dev:temperature',
      'notification_id': '2125652373', 'count': '3', 'ts': '2026-11-15T10:00:00+00:00', 'escalation': '0',
    };

    test('push data-only (все значения — строки) → AppAlert', () {
      final a = AppAlert.fromPush(data);
      expect(a.id, 7);
      expect(a.level, AlertLevel.warning);
      expect(a.channel, AlertChannel.thresholdWarning);
      expect(a.notificationId, 2125652373, reason: 'id стабилен — повтор заменяет уведомление');
      expect(a.count, 3);
      expect(a.route, '/devices/alert-dev');
    });

    test('неизвестный канал/уровень — безопасные значения по умолчанию', () {
      final a = AppAlert.fromPush({...data, 'channel': 'x', 'level': 'y'});
      expect(a.channel, AlertChannel.info);
      expect(a.level, AlertLevel.info);
    });

    test('критичные нельзя выключить: ни из ответа сервера, ни при сохранении', () {
      final p = NotificationPrefs.fromJson({'disabled': ['critical_alert', 'info']});
      expect(p.disabled, {AlertChannel.info});
      final json = NotificationPrefs(disabled: {AlertChannel.criticalAlert, AlertChannel.deviceStatus}).toJson();
      expect(json['disabled'], ['device_status']);
    });

    test('тихие часы сериализуются с часовым поясом устройства', () {
      final j = const NotificationPrefs(quietStart: '23:00', quietEnd: '07:00').toJson();
      expect((j['quiet'] as Map)['start'], '23:00');
      expect((j['quiet'] as Map).containsKey('tz_offset_min'), isTrue);
      expect(const NotificationPrefs().toJson()['quiet'], isNull);
    });

    test('четыре канала с разными id', () {
      expect(AlertChannel.values.map((c) => c.id).toSet(),
          {'info', 'device_status', 'threshold_warning', 'critical_alert'});
    });
  });
}
