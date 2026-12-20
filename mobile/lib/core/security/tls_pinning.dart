import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// SPKI pinning (Lab 11, п. 15).
///
/// Пин — sha256 от SubjectPublicKeyInfo сертификата сервера, а не от всего
/// сертификата: при перевыпуске сертификата на том же ключе пин не меняется.
/// Пинов два: основной (ключ на сервере) и запасной (ключ выпущен заранее и
/// хранится офлайн) — при компрометации/ротации сервер переходит на запасной,
/// и уже установленные приложения продолжают работать.
///
/// ГДЕ проверять пин — главное. `validateCertificate` у dio вызывается ПОСЛЕ
/// того, как запрос уже ушёл (проверено mitmproxy: пароль из /auth/login
/// оказался у атакующего, хотя приложение «отклонило» ответ). Поэтому пин
/// проверяется в рукопожатии TLS, до отправки первого байта:
///  * SecurityContext БЕЗ доверенных корней — любой сертификат «непроверен»;
///  * dart:io вызывает [HttpClient.badCertificateCallback] внутри рукопожатия —
///    там и сверяем пин; не совпал → рукопожатие обрывается.
/// Системные и пользовательские CA (куда ставят сертификат mitmproxy) роли
/// не играют. Тот же HttpClient используется для WebSocket — пин защищает и его.
/// [validateCertificate] оставлен вторым рубежом на случай, если кто-то
/// добавит доверенные корни.
///
/// Остаточный риск: срок действия и имя хоста сертификата при этом не
/// проверяются — их заменяет пин ключа (подделать ключ нельзя), ротация —
/// через запасной пин.
class PinMismatch {
  const PinMismatch(this.host, this.seenPin, this.at);
  final String host;
  final String seenPin;
  final DateTime at;
}

class PinningPolicy {
  PinningPolicy({
    required this.pins,
    this.hosts,
    this.proxy,
    this.onMismatch,
  });

  final Set<String> pins;

  /// Хосты, к которым разрешены соединения (null — любые с верным пином).
  final Set<String>? hosts;

  /// host:port прокси (эксперимент с mitmproxy). Dart HttpClient системный
  /// прокси Android не использует — поэтому явно.
  final String? proxy;
  final void Function(PinMismatch)? onMismatch;

  HttpClient createClient() {
    final c = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..badCertificateCallback = validate
      ..connectionTimeout = const Duration(seconds: 10);
    final p = proxy;
    if (p != null && p.isNotEmpty) c.findProxy = (_) => 'PROXY $p';
    return c;
  }

  bool validate(X509Certificate? cert, String host, int port) {
    if (cert == null) return false;
    final String pin;
    try {
      pin = spkiSha256Base64(cert.der);
    } on FormatException {
      return false; // неразбираемый сертификат — не доверяем
    }
    if (pins.contains(pin) && (hosts == null || hosts!.contains(host))) return true;
    onMismatch?.call(PinMismatch(host, pin, DateTime.now()));
    return false;
  }

  HttpClientAdapter adapter() =>
      IOHttpClientAdapter(createHttpClient: createClient, validateCertificate: validate);
}

/// sha256(SubjectPublicKeyInfo) в base64 — тот же вид, что выдаёт
/// `openssl pkey -pubout -outform der | openssl dgst -sha256 -binary | base64`.
String spkiSha256Base64(Uint8List certDer) => base64.encode(sha256.convert(extractSpki(certDer)).bytes);

/// Минимальный DER-разбор X.509:
///   Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signature }
///   TBSCertificate ::= SEQUENCE { [0] version OPTIONAL, serialNumber, signature,
///                                 issuer, validity, subject, subjectPublicKeyInfo, … }
Uint8List extractSpki(Uint8List der) {
  final cert = _Der(der, 0);
  final tbs = _Der(der, cert.contentStart);
  var pos = tbs.contentStart;
  var el = _Der(der, pos);
  if (el.tag == 0xA0) {
    pos = el.end; // явный [0] version
  }
  for (var i = 0; i < 5; i++) {
    pos = _Der(der, pos).end; // serial, sigAlg, issuer, validity, subject
  }
  el = _Der(der, pos);
  if (el.tag != 0x30) throw const FormatException('ожидался SEQUENCE SubjectPublicKeyInfo');
  return Uint8List.sublistView(der, el.start, el.end);
}

class _Der {
  factory _Der(Uint8List b, int start) {
    if (start + 2 > b.length) throw const FormatException('DER обрезан');
    final tag = b[start];
    var i = start + 1;
    var len = b[i++];
    if (len & 0x80 != 0) {
      final n = len & 0x7F;
      if (n == 0 || n > 4) throw const FormatException('неподдерживаемая длина DER');
      if (i + n > b.length) throw const FormatException('DER обрезан');
      len = 0;
      for (var k = 0; k < n; k++) {
        len = (len << 8) | b[i++];
      }
    }
    if (i + len > b.length) throw const FormatException('DER обрезан');
    return _Der._(tag, start, i, i + len);
  }
  _Der._(this.tag, this.start, this.contentStart, this.end);
  final int tag;
  final int start;
  final int contentStart;
  final int end;
}

/// Очередь событий безопасности: отправить pin_mismatch через атакуемый канал
/// нельзя — шлём, когда снова удастся честное (пиннингованное) соединение.
class SecurityEventQueue {
  final List<PinMismatch> pending = [];
  void add(PinMismatch m) {
    if (pending.length < 20) pending.add(m);
  }

  Future<int> flush(Dio dio) async {
    var sent = 0;
    while (pending.isNotEmpty) {
      final m = pending.first;
      try {
        await dio.post<void>('/security/events', data: {
          'type': 'pin_mismatch',
          'host': m.host,
          'detail': {'seen_pin': m.seenPin, 'at': m.at.toUtc().toIso8601String()},
        });
      } on DioException {
        return sent;
      }
      pending.removeAt(0);
      sent++;
    }
    return sent;
  }
}
