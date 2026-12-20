import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/config/env.dart';
import '../../../core/errors/app_failure.dart';
import '../domain/provisioning_models.dart';
import 'provisioning_controller.dart';
import 'qr_scanner_view.dart';

/// Камеру в виджет-тестах не поднять — сканер подменяется.
typedef ScannerBuilder = Widget Function(bool Function(String raw) onCode);

Widget _defaultScanner(bool Function(String) onCode) => QrScannerView(onCode: onCode);

/// Lab 10: добавление устройства — QR → Wi-Fi → BLE → claim → имя/помещение.
class AddDeviceScreen extends ConsumerStatefulWidget {
  const AddDeviceScreen({super.key, this.scanner = _defaultScanner, this.resume = false});
  final ScannerBuilder scanner;

  /// Открыт из баннера «Завершить добавление» после перезапуска.
  final bool resume;

  @override
  ConsumerState<AddDeviceScreen> createState() => _AddDeviceScreenState();
}

class _AddDeviceScreenState extends ConsumerState<AddDeviceScreen> {
  @override
  void initState() {
    super.initState();
    if (widget.resume) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => ref.read(provisioningControllerProvider.notifier).resumePending(),
      );
    }
  }

  Future<bool> _confirmLeave() async {
    final s = ref.read(provisioningControllerProvider);
    if (!s.busy) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Прервать добавление?'),
        content: const Text(
          'Устройство может остаться в режиме настройки. '
          'Вернуться и завершить добавление можно в течение 10 минут.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Продолжить')),
          TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Прервать')),
        ],
      ),
    );
    return ok ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(provisioningControllerProvider);
    final ctl = ref.read(provisioningControllerProvider.notifier);
    return PopScope(
      canPop: !s.busy,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmLeave() && context.mounted) context.pop();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Добавить устройство'),
          bottom: s.step == ProvisioningStep.scan
              ? null
              : PreferredSize(
                  preferredSize: const Size.fromHeight(4),
                  child: LinearProgressIndicator(
                    key: const ValueKey('prov-progress'),
                    value: s.step == ProvisioningStep.failed ? null : s.step.index1 / 5,
                    color: s.step == ProvisioningStep.failed ? Theme.of(context).colorScheme.error : null,
                  ),
                ),
        ),
        body: SafeArea(
          child: switch (s.step) {
            ProvisioningStep.scan => _ScanStep(
              state: s,
              scanner: widget.scanner,
              onCode: (raw) {
                final ok = ctl.onQr(raw);
                HapticFeedback.mediumImpact(); // вибрация при распознавании
                return ok;
              },
            ),
            ProvisioningStep.wifi => _WifiStep(state: s),
            ProvisioningStep.success => _SuccessStep(state: s),
            ProvisioningStep.failed => _ErrorStep(state: s),
            _ => _ProgressStep(state: s),
          },
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ 1. QR

class _ScanStep extends ConsumerWidget {
  const _ScanStep({required this.state, required this.scanner, required this.onCode});
  final ProvisioningState state;
  final ScannerBuilder scanner;
  final bool Function(String) onCode;

  Future<void> _manual(BuildContext context) async {
    final ctl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Код с наклейки'),
        content: TextField(
          key: const ValueKey('manual-qr'),
          controller: ctl,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(hintText: 'MIOT:1|…'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Отмена')),
          FilledButton(
            key: const ValueKey('manual-qr-ok'),
            onPressed: () => Navigator.pop(c, ctl.text),
            child: const Text('Продолжить'),
          ),
        ],
      ),
    );
    if (raw != null && raw.trim().isNotEmpty) onCode(raw);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pending = ref.watch(pendingProvisioningProvider).valueOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (pending != null)
          MaterialBanner(
            key: const ValueKey('pending-banner'),
            content: const Text(
              'Есть незавершённое добавление устройства. Wi-Fi уже передан — '
              'осталось привязать его к аккаунту.',
            ),
            actions: [
              TextButton(
                onPressed: () => ref.read(provisioningControllerProvider.notifier).resumePending(),
                child: const Text('Завершить'),
              ),
            ],
          ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text('Наведите камеру на QR-код на корпусе устройства или в инструкции.'),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: ClipRRect(borderRadius: BorderRadius.circular(16), child: scanner(onCode)),
          ),
        ),
        if (state.qrError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Card(
              key: const ValueKey('qr-error'),
              color: Theme.of(context).colorScheme.errorContainer,
              child: ListTile(leading: const Icon(Icons.qr_code_2), title: Text(state.qrError!.userMessage)),
            ),
          ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            spacing: 8,
            alignment: WrapAlignment.center,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('manual-entry'),
                onPressed: () => _manual(context),
                icon: const Icon(Icons.keyboard),
                label: const Text('Ввести код вручную'),
              ),
              if (Env.useMock)
                TextButton(
                  key: const ValueKey('demo-qr'),
                  onPressed: () => onCode(mockDeviceQr),
                  child: const Text('Демо-устройство'),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

// ------------------------------------------------------------------ 2. Wi-Fi

class _WifiStep extends ConsumerStatefulWidget {
  const _WifiStep({required this.state});
  final ProvisioningState state;

  @override
  ConsumerState<_WifiStep> createState() => _WifiStepState();
}

class _WifiStepState extends ConsumerState<_WifiStep> {
  final _form = GlobalKey<FormState>();
  late final _ssid = TextEditingController(text: widget.state.wifi?.ssid ?? '');
  late final _psk = TextEditingController();
  bool _show = false;

  @override
  void initState() {
    super.initState();
    _ssid.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ssid.dispose();
    _psk.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_form.currentState?.validate() ?? false)) return;
    ref
        .read(provisioningControllerProvider.notifier)
        .submitWifi(WifiCredentials(ssid: _ssid.text.trim(), password: _psk.text));
  }

  @override
  Widget build(BuildContext context) {
    final qr = widget.state.qr!;
    final five = WifiCredentials(ssid: _ssid.text, password: '').looksLike5GHz;
    final retryAfterWifiError = widget.state.wifi != null;
    return Form(
      key: _form,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              leading: const Icon(Icons.sensors),
              title: Text('Устройство ${qr.model}'),
              subtitle: Text('…${qr.shortId} · код проверен'),
              trailing: const Icon(Icons.verified, color: Colors.green),
            ),
          ),
          const SizedBox(height: 16),
          Text('Подключите устройство к Wi-Fi', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 4),
          const Text(
            'Пароль передаётся устройству по Bluetooth в зашифрованном виде и '
            'не сохраняется в приложении.',
          ),
          const SizedBox(height: 16),
          TextFormField(
            key: const ValueKey('wifi-ssid'),
            controller: _ssid,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(labelText: 'Сеть (SSID)', prefixIcon: Icon(Icons.wifi)),
            validator: (v) {
              final s = v?.trim() ?? '';
              if (s.isEmpty) return 'Введите имя сети';
              if (s.length > 32) return 'Имя сети — не длиннее 32 символов';
              return null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('wifi-psk'),
            controller: _psk,
            obscureText: !_show,
            autofocus: retryAfterWifiError,
            decoration: InputDecoration(
              labelText: 'Пароль Wi-Fi',
              prefixIcon: const Icon(Icons.lock_outline),
              suffixIcon: IconButton(
                key: const ValueKey('wifi-psk-toggle'),
                tooltip: _show ? 'Скрыть пароль' : 'Показать пароль',
                icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _show = !_show),
              ),
            ),
            validator: (v) {
              final n = v?.length ?? 0;
              if (n == 0) return null; // открытая сеть
              if (n < 8) return 'Пароль WPA2 — от 8 символов';
              if (n > 63) return 'Пароль WPA2 — не длиннее 63 символов';
              return null;
            },
            onFieldSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 12),
          Card(
            key: const ValueKey('band-warning'),
            color: five
                ? Theme.of(context).colorScheme.errorContainer
                : Theme.of(context).colorScheme.surfaceContainerHighest,
            child: ListTile(
              leading: Icon(five ? Icons.warning_amber : Icons.info_outline),
              title: Text(
                five
                    ? 'Похоже, это сеть 5 ГГц. Устройство её не увидит — выберите сеть 2.4 ГГц.'
                    : 'Устройство поддерживает только Wi-Fi 2.4 ГГц.',
              ),
            ),
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            key: const ValueKey('wifi-submit'),
            onPressed: _submit,
            icon: const Icon(Icons.bluetooth_searching),
            label: const Text('Подключить'),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------ 3–5. прогресс

class _ProgressStep extends ConsumerWidget {
  const _ProgressStep({required this.state});
  final ProvisioningState state;

  static const _steps = [
    (ProvisioningStep.searching, 'Поиск устройства по Bluetooth'),
    (ProvisioningStep.connecting, 'Подключение'),
    (ProvisioningStep.sending, 'Передача Wi-Fi (AES-GCM)'),
    (ProvisioningStep.joiningWifi, 'Устройство подключается к Wi-Fi'),
    (ProvisioningStep.waitingOnline, 'Выход в сеть и привязка к аккаунту'),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = _steps.indexWhere((e) => e.$1 == state.step);
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const Center(child: SizedBox(width: 56, height: 56, child: CircularProgressIndicator())),
        const SizedBox(height: 16),
        Text(
          state.step.label,
          key: const ValueKey('prov-step-label'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (state.step == ProvisioningStep.waitingOnline && state.claimAttempts > 1)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'Ждём, пока устройство выйдет на связь (попытка ${state.claimAttempts})',
              textAlign: TextAlign.center,
            ),
          ),
        const SizedBox(height: 24),
        for (final (i, (_, title)) in _steps.indexed)
          ListTile(
            dense: true,
            leading: i < current
                ? const Icon(Icons.check_circle, color: Colors.green)
                : i == current
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.radio_button_unchecked),
            title: Text(title),
          ),
        const SizedBox(height: 16),
        const Text(
          'Не закрывайте приложение и держите телефон рядом с устройством.',
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}

// ------------------------------------------------------------------ ошибка

void showProvisioningHelp(BuildContext context) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  builder: (c) => const Padding(
    padding: EdgeInsets.fromLTRB(20, 0, 20, 24),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Режим настройки', style: TextStyle(fontWeight: FontWeight.bold)),
        SizedBox(height: 4),
        Text('Индикатор мигает синим. Если нет — удерживайте кнопку SETUP 5 секунд.'),
        SizedBox(height: 12),
        Text('Сброс к заводским настройкам', style: TextStyle(fontWeight: FontWeight.bold)),
        SizedBox(height: 4),
        Text(
          'Удерживайте SETUP 10 секунд, пока индикатор не мигнёт красным трижды. '
          'Устройство забудет Wi-Fi и прежнего владельца, получит новый код привязки.',
        ),
        SizedBox(height: 12),
        Text('Передача от прежнего владельца', style: TextStyle(fontWeight: FontWeight.bold)),
        SizedBox(height: 4),
        Text(
          'Прежний владелец удаляет устройство в приложении и передаёт вам код передачи '
          '(действует 24 часа).',
        ),
      ],
    ),
  ),
);

class _ErrorStep extends ConsumerWidget {
  const _ErrorStep({required this.state});
  final ProvisioningState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final e = state.error ?? ProvisioningError.unknown;
    final ctl = ref.read(provisioningControllerProvider.notifier);
    Widget button(ProvisioningAction a, {required bool primary}) {
      final (label, icon, VoidCallback onTap) = switch (a) {
        ProvisioningAction.retry => ('Повторить', Icons.refresh, ctl.retry),
        ProvisioningAction.editWifi => ('Изменить Wi-Fi', Icons.wifi, ctl.editWifi),
        ProvisioningAction.rescan => ('Сканировать заново', Icons.qr_code_scanner, ctl.reset),
        ProvisioningAction.instructions => (
          'Инструкция',
          Icons.menu_book,
          () => showProvisioningHelp(context),
        ),
        ProvisioningAction.cancel => ('Отмена', Icons.close, () => context.pop()),
      };
      final key = ValueKey('prov-action-${a.name}');
      return primary
          ? FilledButton.icon(key: key, onPressed: onTap, icon: Icon(icon), label: Text(label))
          : OutlinedButton.icon(key: key, onPressed: onTap, icon: Icon(icon), label: Text(label));
    }

    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Icon(Icons.error_outline, size: 56, color: Theme.of(context).colorScheme.error),
        const SizedBox(height: 12),
        Text(
          e.title,
          key: const ValueKey('prov-error-title'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        Text(e.message, key: const ValueKey('prov-error-message'), textAlign: TextAlign.center),
        if (state.errorDetail != null) ...[
          const SizedBox(height: 12),
          Text(
            'Код: ${state.errorDetail}',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 24),
        for (final (i, a) in e.actions.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: button(a, primary: i == 0),
          ),
      ],
    );
  }
}

// ------------------------------------------------------------------ успех

class _SuccessStep extends ConsumerStatefulWidget {
  const _SuccessStep({required this.state});
  final ProvisioningState state;

  @override
  ConsumerState<_SuccessStep> createState() => _SuccessStepState();
}

class _SuccessStepState extends ConsumerState<_SuccessStep> {
  static const rooms = ['Гостиная', 'Кухня', 'Спальня', 'Детская', 'Офис', 'Теплица'];
  late final _name = TextEditingController(text: widget.state.device?.name ?? '');
  String? _room;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _room = widget.state.device?.room;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _done() async {
    final n = _name.text.trim();
    if (n.length < 2 || n.length > 40) {
      setState(() => _error = 'Имя — от 2 до 40 символов');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final id = await ref.read(provisioningControllerProvider.notifier).finish(name: n, room: _room);
      if (mounted) context.go('/devices/$id');
    } catch (e) {
      if (mounted) setState(() => _error = asFailure(e).userMessage);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final el = widget.state.elapsed;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const Icon(Icons.check_circle, color: Colors.green, size: 64),
        const SizedBox(height: 12),
        Text(
          'Устройство добавлено',
          key: const ValueKey('prov-success'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        if (el != null)
          Text(
            'за ${(el.inMilliseconds / 1000).toStringAsFixed(1)} с',
            key: const ValueKey('prov-elapsed'),
            textAlign: TextAlign.center,
          ),
        const SizedBox(height: 24),
        TextField(
          key: const ValueKey('success-name'),
          controller: _name,
          decoration: InputDecoration(labelText: 'Название', errorText: _error),
        ),
        const SizedBox(height: 16),
        Text('Помещение', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final r in rooms)
              ChoiceChip(
                key: ValueKey('room-$r'),
                label: Text(r),
                selected: _room == r,
                onSelected: (v) => setState(() => _room = v ? r : null),
              ),
          ],
        ),
        const SizedBox(height: 24),
        FilledButton(
          key: const ValueKey('success-done'),
          onPressed: _saving ? null : _done,
          child: _saving
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Перейти к устройству'),
        ),
      ],
    );
  }
}
