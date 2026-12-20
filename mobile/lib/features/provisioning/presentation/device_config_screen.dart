import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/di/providers.dart';
import '../../../core/errors/app_failure.dart';
import '../../../core/config/env.dart';
import '../../../core/widgets/state_views.dart';
import '../../sync/domain/outbox.dart';
import '../../sync/presentation/sync_providers.dart';
import '../../sync/presentation/sync_widgets.dart';
import '../../devices/presentation/screens/device_settings_screen.dart' show SettingsValidators;
import '../data/provisioning_api.dart';
import '../domain/device_config.dart';
import 'provisioning_controller.dart';

/// Digital twin устройства. Пока устройство не подтвердило настройку, UI
/// показывает «Применяется…» и ДЕЙСТВУЮЩЕЕ значение (reported), а не то, что
/// пользователь только что ввёл (типичная ошибка №9).
class DeviceConfigController extends AutoDisposeFamilyAsyncNotifier<DeviceConfigState, String> {
  static const pollEvery = Duration(seconds: 2);
  Timer? _poll;

  @override
  Future<DeviceConfigState> build(String deviceId) async {
    ref.onDispose(() => _poll?.cancel());
    try {
      final s = await ref.read(provisioningApiProvider).getConfig(deviceId);
      _schedule(s);
      return s;
    } on Object catch (e) {
      // Lab 12: без сети — последнее известное из drift, правки уйдут в очередь
      final cached = Env.useMock || asFailure(e) is! NetworkFailure ? null : await _fromCache(deviceId);
      if (cached == null) rethrow;
      return cached;
    }
  }

  Future<DeviceConfigState?> _fromCache(String deviceId) async {
    final c = await ref.read(syncLocalProvider).cachedConfig(deviceId);
    final d = ref.read(cloudDeviceStoreProvider).current(deviceId);
    if (c == null && d == null) return null;
    final desired = c?.desired ?? const {}, reported = c?.reported ?? const {};
    final dv = (desired['version'] as num?)?.toInt() ?? 0, rv = (reported['version'] as num?)?.toInt() ?? 0;
    return DeviceConfigState(
      name: d?.name ?? deviceId,
      online: false,
      desired: desired,
      reported: reported,
      sync: rv >= dv ? ConfigSync.synced : ConfigSync.queued,
      fromCache: true,
    );
  }

  /// Lab 12, п. 10: правка идёт через offline-очередь с базой (версия и
  /// значения, которые видел пользователь) — сервер найдёт конфликт, если
  /// за это время настройку изменили. Онлайн запись уходит сразу.
  Future<OutboxEntry?> saveChanges(
    DeviceConfigState seen, {
    Map<String, Object?> changes = const {},
    List<String> clear = const [],
    String? name,
  }) async {
    // очередь работает с настоящим сервером; мок-API (демо, тесты Lab 10) — напрямую
    if (ref.read(provisioningApiProvider) is! RestProvisioningApi) {
      await save(ConfigPatch(
        name: name,
        room: changes['room'] as String?,
        setRoom: changes.containsKey('room'),
        telemetryInterval: changes['telemetry_interval'] as int?,
        thresholdLow: (changes['threshold_low'] as num?)?.toDouble(),
        thresholdHigh: (changes['threshold_high'] as num?)?.toDouble(),
        clear: clear,
      ));
      return null;
    }
    final engine = ref.read(syncEngineProvider);
    final keys = {...changes.keys, ...clear}.where((k) => k != 'room');
    final entry = await engine.queueConfigChange(
      arg,
      changes: changes,
      clear: clear,
      name: name,
      baseVersion: seen.desiredVersion,
      base: {for (final k in keys) k: seen.desired[k]},
    );
    await engine.sync(reason: 'config');
    final after = await engine.watchEntry(entry.id).first;
    if (after?.status == OutboxStatus.confirmed) {
      try {
        final s = await ref.read(provisioningApiProvider).getConfig(arg);
        state = AsyncData(s);
        _schedule(s);
      } catch (_) {/* статус подтянется опросом */}
    }
    return after;
  }

  /// Опрос, пока есть что ждать: applying (≤ 60 с, дальше backend скажет
  /// timeout) или queued (устройство может появиться в сети).
  void _schedule(DeviceConfigState s) {
    _poll?.cancel();
    if (!s.sync.pending) return;
    _poll = Timer(pollEvery, () async {
      try {
        final next = await ref.read(provisioningApiProvider).getConfig(arg);
        state = AsyncData(next);
        _schedule(next);
      } catch (_) {
        _schedule(s); // сеть моргнула — пробуем дальше, не роняя экран
      }
    });
  }

  Future<void> save(ConfigPatch patch) async {
    final s = await ref.read(provisioningApiProvider).patchConfig(arg, patch);
    state = AsyncData(s);
    _schedule(s);
    unawaited(ref.read(deviceRepositoryProvider).refresh().catchError((_) {}));
  }
}

final deviceConfigProvider = AsyncNotifierProvider.autoDispose
    .family<DeviceConfigController, DeviceConfigState, String>(DeviceConfigController.new);

class DeviceConfigScreen extends ConsumerWidget {
  const DeviceConfigScreen({super.key, required this.deviceId});
  final String deviceId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(deviceConfigProvider(deviceId));
    return Scaffold(
      appBar: AppBar(title: const Text('Настройки устройства')),
      body: switch (async) {
        AsyncData(:final value) => _ConfigForm(deviceId: deviceId, initial: value),
        AsyncError(:final error) => ErrorView(
          error: error,
          onRetry: () => ref.invalidate(deviceConfigProvider(deviceId)),
        ),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}

class SyncStatusCard extends StatelessWidget {
  const SyncStatusCard({super.key, required this.state});
  final DeviceConfigState state;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (Color bg, Widget icon) = switch (state.sync) {
      ConfigSync.synced => (
        Colors.green.withValues(alpha: 0.12),
        const Icon(Icons.check_circle, color: Colors.green),
      ),
      ConfigSync.applying => (
        cs.surfaceContainerHighest,
        const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
      ),
      ConfigSync.rejected ||
      ConfigSync.timeout => (cs.errorContainer, Icon(Icons.warning_amber, color: cs.error)),
      ConfigSync.queued => (cs.tertiaryContainer, const Icon(Icons.hourglass_top)),
    };
    final sub = switch (state.sync) {
      ConfigSync.synced => 'Устройство работает с версией настроек v${state.reportedVersion}.',
      ConfigSync.applying => 'Отправлено устройству (v${state.desiredVersion}), ждём подтверждения.',
      ConfigSync.rejected ||
      ConfigSync.timeout => '${configRejectReason(state.reason)} Сейчас действует v${state.reportedVersion}.',
      ConfigSync.queued => 'Устройство не в сети. Настройка сохранена и применится, когда оно подключится.',
    };
    return Card(
      key: ValueKey('sync-${state.sync.name}'),
      color: bg,
      child: ListTile(
        leading: icon,
        title: Text(state.sync.label, key: const ValueKey('sync-label')),
        subtitle: Text(sub),
      ),
    );
  }
}

class _ConfigForm extends ConsumerStatefulWidget {
  const _ConfigForm({required this.deviceId, required this.initial});
  final String deviceId;
  final DeviceConfigState initial;

  @override
  ConsumerState<_ConfigForm> createState() => _ConfigFormState();
}

class _ConfigFormState extends ConsumerState<_ConfigForm> {
  final _form = GlobalKey<FormState>();
  /// То, что видел пользователь, когда начинал правку (база для конфликта).
  late DeviceConfigState _i = widget.initial;
  String? _queuedNote;
  late final _name = TextEditingController(text: _i.name);
  late final _room = TextEditingController(text: _i.room ?? '');
  late final _interval = TextEditingController(text: '${_i.wanted('telemetry_interval') ?? 10}');
  late final _low = TextEditingController(text: _i.wanted('threshold_low')?.toString() ?? '');
  late final _high = TextEditingController(text: _i.wanted('threshold_high')?.toString() ?? '');
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    for (final c in [_name, _room, _interval, _low, _high]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _error = null);
    if (!(_form.currentState?.validate() ?? false)) return;
    final low = SettingsValidators.parse(_low.text), high = SettingsValidators.parse(_high.text);
    // только изменённые поля: неизменённое не должно спорить с сервером
    final changes = <String, Object?>{};
    final clear = <String>[];
    final interval = int.parse(_interval.text.trim());
    if (interval != _i.wanted('telemetry_interval')) changes['telemetry_interval'] = interval;
    for (final (k, v) in [('threshold_low', low), ('threshold_high', high)]) {
      final was = _i.wanted(k)?.toDouble();
      if (v == was) continue;
      v == null ? clear.add(k) : changes[k] = v;
    }
    final room = _room.text.trim();
    if (room != (_i.room ?? '')) changes['room'] = room.isEmpty ? null : room;
    final name = _name.text.trim() == _i.name ? null : _name.text.trim();
    if (changes.isEmpty && clear.isEmpty && name == null) {
      setState(() => _queuedNote = 'Изменений нет.');
      return;
    }
    setState(() {
      _saving = true;
      _queuedNote = null;
    });
    try {
      final e = await ref
          .read(deviceConfigProvider(widget.deviceId).notifier)
          .saveChanges(_i, changes: changes, clear: clear, name: name);
      if (!mounted) return;
      setState(() {
        switch (e?.status) {
          case OutboxStatus.queued || OutboxStatus.sending:
            _queuedNote = 'Нет связи с сервером. ${OutboxStatus.queued.text}.';
          case OutboxStatus.failed:
            _error = e!.lastError ?? OutboxStatus.failed.text;
          case OutboxStatus.conflict:
            _queuedNote = null; // карточка конфликта сверху
          default:
            _i = ref.read(deviceConfigProvider(widget.deviceId)).valueOrNull ?? _i;
        }
      });
    } catch (e) {
      final f = asFailure(e);
      setState(
        () => _error = f is ValidationFailure && f.fieldErrors.isNotEmpty
            ? f.fieldErrors.values.join('; ')
            : f.userMessage,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _unclaim() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Удалить устройство?'),
        content: const Text(
          'Устройство отвяжется от аккаунта, история его данных будет удалена, '
          'а само устройство вернётся в режим настройки. Код с наклейки перестанет работать — '
          'вы получите новый код для передачи.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
          FilledButton(
            key: const ValueKey('unclaim-confirm'),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final r = await ref.read(provisioningApiProvider).unclaim(widget.deviceId);
      unawaited(ref.read(deviceRepositoryProvider).refresh().catchError((_) {}));
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          key: const ValueKey('transfer-dialog'),
          title: const Text('Устройство удалено'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(r.resetHint),
              const SizedBox(height: 12),
              const Text('Код передачи (действует 24 часа):'),
              const SizedBox(height: 4),
              SelectableText(
                r.transferQr,
                key: const ValueKey('transfer-qr'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Clipboard.setData(ClipboardData(text: r.transferQr)),
              child: const Text('Скопировать'),
            ),
            FilledButton(onPressed: () => Navigator.pop(c), child: const Text('Готово')),
          ],
        ),
      );
      if (mounted) context.go('/devices');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(asFailure(e).userMessage)));
      }
    }
  }

  Future<void> _resolve({required bool keepMine}) async {
    await ref.read(syncEngineProvider).resolveConflict(widget.deviceId, keepMine: keepMine);
    if (!keepMine) {
      // принять серверное: перечитать и показать его в полях
      ref.invalidate(deviceConfigProvider(widget.deviceId));
      final s = await ref.read(deviceConfigProvider(widget.deviceId).future).catchError((Object _) => _i);
      if (!mounted) return;
      setState(() {
        _i = s;
        _interval.text = '${s.wanted('telemetry_interval') ?? 10}';
        _low.text = s.wanted('threshold_low')?.toString() ?? '';
        _high.text = s.wanted('threshold_high')?.toString() ?? '';
      });
    }
  }

  /// «Сейчас на устройстве: …», если действующее значение отличается.
  String? _appliedHint(DeviceConfigState s, String key) {
    final applied = s.applied(key), wanted = s.wanted(key);
    if (applied == wanted) return null;
    return applied == null ? 'На устройстве пока не задано' : 'Сейчас на устройстве: $applied';
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(deviceConfigProvider(widget.deviceId)).valueOrNull ?? widget.initial;
    final canEdit = ref.watch(currentUserProvider)?.role.canEditSettings ?? true;
    // Статус закреплён сверху: после «Сохранить» внизу формы видно, применилось ли
    final conflict = ref.watch(configConflictProvider(widget.deviceId)).valueOrNull;
    return Column(
      children: [
        if (conflict != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: ConfigConflictCard(
              conflict: conflict,
              onKeepMine: () => _resolve(keepMine: true),
              onAcceptServer: () => _resolve(keepMine: false),
            ),
          ),
        if (s.fromCache)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: OfflineBanner(message: 'Нет связи: показаны сохранённые настройки. Изменения уйдут при появлении сети.'),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: SyncStatusCard(state: s),
        ),
        Expanded(
          child: Form(
            key: _form,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                TextFormField(
                  key: const ValueKey('cfg-name'),
                  controller: _name,
                  enabled: canEdit,
                  decoration: const InputDecoration(labelText: 'Имя устройства'),
                  validator: SettingsValidators.name,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const ValueKey('cfg-room'),
                  controller: _room,
                  enabled: canEdit,
                  decoration: const InputDecoration(labelText: 'Помещение'),
                ),
                const SizedBox(height: 20),
                Text('Применяется на устройстве', style: Theme.of(context).textTheme.labelLarge),
                const SizedBox(height: 8),
                TextFormField(
                  key: const ValueKey('cfg-interval'),
                  controller: _interval,
                  enabled: canEdit,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Интервал телеметрии, с',
                    helperText: _appliedHint(s, 'telemetry_interval'),
                  ),
                  validator: SettingsValidators.interval,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const ValueKey('cfg-low'),
                  controller: _low,
                  enabled: canEdit,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: InputDecoration(
                    labelText: 'Нижний порог температуры, °C',
                    helperText: _appliedHint(s, 'threshold_low'),
                  ),
                  validator: SettingsValidators.optionalNumber,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const ValueKey('cfg-high'),
                  controller: _high,
                  enabled: canEdit,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: InputDecoration(
                    labelText: 'Верхний порог температуры, °C',
                    helperText: _appliedHint(s, 'threshold_high'),
                  ),
                  validator: (v) =>
                      SettingsValidators.optionalNumber(v) ??
                      SettingsValidators.lowBelowHigh(_low.text, v ?? ''),
                ),
                if (_queuedNote != null) ...[
                  const SizedBox(height: 12),
                  Text(_queuedNote!, key: const ValueKey('cfg-queued')),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    key: const ValueKey('cfg-error'),
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ],
                const SizedBox(height: 20),
                FilledButton(
                  key: const ValueKey('cfg-save'),
                  onPressed: (_saving || !canEdit) ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Сохранить'),
                ),
                const SizedBox(height: 32),
                const Divider(),
                ListTile(
                  key: const ValueKey('unclaim'),
                  enabled: canEdit,
                  leading: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.error),
                  title: Text(
                    'Удалить устройство',
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                  subtitle: const Text('Отвязать от аккаунта и передать другому владельцу'),
                  onTap: _unclaim,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
