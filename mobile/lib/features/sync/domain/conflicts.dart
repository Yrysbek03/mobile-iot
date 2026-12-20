/// Lab 12: стратегии разрешения конфликтов (таблица практики 14).
///
/// * команда — server-authoritative + TTL ([OutboxEntry.isExpiredAt]);
/// * desired-конфигурация — version-based по полям ([configConflicts]);
/// * имя — last-write-wins по времени изменения ([nameWins]).
///
/// Та же логика есть на backend (`app/sync.py`): сервер — окончательный судья,
/// клиент применяет её, чтобы заранее показать конфликт по уже известной версии
/// и корректно сохранить ответ 409.
library;

const deviceConfigFields = ['telemetry_interval', 'threshold_low', 'threshold_high'];

/// Поля, по которым правка конфликтует с сервером.
///
/// Конфликт по полю k: версия сервера ушла вперёд от [baseVersion], значение
/// сервера уже не то, что видел пользователь (`base[k]`), и не совпадает с
/// новым значением (одинаковое решение — не конфликт).
List<String> configConflicts({
  required Map<String, Object?> server,
  required int? baseVersion,
  required Map<String, Object?> base,
  required Map<String, Object?> changes,
}) {
  if (baseVersion == null) return const [];
  final serverVersion = (server['version'] as num?)?.toInt() ?? 0;
  if (serverVersion == baseVersion) return const [];
  final out = <String>[
    for (final e in changes.entries)
      if (!_same(server[e.key], base[e.key]) && !_same(server[e.key], e.value)) e.key,
  ]..sort();
  return out;
}

/// 27 и 27.0 — одно и то же значение (JSON не различает int/double).
bool _same(Object? a, Object? b) {
  if (a is num && b is num) return a.toDouble() == b.toDouble();
  return a == b;
}

/// Last-write-wins: принять имя клиента, если его правка не старее серверной.
bool nameWins({required DateTime? serverChangedAt, required DateTime? clientChangedAt}) {
  if (serverChangedAt == null || clientChangedAt == null) return true;
  return !clientChangedAt.toUtc().isBefore(serverChangedAt.toUtc());
}

/// Конфликт конфигурации, сохранённый для диалога выбора (этап 2: UI).
class ConfigConflict {
  const ConfigConflict({
    required this.entryId,
    required this.deviceId,
    required this.fields,
    required this.mine,
    required this.server,
    required this.serverVersion,
  });

  final String entryId;
  final String deviceId;
  final List<String> fields;

  /// Что хотел поставить пользователь: {"threshold_high": 27}.
  final Map<String, Object?> mine;

  /// Что сейчас на сервере: {"threshold_high": 30}.
  final Map<String, Object?> server;
  final int serverVersion;

  Map<String, Object?> toJson() => {
        'entry_id': entryId,
        'device_id': deviceId,
        'fields': fields,
        'mine': mine,
        'server': server,
        'version': serverVersion,
      };

  factory ConfigConflict.fromJson(Map<String, Object?> j) => ConfigConflict(
        entryId: '${j['entry_id']}',
        deviceId: '${j['device_id']}',
        fields: [for (final f in (j['fields'] as List? ?? const [])) '$f'],
        mine: Map<String, Object?>.from(j['mine'] as Map? ?? const {}),
        server: Map<String, Object?>.from(j['server'] as Map? ?? const {}),
        serverVersion: (j['version'] as num?)?.toInt() ?? 0,
      );

  /// Текст для диалога: «Порог: ваше 27 / на сервере 30».
  String describe() => fields
      .map((f) => '${_fieldTitle(f)}: ваше ${mine[f] ?? '—'} / на сервере ${server[f] ?? '—'}')
      .join('\n');

  static String _fieldTitle(String f) => switch (f) {
        'threshold_high' => 'Верхний порог',
        'threshold_low' => 'Нижний порог',
        'telemetry_interval' => 'Интервал телеметрии',
        _ => f,
      };
}
