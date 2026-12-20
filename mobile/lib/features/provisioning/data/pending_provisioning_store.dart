import 'dart:convert';

import '../../auth/data/token_store.dart';

/// Незавершённое добавление устройства (типичная ошибка №10: приложение
/// закрыли посреди процесса). Credentials уже на устройстве, оно выходит в
/// сеть — осталось только сделать claim с тем же pop. Хранится в secure
/// storage: внутри claim_secret.
class PendingProvisioning {
  const PendingProvisioning({required this.qr, required this.pop, required this.at});
  final String qr;
  final String pop;
  final DateTime at;

  /// pop на backend живёт 5 минут после выхода устройства в сеть.
  static const maxAge = Duration(minutes: 10);
  bool get fresh => DateTime.now().difference(at) < maxAge;
}

class PendingProvisioningStore {
  PendingProvisioningStore(this._kv);
  final SecureKeyValue _kv;
  static const _key = 'provisioning.pending';

  Future<void> save(PendingProvisioning p) =>
      _kv.write(_key, jsonEncode({'qr': p.qr, 'pop': p.pop, 'at': p.at.toIso8601String()}));

  Future<PendingProvisioning?> load() async {
    final raw = await _kv.read(_key);
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final p = PendingProvisioning(qr: '${j['qr']}', pop: '${j['pop']}', at: DateTime.parse('${j['at']}'));
      if (!p.fresh) {
        await clear();
        return null;
      }
      return p;
    } on Object {
      await clear();
      return null;
    }
  }

  Future<void> clear() => _kv.delete(_key);
}
