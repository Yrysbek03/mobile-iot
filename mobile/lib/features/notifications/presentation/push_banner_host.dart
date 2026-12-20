import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/router/app_router.dart';
import '../domain/app_alert.dart';
import 'notifications_providers.dart';

/// ScaffoldMessenger всего приложения — баннер виден на любом экране.
final rootMessengerKey = GlobalKey<ScaffoldMessengerState>();

/// Foreground: некритичное событие — ненавязчивый in-app баннер вместо
/// системного уведомления (п. 5). Критичное PushService показывает системным.
class PushBannerHost extends ConsumerStatefulWidget {
  const PushBannerHost({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<PushBannerHost> createState() => _PushBannerHostState();
}

class _PushBannerHostState extends ConsumerState<PushBannerHost> {
  StreamSubscription<AppAlert>? _sub;
  Timer? _hide;

  void _bind() {
    _sub?.cancel();
    final svc = ref.read(pushServiceProvider);
    _sub = svc?.banners.listen(_show);
    debugPrint('PUSH banner-host bound=${svc != null}');
  }

  void _show(AppAlert a) {
    final m = rootMessengerKey.currentState;
    debugPrint('PUSH banner ${a.dedupKey} messenger=${m != null}');
    if (m == null) return;
    m.clearMaterialBanners();
    m.showMaterialBanner(MaterialBanner(
      key: ValueKey('inapp-${a.dedupKey}'),
      leading: Icon(a.level == AlertLevel.warning ? Icons.warning_amber : Icons.info_outline),
      content: Text('${a.title}\n${a.body}'),
      actions: [
        TextButton(onPressed: m.hideCurrentMaterialBanner, child: const Text('Скрыть')),
        TextButton(
          onPressed: () {
            m.hideCurrentMaterialBanner();
            ref.read(routerProvider).go(a.route);
          },
          child: const Text('Открыть'),
        ),
      ],
    ));
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 6), () => rootMessengerKey.currentState?.hideCurrentMaterialBanner());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _bind());
  }

  @override
  void dispose() {
    _sub?.cancel();
    _hide?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(pushServiceProvider, (_, _) => _bind());
    return widget.child;
  }
}
