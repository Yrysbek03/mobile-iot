import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';

import '../../../core/di/providers.dart';
import '../domain/auth_entities.dart';

/// Биометрический гейт: если приложение было в фоне дольше [lockAfter],
/// при возврате требуется биометрия (или PIN/пароль устройства — fallback).
///
/// Защищает от «чужой человек взял разблокированный телефон». НЕ защищает
/// от компрометации токена/устройства — настоящая проверка на сервере.
class BiometricGate extends ConsumerStatefulWidget {
  const BiometricGate({
    super.key,
    required this.child,
    this.lockAfter = const Duration(minutes: 5),
    LocalAuthentication? auth,
  }) : _auth = auth;

  final Widget child;
  final Duration lockAfter;
  final LocalAuthentication? _auth;

  @override
  ConsumerState<BiometricGate> createState() => _BiometricGateState();
}

class _BiometricGateState extends ConsumerState<BiometricGate> {
  late final LocalAuthentication _auth = widget._auth ?? LocalAuthentication();
  late final AppLifecycleListener _lifecycle;
  DateTime? _pausedAt;
  bool _locked = false;
  bool _checking = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onHide: () => _pausedAt ??= DateTime.now(),
      onResume: _onResume,
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _onResume() {
    final paused = _pausedAt;
    _pausedAt = null;
    final enabled = ref.read(appPrefsProvider).biometricEnabled;
    final authed = ref.read(authControllerProvider) is Authenticated;
    if (paused == null || !enabled || !authed) return;
    if (DateTime.now().difference(paused) >= widget.lockAfter) {
      setState(() => _locked = true);
      _authenticate();
    }
  }

  Future<void> _authenticate() async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _message = null;
    });
    try {
      final supported = await _auth.isDeviceSupported();
      if (!supported) {
        // Нет ни биометрии, ни PIN — fallback: повторный вход по паролю.
        setState(() => _message = 'Защита устройства не настроена. Войдите по паролю.');
        return;
      }
      final ok = await _auth.authenticate(
        localizedReason: 'Подтвердите, что это вы',
        options: const AuthenticationOptions(
          biometricOnly: false, // разрешаем PIN/пароль устройства как fallback
          stickyAuth: true,
        ),
      );
      if (!mounted) return;
      setState(() {
        _locked = !ok;
        if (!ok) _message = 'Не удалось подтвердить личность.';
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _message = 'Биометрия недоступна (${e.code}). Войдите по паролю.');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _fallbackToPassword() async {
    await ref.read(authControllerProvider.notifier).signOut();
    if (mounted) setState(() => _locked = false);
  }

  @override
  Widget build(BuildContext context) {
    if (!_locked) return widget.child;
    final t = Theme.of(context);
    return Stack(
      children: [
        // содержимое скрыто, чтобы не «подсмотреть» данные
        const Positioned.fill(child: ColoredBox(color: Colors.black)),
        Positioned.fill(
          child: Material(
            color: t.colorScheme.surface,
            child: SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.fingerprint, size: 72, color: t.colorScheme.primary),
                      const SizedBox(height: 16),
                      Text('Приложение заблокировано', style: t.textTheme.titleLarge),
                      if (_message != null) ...[
                        const SizedBox(height: 8),
                        Text(_message!, textAlign: TextAlign.center),
                      ],
                      const SizedBox(height: 24),
                      FilledButton.icon(
                        onPressed: _checking ? null : _authenticate,
                        icon: const Icon(Icons.lock_open),
                        label: const Text('Разблокировать'),
                      ),
                      TextButton(
                        onPressed: _fallbackToPassword,
                        child: const Text('Войти по паролю'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
