import 'dart:async';

/// Throttle «первое сразу + последнее в конце окна» (leading + trailing).
/// Используется для UI: 4 Гц для карточек, 2 Гц для графика (Lab 7).
/// Промежуточные значения отбрасываются, ПОСЛЕДНЕЕ всегда доставляется.
StreamTransformer<T, T> throttleLatest<T>(Duration period) {
  return StreamTransformer<T, T>.fromBind((source) {
    late StreamController<T> controller;
    StreamSubscription<T>? sub;
    Timer? timer;
    T? pending;
    var hasPending = false;
    var sourceDone = false;

    void onTimer() {
      if (hasPending) {
        hasPending = false;
        controller.add(pending as T);
        timer = Timer(period, onTimer);
      } else {
        timer = null;
        if (sourceDone) controller.close();
      }
    }

    controller = StreamController<T>(
      sync: true,
      onListen: () {
        sub = source.listen(
          (v) {
            if (timer == null) {
              controller.add(v);
              timer = Timer(period, onTimer);
            } else {
              pending = v;
              hasPending = true;
            }
          },
          onError: controller.addError,
          onDone: () {
            sourceDone = true;
            if (timer == null) controller.close();
          },
        );
      },
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () async {
        timer?.cancel();
        await sub?.cancel();
      },
    );
    return controller.stream;
  });
}
