import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/env.dart';
import '../../../../core/di/providers.dart';
import '../../domain/repositories/realtime_source.dart';

/// Жизненный цикл live-соединения:
///  * paused/hidden  -> закрыть MQTT/WS (батарея, трафик, нет «призраков»);
///  * resumed        -> переподключиться (+ catch-up) и обновить состояние по REST.
class RealtimeLifecycleBinder extends ConsumerStatefulWidget {
  const RealtimeLifecycleBinder({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<RealtimeLifecycleBinder> createState() => _RealtimeLifecycleBinderState();
}

class _RealtimeLifecycleBinderState extends ConsumerState<RealtimeLifecycleBinder> {
  late final AppLifecycleListener _listener;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(
      onPause: _onPause,
      onResume: _onResume,
    );
    ref.listenManual<RealtimeSource?>(
      realtimeSourceProvider,
      (prev, next) {
        if (prev != null && prev != next) prev.stop();
        if (next != null && _foreground) next.start();
      },
      fireImmediately: true,
    );
  }

  void _onPause() {
    if (Env.keepRealtimeInBackground) return; // замер «до» (Lab 12, 13c)
    _foreground = false;
    ref.read(realtimeSourceProvider)?.stop();
  }

  void _onResume() {
    _foreground = true;
    final src = ref.read(realtimeSourceProvider);
    if (src == null) return;
    src.start();
    ref.read(deviceRepositoryProvider).refresh().catchError((_) {});
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
