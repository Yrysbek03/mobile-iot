/// Справочник известных метрик: допустимые единицы и физически
/// осмысленный диапазон. Если симулятор шлёт другие имена метрик —
/// добавьте их сюда (или в [aliases]).
class MetricSpec {
  const MetricSpec({
    required this.name,
    required this.unit,
    required this.min,
    required this.max,
    this.unitAliases = const {},
  });

  final String name;
  final String unit;
  final double min;
  final double max;
  final Set<String> unitAliases;

  bool acceptsUnit(String u) {
    final n = u.trim().toLowerCase();
    return n == unit.toLowerCase() || unitAliases.contains(n);
  }

  bool inRange(double v) => v >= min && v <= max;
}

class MetricCatalog {
  const MetricCatalog(this.specs, {this.aliases = const {}});

  final Map<String, MetricSpec> specs;
  final Map<String, String> aliases;

  MetricSpec? lookup(String metric) {
    final key = metric.trim().toLowerCase();
    return specs[key] ?? specs[aliases[key]];
  }

  static const standard = MetricCatalog(
    {
      'temperature': MetricSpec(
        name: 'temperature',
        unit: '°C',
        min: -40,
        max: 85,
        unitAliases: {'c', 'celsius', 'degc', '°c'},
      ),
      'humidity': MetricSpec(
        name: 'humidity',
        unit: '%',
        min: 0,
        max: 100,
        unitAliases: {'%rh', 'rh', 'percent'},
      ),
      'co2': MetricSpec(
        name: 'co2',
        unit: 'ppm',
        min: 250,
        max: 10000,
      ),
      'pressure': MetricSpec(
        name: 'pressure',
        unit: 'hPa',
        min: 800,
        max: 1100,
        unitAliases: {'hpa', 'mbar'},
      ),
      'battery': MetricSpec(
        name: 'battery',
        unit: '%',
        min: 0,
        max: 100,
        unitAliases: {'percent'},
      ),
      'voltage': MetricSpec(
        name: 'voltage',
        unit: 'V',
        min: 0,
        max: 400,
        unitAliases: {'v', 'volt'},
      ),
      'power': MetricSpec(
        name: 'power',
        unit: 'W',
        min: 0,
        max: 100000,
        unitAliases: {'w', 'watt'},
      ),
      'energy': MetricSpec(
        name: 'energy',
        unit: 'kWh',
        min: 0,
        max: 1e7,
        unitAliases: {'kwh'},
      ),
      'illuminance': MetricSpec(
        name: 'illuminance',
        unit: 'lx',
        min: 0,
        max: 200000,
        unitAliases: {'lux'},
      ),
      'soil_moisture': MetricSpec(
        name: 'soil_moisture',
        unit: '%',
        min: 0,
        max: 100,
      ),
    },
    aliases: {
      'temp': 'temperature',
      't': 'temperature',
      'hum': 'humidity',
      'h': 'humidity',
      'light': 'illuminance',
      'lux': 'illuminance',
    },
  );
}
