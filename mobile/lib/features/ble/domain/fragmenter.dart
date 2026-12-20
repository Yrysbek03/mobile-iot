import 'dart:typed_data';

/// Фрагментация сообщений под ATT MTU (Lab 8 advanced, Lab 10 п. 5).
///
/// При MTU 23 в одну запись помещается 20 байт, а зашифрованная команда —
/// ~60 байт, Wi-Fi credentials — ~120. Формат кадра:
///
///   байт 0: флаги  bit7 = FIRST, bit6 = LAST, bits0..5 = номер кадра (0..63)
///   FIRST-кадр: байты 1..2 = полная длина сообщения, uint16 LE
///   дальше — полезные данные
///
/// Номер кадра ловит потерю/перестановку, длина — обрыв на середине.
class Fragmenter {
  const Fragmenter._();

  static const firstFlag = 0x80;
  static const lastFlag = 0x40;
  static const maxFrames = 64;

  /// [mtu] — ATT MTU; на данные одной записи приходится mtu - 3 байта.
  static List<Uint8List> split(List<int> message, {required int mtu}) {
    final room = mtu - 3;
    if (room < 4) throw ArgumentError.value(mtu, 'mtu', 'слишком мал для кадра');
    if (message.length > 0xFFFF) {
      throw ArgumentError.value(message.length, 'message', 'длиннее 65535 байт');
    }
    final frames = <Uint8List>[];
    var offset = 0;
    var seq = 0;
    do {
      final first = seq == 0;
      final header = first ? 3 : 1;
      final take = (message.length - offset).clamp(0, room - header);
      final last = offset + take >= message.length;
      final f = Uint8List(header + take);
      f[0] = (first ? firstFlag : 0) | (last ? lastFlag : 0) | (seq & 0x3F);
      if (first) {
        f[1] = message.length & 0xFF;
        f[2] = (message.length >> 8) & 0xFF;
      }
      f.setRange(header, header + take, message, offset);
      frames.add(f);
      offset += take;
      seq++;
      if (offset < message.length && seq >= maxFrames) {
        throw ArgumentError('сообщение не помещается в $maxFrames кадров при MTU $mtu');
      }
    } while (offset < message.length);
    return frames;
  }
}

class ReassemblyException implements Exception {
  const ReassemblyException(this.message);
  final String message;
  @override
  String toString() => 'ReassemblyException: $message';
}

/// Сборка сообщения из кадров. [add] возвращает готовое сообщение на
/// LAST-кадре, иначе null. Любая несогласованность сбрасывает сборку и
/// бросает [ReassemblyException] — половинчатые сообщения не отдаются.
class Reassembler {
  final BytesBuilder _buf = BytesBuilder(copy: false);
  int _expectedSeq = 0;
  int _total = -1;

  bool get inProgress => _total >= 0;

  Uint8List? add(List<int> frame) {
    if (frame.isEmpty) throw const ReassemblyException('пустой кадр');
    final flags = frame[0];
    final first = flags & Fragmenter.firstFlag != 0;
    final last = flags & Fragmenter.lastFlag != 0;
    final seq = flags & 0x3F;

    if (first) {
      reset();
      if (frame.length < 3) throw const ReassemblyException('короткий первый кадр');
      _total = frame[1] | (frame[2] << 8);
      _buf.add(frame.sublist(3));
    } else {
      if (!inProgress) throw const ReassemblyException('кадр продолжения без начала');
      if (seq != _expectedSeq) {
        final exp = _expectedSeq;
        reset();
        throw ReassemblyException('пропущен кадр: ждали $exp, пришёл $seq');
      }
      _buf.add(frame.sublist(1));
    }
    _expectedSeq = seq + 1;

    if (_buf.length > _total) {
      reset();
      throw const ReassemblyException('данных больше заявленной длины');
    }
    if (!last) return null;
    if (_buf.length != _total) {
      final got = _buf.length, want = _total;
      reset();
      throw ReassemblyException('длина $got != заявленной $want');
    }
    final out = _buf.takeBytes();
    reset();
    return out;
  }

  void reset() {
    _buf.clear();
    _expectedSeq = 0;
    _total = -1;
  }
}
