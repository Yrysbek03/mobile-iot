/// «—» вместо 0 при отсутствии данных.
const noData = '—';

String formatValue(double? v, {String unit = '', int digits = 1}) {
  if (v == null || !v.isFinite) return noData;
  final s = v.toStringAsFixed(digits);
  final u = displayUnit(unit);
  return u.isEmpty ? s : '$s $u';
}

/// Единицы с сервера к привычному виду: "C" -> "°C", "lux" -> "лк".
String displayUnit(String unit) => switch (unit.trim()) {
      'C' || 'c' || 'degC' || 'celsius' => '°C',
      'F' || 'degF' => '°F',
      'lux' || 'lx' => 'лк',
      'pct' || 'percent' => '%',
      final u => u,
    };

/// Возраст данных: «5 с назад», «3 мин назад», «2 ч назад».
String formatAge(DateTime? ts, DateTime now) {
  if (ts == null) return noData;
  final d = now.toUtc().difference(ts.toUtc());
  if (d.isNegative || d.inSeconds < 5) return 'только что';
  if (d.inSeconds < 60) return '${d.inSeconds} с назад';
  if (d.inMinutes < 60) return '${d.inMinutes} мин назад';
  if (d.inHours < 48) return '${d.inHours} ч назад';
  return '${d.inDays} дн назад';
}

String metricLabel(String metric) => switch (metric) {
      'temperature' || 'temp' => 'Температура',
      'humidity' => 'Влажность',
      'co2' => 'CO₂',
      'pressure' => 'Давление',
      'battery' => 'Батарея',
      'voltage' => 'Напряжение',
      'power' => 'Мощность',
      'energy' => 'Энергия',
      'illuminance' || 'light' || 'lux' => 'Освещённость',
      'soil_moisture' => 'Влажность почвы',
      _ => metric,
    };
