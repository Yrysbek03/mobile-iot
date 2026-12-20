import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../../../core/metrics/latency_recorder.dart';
import '../../../core/widgets/formatters.dart';
import '../../devices/domain/entities/entities.dart';
import '../../devices/domain/repositories/realtime_source.dart';
import '../domain/ble_link_fsm.dart';
import '../domain/ble_service.dart';
import '../domain/gatt_codec.dart';
import '../domain/gatt_profile.dart';
import 'ble_providers.dart';

String bleLinkText(BleLinkState s) => switch (s) {
      BleLinkState.idle => 'Не подключено',
      BleLinkState.checking => 'Проверяем Bluetooth и разрешения…',
      BleLinkState.needPermission => 'Нет разрешения на Bluetooth',
      BleLinkState.adapterOff => 'Bluetooth выключен',
      BleLinkState.connecting => 'Подключаемся…',
      BleLinkState.discovering => 'Читаем сервисы устройства…',
      BleLinkState.subscribing => 'Подписываемся на данные…',
      BleLinkState.ready => 'Подключено, данные идут',
      BleLinkState.reconnecting => 'Связь потеряна, переподключаемся…',
      BleLinkState.failed => 'Не удалось подключиться',
    };

/// Экран «Локальное подключение»: переключатель Cloud/Local, разрешения,
/// сканирование с фильтром по service UUID, подключение, сведения об
/// устройстве и замеры для отчёта. Вся логика — в контроллерах и источнике.
class BleScreen extends ConsumerWidget {
  const BleScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(transportModeProvider);
    final scan = ref.watch(bleScanControllerProvider);
    final ctrl = ref.read(bleScanControllerProvider.notifier);
    final link = ref.watch(bleLinkStateProvider).valueOrNull ?? BleLinkState.idle;
    final info = ref.watch(bleDeviceInfoProvider).valueOrNull;
    final src = ref.watch(bleTelemetrySourceProvider);
    final t = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Локальное подключение')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Источник данных', style: t.textTheme.titleSmall),
          const SizedBox(height: 8),
          SegmentedButton<TransportMode>(
            key: const ValueKey('transport-mode'),
            segments: const [
              ButtonSegment(
                value: TransportMode.cloud,
                icon: Icon(Icons.cloud_outlined),
                label: Text('Облако'),
              ),
              ButtonSegment(
                value: TransportMode.local,
                icon: Icon(Icons.bluetooth),
                label: Text('Локально (BLE)'),
              ),
            ],
            selected: {mode},
            onSelectionChanged: (s) => ref.read(transportModeProvider.notifier).set(s.first),
          ),
          const SizedBox(height: 4),
          Text(
            mode == TransportMode.local
                ? 'Данные и команды идут напрямую по Bluetooth — интернет не нужен.'
                : 'Данные идут через сервер. Локальный режим работает без интернета.',
            style: t.textTheme.bodySmall,
          ),
          if (Env.bleMode != 'real')
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                Env.bleMode == 'sim'
                    ? 'Режим симулятора: GATT поверх TCP (${Env.bleSimHost}:${Env.bleSimPort}).'
                    : 'Режим fake: виртуальное устройство в памяти приложения.',
                style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.tertiary),
              ),
            ),
          const SizedBox(height: 16),
          _LinkCard(link: link, info: info, error: src.lastError, encrypted: src.encrypted),
          const SizedBox(height: 16),
          _Preconditions(state: scan, ctrl: ctrl),
          if (scan.ready) ...[
            Row(
              children: [
                Expanded(child: Text('Устройства рядом', style: t.textTheme.titleSmall)),
                if (scan.scanning)
                  TextButton.icon(
                    onPressed: ctrl.stopScan,
                    icon: const SizedBox(
                        width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                    label: const Text('Остановить'),
                  )
                else
                  FilledButton.tonalIcon(
                    key: const ValueKey('ble-scan'),
                    onPressed: scan.connectingTo != null ? null : ctrl.startScan,
                    icon: const Icon(Icons.bluetooth_searching),
                    label: const Text('Найти'),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Ищем только устройства с сервисом 0x181A — так быстрее и экономнее.',
              style: t.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            if (scan.error != null)
              _Notice(
                icon: Icons.error_outline,
                color: t.colorScheme.error,
                text: scan.error!.userMessage,
                action: TextButton(onPressed: ctrl.startScan, child: const Text('Повторить')),
              ),
            if (scan.results.isEmpty && scan.scanFinished && scan.error == null)
              _Notice(
                icon: Icons.search_off,
                color: t.colorScheme.outline,
                text: 'За ${BleScanController.scanTimeout.inSeconds} с ничего не найдено. '
                    'Проверьте питание устройства и поднесите телефон ближе.',
                action: TextButton(onPressed: ctrl.startScan, child: const Text('Искать снова')),
              ),
            for (final r in scan.results)
              _ScanTile(
                result: r,
                busy: scan.connectingTo == r.remoteId,
                enabled: scan.connectingTo == null,
                onTap: () async {
                  final ok = await ctrl.connect(r);
                  if (ok && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Подключено. Режим «Локально» включён.')));
                  }
                },
              ),
          ],
          const SizedBox(height: 24),
          const _Measurements(),
        ],
      ),
    );
  }
}

class _LinkCard extends ConsumerWidget {
  const _LinkCard({required this.link, required this.info, this.error, required this.encrypted});
  final BleLinkState link;
  final BleDeviceInfo? info;
  final String? error;
  final bool encrypted;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context);
    final ready = link == BleLinkState.ready;
    final busy = BleTelemetrySourceStatus.isBusy(link);
    final i = info;
    return Card(
      elevation: 0,
      color: t.colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (busy)
                  const SizedBox(
                      width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Icon(
                    ready ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
                    color: ready ? Colors.green : t.colorScheme.outline,
                  ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(bleLinkText(link),
                      key: const ValueKey('ble-link-text'), style: t.textTheme.titleMedium),
                ),
              ],
            ),
            if (error != null && !ready) ...[
              const SizedBox(height: 8),
              Text(error!, style: TextStyle(color: t.colorScheme.error)),
            ],
            if (i != null) ...[
              const Divider(height: 24),
              _kv(t, 'Устройство', i.name),
              _kv(t, 'Серийный номер', i.serial),
              _kv(t, 'Производитель', i.manufacturer ?? noData),
              _kv(t, 'Модель', i.model ?? noData),
              _kv(t, 'Прошивка', i.firmware ?? noData),
              _kv(t, 'Батарея', i.batteryPercent == null ? noData : '${i.batteryPercent} %'),
              _kv(
                t,
                'Сигнал',
                i.rssi == null
                    ? noData
                    : '${i.rssi} дБм · примерно ${estimateDistanceMeters(i.rssi!)} м',
              ),
              _kv(t, 'MTU', '${i.mtu} (данных в записи: ${i.mtu - 3} байт)'),
              _kv(t, 'Команды', encrypted ? 'AES-256-GCM + счётчик от повторов' : 'без шифрования'),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  if (ready)
                    FilledButton.tonalIcon(
                      onPressed: () => context.go('/devices/${i.serial}'),
                      icon: const Icon(Icons.open_in_new),
                      label: const Text('Открыть устройство'),
                    ),
                  OutlinedButton.icon(
                    key: const ValueKey('ble-disconnect'),
                    onPressed: () => ref.read(bleTelemetrySourceProvider).forget(),
                    icon: const Icon(Icons.link_off),
                    label: const Text('Отключить'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  static Widget _kv(ThemeData t, String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 130, child: Text(k, style: t.textTheme.bodySmall)),
            Expanded(child: Text(v, style: t.textTheme.bodyMedium)),
          ],
        ),
      );
}

/// Вспомогательное: какие состояния показывать спиннером.
class BleTelemetrySourceStatus {
  const BleTelemetrySourceStatus._();
  static bool isBusy(BleLinkState s) =>
      s == BleLinkState.checking ||
      s == BleLinkState.connecting ||
      s == BleLinkState.discovering ||
      s == BleLinkState.subscribing ||
      s == BleLinkState.reconnecting;
}

/// Карточки «что мешает сканировать» — все состояния разрешений и адаптера.
class _Preconditions extends StatelessWidget {
  const _Preconditions({required this.state, required this.ctrl});
  final BleScanState state;
  final BleScanController ctrl;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    if (state.adapter == BleAdapterState.unsupported) {
      return _Notice(
        key: const ValueKey('ble-unsupported'),
        icon: Icons.bluetooth_disabled,
        color: c.error,
        text: 'На этом устройстве нет Bluetooth LE. На стандартном эмуляторе Android '
            'его тоже нет — используйте телефон или режим симулятора.',
      );
    }
    switch (state.permission) {
      case null:
        return const SizedBox.shrink();
      case BlePermissionStatus.denied:
        return _Notice(
          key: const ValueKey('ble-perm-denied'),
          icon: Icons.lock_outline,
          color: c.primary,
          text: 'Чтобы найти устройство, приложению нужен доступ к Bluetooth '
              '(«Устройства поблизости»). Местоположение мы не определяем.',
          action: FilledButton(
            onPressed: ctrl.ensurePermissions,
            child: const Text('Разрешить'),
          ),
        );
      case BlePermissionStatus.permanentlyDenied:
        return _Notice(
          key: const ValueKey('ble-perm-permanent'),
          icon: Icons.settings_suggest_outlined,
          color: c.error,
          text: 'Доступ к Bluetooth запрещён, и система больше не показывает запрос. '
              'Откройте настройки приложения → Разрешения → «Устройства поблизости».',
          action: FilledButton(
            onPressed: ctrl.openSettings,
            child: const Text('Открыть настройки'),
          ),
          secondary: TextButton(
            onPressed: ctrl.refreshPreconditions,
            child: const Text('Я разрешил'),
          ),
        );
      case BlePermissionStatus.restricted:
        return _Notice(
          key: const ValueKey('ble-perm-restricted'),
          icon: Icons.admin_panel_settings_outlined,
          color: c.error,
          text: 'Bluetooth ограничен политикой устройства (родительский контроль или MDM).',
        );
      case BlePermissionStatus.granted:
        break;
    }
    if (state.adapter == BleAdapterState.off) {
      return _Notice(
        key: const ValueKey('ble-adapter-off'),
        icon: Icons.bluetooth_disabled,
        color: c.primary,
        text: 'Bluetooth выключен.',
        action: FilledButton(onPressed: ctrl.enableAdapter, child: const Text('Включить')),
      );
    }
    return const SizedBox.shrink();
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    super.key,
    required this.icon,
    required this.color,
    required this.text,
    this.action,
    this.secondary,
  });
  final IconData icon;
  final Color color;
  final String text;
  final Widget? action;
  final Widget? secondary;

  @override
  Widget build(BuildContext context) => Card(
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: color.withValues(alpha: 0.5)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, color: color),
                  const SizedBox(width: 12),
                  Expanded(child: Text(text)),
                ],
              ),
              if (action != null || secondary != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Wrap(spacing: 8, children: [?action, ?secondary]),
                ),
            ],
          ),
        ),
      );
}

class _ScanTile extends StatelessWidget {
  const _ScanTile({
    required this.result,
    required this.busy,
    required this.enabled,
    required this.onTap,
  });
  final BleScanResult result;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  static const _bars = [
    Icons.signal_cellular_alt_1_bar,
    Icons.signal_cellular_alt_1_bar,
    Icons.signal_cellular_alt_2_bar,
    Icons.signal_cellular_alt,
    Icons.signal_cellular_alt,
  ];

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      child: ListTile(
        key: ValueKey('ble-result-${result.remoteId}'),
        leading: Icon(_bars[result.signalBars],
            color: result.signalBars >= 2 ? c.primary : c.outline),
        title: Text(result.name.isEmpty ? 'Без имени' : result.name),
        subtitle: Text('${result.rssi} дБм · примерно ${result.distanceMeters} м'),
        trailing: busy
            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.chevron_right),
        enabled: enabled && result.connectable,
        onTap: onTap,
      ),
    );
  }
}

/// Замеры для отчёта Lab 8 (эксперименты 12a и 12b).
class _Measurements extends ConsumerStatefulWidget {
  const _Measurements();

  @override
  ConsumerState<_Measurements> createState() => _MeasurementsState();
}

class _MeasurementsState extends ConsumerState<_Measurements> {
  String? _progress;

  static String _fmt(LatencyRecorder r) => r.count == 0
      ? noData
      : 'p50 ${r.p50} мс · p95 ${r.p95} мс · n=${r.count}\n${r.samples.join(', ')}';

  Future<void> _run(Future<void> Function(void Function(String) report) body) async {
    if (_progress != null) return;
    setState(() => _progress = 'Запуск…');
    try {
      await body((s) {
        if (mounted) setState(() => _progress = s);
      });
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Замер прерван: $e')));
      }
    } finally {
      if (mounted) setState(() => _progress = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final first = ref.watch(bleFirstValueLatencyProvider);
    final cmd = ref.watch(commandLatencyProvider);
    final ready = ref.watch(bleLinkStateProvider).valueOrNull == BleLinkState.ready;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Замеры (для отчёта)', style: t.textTheme.titleSmall),
        const SizedBox(height: 8),
        Text('Подключение → первое значение', style: t.textTheme.labelMedium),
        SelectableText(_fmt(first)),
        const SizedBox(height: 8),
        Text('Команда → подтверждение устройства', style: t.textTheme.labelMedium),
        SelectableText(_fmt(cmd)),
        const SizedBox(height: 8),
        if (_progress != null) Text(_progress!, style: t.textTheme.bodySmall),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton(
              onPressed: _progress != null
                  ? null
                  : () => _run((report) => runFirstValueBenchmark(ref, report: report)),
              child: const Text('10 × скан → значение'),
            ),
            OutlinedButton(
              onPressed: !ready || _progress != null
                  ? null
                  : () => _run((report) => runCommandBenchmark(ref, report: report)),
              child: const Text('10 × команда'),
            ),
            TextButton(
              onPressed: () {
                first.clear();
                cmd.clear();
                setState(() {});
              },
              child: const Text('Сбросить'),
            ),
          ],
        ),
      ],
    );
  }
}

/// Эксперимент 12a: [n] раз «скан с фильтром -> connect -> первое notify».
/// В [bleFirstValueLatencyProvider] попадает время от connect; здесь к нему
/// добавляется время скана — полный путь «скан -> значение».
Future<void> runFirstValueBenchmark(
  WidgetRef ref, {
  int n = 10,
  required void Function(String) report,
}) async {
  final ble = ref.read(bleServiceProvider);
  final src = ref.read(bleTelemetrySourceProvider);
  final rec = ref.read(bleFirstValueLatencyProvider)..clear();
  for (var i = 1; i <= n; i++) {
    report('Цикл $i из $n: скан…');
    await src.forget();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final sw = Stopwatch()..start();
    final found = await ble
        .scan(withServices: [GattUuids.envService])
        .firstWhere((r) => r.isNotEmpty, orElse: () => const [])
        .timeout(const Duration(seconds: 12), onTimeout: () => const []);
    await ble.stopScan();
    if (found.isEmpty) throw const BleException(BleErrorCode.deviceNotFound, 'не найдено');
    report('Цикл $i из $n: подключение…');
    final firstValue = src.events.firstWhere((e) => e is TelemetryEvent);
    await src.connectTo(found.first);
    await firstValue.timeout(const Duration(seconds: 15));
    sw.stop();
    // заменяем «от connect» на полный путь от начала скана
    final samples = rec.samples.toList();
    rec.clear();
    for (final s in samples.take(samples.length - 1)) {
      rec.add(Duration(milliseconds: s));
    }
    rec.add(sw.elapsed);
  }
}

/// Эксперимент 12b: [n] команд реле по BLE, latency до ответа устройства.
Future<void> runCommandBenchmark(
  WidgetRef ref, {
  int n = 10,
  required void Function(String) report,
}) async {
  final info = ref.read(bleDeviceInfoProvider).valueOrNull;
  if (info == null) return;
  final repo = ref.read(deviceRepositoryProvider);
  ref.read(commandLatencyProvider).clear();
  var on = false;
  for (var i = 1; i <= n; i++) {
    report('Команда $i из $n…');
    on = !on;
    await repo
        .sendCommand(_benchCommand(info.serial, on))
        .firstWhere((u) => u.phase.isTerminal)
        .timeout(const Duration(seconds: 12));
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
}

DeviceCommand _benchCommand(String deviceId, bool on) => DeviceCommand(
      commandId: const Uuid().v4(),
      deviceId: deviceId,
      name: 'set_power',
      params: {'on': on},
      createdAt: DateTime.now().toUtc(),
    );
