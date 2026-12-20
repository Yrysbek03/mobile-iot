/// Пороговое правило с гистерезисом: тревога поднимается при пересечении
/// [raiseAt] и снимается только после возврата за [clearAt].
/// Между порогами — «мёртвая зона», которая гасит дребезг.
///
/// Пример (upper, raise=30, clear=28):
///   29 -> normal, 30.5 -> RAISE, 29 -> alert (в зоне), 27.9 -> CLEAR.
enum ThresholdState { normal, alert }

enum ThresholdTransition { raised, cleared }

class HysteresisThreshold {
  HysteresisThreshold.upper({required this.raiseAt, required this.clearAt})
      : isUpper = true,
        assert(clearAt < raiseAt, 'upper: clearAt must be < raiseAt');

  HysteresisThreshold.lower({required this.raiseAt, required this.clearAt})
      : isUpper = false,
        assert(clearAt > raiseAt, 'lower: clearAt must be > raiseAt');

  final double raiseAt;
  final double clearAt;
  final bool isUpper;

  ThresholdState _state = ThresholdState.normal;
  ThresholdState get state => _state;

  /// Возвращает переход или null, если состояние не изменилось.
  ThresholdTransition? update(double v) {
    if (!v.isFinite) return null;
    switch (_state) {
      case ThresholdState.normal:
        final crossed = isUpper ? v >= raiseAt : v <= raiseAt;
        if (crossed) {
          _state = ThresholdState.alert;
          return ThresholdTransition.raised;
        }
        return null;
      case ThresholdState.alert:
        final back = isUpper ? v <= clearAt : v >= clearAt;
        if (back) {
          _state = ThresholdState.normal;
          return ThresholdTransition.cleared;
        }
        return null;
    }
  }

  HysteresisThreshold fresh() => isUpper
      ? HysteresisThreshold.upper(raiseAt: raiseAt, clearAt: clearAt)
      : HysteresisThreshold.lower(raiseAt: raiseAt, clearAt: clearAt);
}
