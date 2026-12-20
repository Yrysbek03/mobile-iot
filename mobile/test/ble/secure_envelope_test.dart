import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/ble/data/secure_envelope.dart';

void main() {
  final key = List<int>.generate(32, (i) => i);
  final payload = utf8.encode('{"id":"c0ffee01","name":"relay","on":true}');

  test('seal/open: AES-GCM, счётчик возвращается, длина = 5 + N + 16', () async {
    final env = SecureEnvelope(key);
    final sealed =
        await env.seal(payload, direction: EnvelopeDirection.appToDevice, counter: 42);
    expect(sealed[0], SecureEnvelope.gcmVersion);
    expect(sealed.length, 1 + 4 + payload.length + 16);
    expect(utf8.decode(sealed, allowMalformed: true), isNot(contains('relay')));

    final opened = await env.open(sealed, direction: EnvelopeDirection.appToDevice);
    expect(opened.payload, payload);
    expect(opened.counter, 42);
    expect(opened.encrypted, isTrue);
  });

  test('изменённый байт, чужой ключ и чужое направление — отказ', () async {
    final env = SecureEnvelope(key);
    final sealed =
        await env.seal(payload, direction: EnvelopeDirection.appToDevice, counter: 7);

    final tampered = [...sealed]..[8] ^= 0x01;
    await expectLater(
        env.open(tampered, direction: EnvelopeDirection.appToDevice),
        throwsA(isA<EnvelopeException>()));

    await expectLater(
        SecureEnvelope(List<int>.filled(32, 1))
            .open(sealed, direction: EnvelopeDirection.appToDevice),
        throwsA(isA<EnvelopeException>()));

    // ответ устройства нельзя «отразить» обратно как команду
    await expectLater(
        env.open(sealed, direction: EnvelopeDirection.deviceToApp),
        throwsA(isA<EnvelopeException>()));
  });

  test('подмена счётчика в заголовке ломает подпись (он входит в AAD и nonce)', () async {
    final env = SecureEnvelope(key);
    final sealed =
        await env.seal(payload, direction: EnvelopeDirection.appToDevice, counter: 7);
    final forged = [...sealed]..[1] = 99;
    await expectLater(
        env.open(forged, direction: EnvelopeDirection.appToDevice),
        throwsA(isA<EnvelopeException>()));
  });

  test('без ключа — открытый конверт; requireEncrypted его отклоняет', () async {
    final plain = await SecureEnvelope(null)
        .seal(payload, direction: EnvelopeDirection.appToDevice, counter: 1);
    expect(plain[0], SecureEnvelope.plainVersion);
    final env = SecureEnvelope(key);
    expect((await env.open(plain, direction: EnvelopeDirection.appToDevice)).encrypted, isFalse);
    await expectLater(
      env.open(plain, direction: EnvelopeDirection.appToDevice, requireEncrypted: true),
      throwsA(isA<EnvelopeException>()),
    );
  });

  test('ReplayGuard: только строго возрастающий счётчик', () {
    final g = ReplayGuard();
    expect(g.accept(10), isTrue);
    expect(g.accept(10), isFalse); // повтор
    expect(g.accept(9), isFalse); // старое сообщение
    expect(g.accept(11), isTrue);
  });

  test('ключ не той длины отклоняется сразу', () {
    expect(() => SecureEnvelope(List<int>.filled(16, 0)), throwsArgumentError);
  });

  test('HKDF: разные info -> разные ключи; результат детерминирован', () async {
    const secret = 'kZ3vY0cQ9m1Xb7Tn5RfA2w';
    const id = '3f2b6c1e-8a4d-4e0b-9c57-1d2a3b4c5d6e';
    final prov =
        await DeviceKeys.derive(secret: secret, deviceId: id, info: DeviceKeys.provisioningInfo);
    final cmd =
        await DeviceKeys.derive(secret: secret, deviceId: id, info: DeviceKeys.commandInfo);
    expect(prov.length, 32);
    expect(prov, isNot(cmd));
    expect(
        await DeviceKeys.derive(secret: secret, deviceId: id, info: DeviceKeys.provisioningInfo),
        prov);
    expect(DeviceKeys.fromHex(DeviceKeys.toHex(prov)), prov);
  });
}
