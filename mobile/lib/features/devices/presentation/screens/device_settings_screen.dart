import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/di/providers.dart';
import '../../../../core/errors/app_failure.dart';
import '../../../../core/widgets/state_views.dart';
import '../../domain/entities/entities.dart';
import '../controllers/devices_providers.dart';

class DeviceSettingsScreen extends ConsumerWidget {
  const DeviceSettingsScreen({super.key, required this.deviceId});
  final String deviceId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(deviceSettingsProvider(deviceId));
    return Scaffold(
      appBar: AppBar(title: const Text('Настройки устройства')),
      body: async.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => ErrorView(
          error: e,
          onRetry: () => ref.invalidate(deviceSettingsProvider(deviceId)),
        ),
        data: (s) => DeviceSettingsForm(deviceId: deviceId, initial: s),
      ),
    );
  }
}

/// Валидаторы вынесены — их удобно тестировать отдельно.
class SettingsValidators {
  static String? name(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return 'Введите имя';
    if (s.length < 2) return 'Минимум 2 символа';
    if (s.length > 40) return 'Максимум 40 символов';
    return null;
  }

  static String? interval(String? v) {
    final n = int.tryParse(v?.trim() ?? '');
    if (n == null) return 'Целое число секунд';
    if (n < 1 || n > 3600) return 'От 1 до 3600 с';
    return null;
  }

  static String? optionalNumber(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return null;
    final n = double.tryParse(s.replaceAll(',', '.'));
    if (n == null || !n.isFinite) return 'Число, например 28.5';
    return null;
  }

  static double? parse(String s) {
    final t = s.trim();
    return t.isEmpty ? null : double.tryParse(t.replaceAll(',', '.'));
  }

  static String? lowBelowHigh(String low, String high) {
    final l = parse(low), h = parse(high);
    if (l != null && h != null && l >= h) return 'Нижний порог должен быть меньше верхнего';
    return null;
  }
}

class DeviceSettingsForm extends ConsumerStatefulWidget {
  const DeviceSettingsForm({super.key, required this.deviceId, required this.initial});
  final String deviceId;
  final DeviceSettings initial;

  @override
  ConsumerState<DeviceSettingsForm> createState() => _DeviceSettingsFormState();
}

class _DeviceSettingsFormState extends ConsumerState<DeviceSettingsForm> {
  final _formKey = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.initial.name);
  late final _interval =
      TextEditingController(text: '${widget.initial.telemetryIntervalSec}');
  late final _low = TextEditingController(text: widget.initial.lowThreshold?.toString() ?? '');
  late final _high = TextEditingController(text: widget.initial.highThreshold?.toString() ?? '');
  bool _saving = false;
  Map<String, String> _serverErrors = const {};
  String? _generalError;

  @override
  void dispose() {
    for (final c in [_name, _interval, _low, _high]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _serverErrors = const {};
      _generalError = null;
    });
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() => _saving = true);
    try {
      await ref.read(deviceRepositoryProvider).saveSettings(
            widget.deviceId,
            DeviceSettings(
              name: _name.text.trim(),
              telemetryIntervalSec: int.parse(_interval.text.trim()),
              lowThreshold: SettingsValidators.parse(_low.text),
              highThreshold: SettingsValidators.parse(_high.text),
            ),
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Настройки сохранены')));
      context.pop();
    } catch (e) {
      final f = asFailure(e);
      setState(() {
        if (f is ValidationFailure) _serverErrors = f.fieldErrors;
        _generalError = f.userMessage;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final canEdit = ref.watch(currentUserProvider)?.role.canEditSettings ?? false;
    return Form(
      key: _formKey,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (!canEdit)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: OfflineBanner(message: 'Изменять настройки может только владелец.'),
            ),
          TextFormField(
            key: const ValueKey('field-name'),
            controller: _name,
            enabled: canEdit,
            decoration: InputDecoration(
              labelText: 'Имя устройства',
              errorText: _serverErrors['name'],
            ),
            validator: SettingsValidators.name,
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('field-interval'),
            controller: _interval,
            enabled: canEdit,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: 'Интервал телеметрии, с',
              errorText: _serverErrors['telemetry_interval_sec'],
            ),
            validator: SettingsValidators.interval,
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('field-low'),
            controller: _low,
            enabled: canEdit,
            keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
            decoration: const InputDecoration(labelText: 'Нижний порог (необязательно)'),
            validator: SettingsValidators.optionalNumber,
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('field-high'),
            controller: _high,
            enabled: canEdit,
            keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
            decoration: const InputDecoration(labelText: 'Верхний порог (необязательно)'),
            validator: (v) =>
                SettingsValidators.optionalNumber(v) ??
                SettingsValidators.lowBelowHigh(_low.text, v ?? ''),
          ),
          if (_generalError != null) ...[
            const SizedBox(height: 12),
            Text(_generalError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
          const SizedBox(height: 20),
          FilledButton(
            key: const ValueKey('save-settings'),
            onPressed: (_saving || !canEdit) ? null : _save,
            child: _saving
                ? const SizedBox(
                    width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('Сохранить'),
          ),
        ],
      ),
    );
  }
}
