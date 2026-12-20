import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../domain/entities/device.dart';

/// Семантические токены статусов (ThemeExtension) — разные значения
/// для светлой и тёмной темы. Статус всегда = цвет + иконка + текст.
@immutable
class StatusColors extends ThemeExtension<StatusColors> {
  const StatusColors({
    required this.online,
    required this.stale,
    required this.offline,
    required this.unknown,
    required this.onStatus,
  });

  final Color online;
  final Color stale;
  final Color offline;
  final Color unknown;
  final Color onStatus;

  static const light = StatusColors(
    online: Color(0xFF1B7F3B),
    stale: Color(0xFF9A6700),
    offline: Color(0xFFB3261E),
    unknown: Color(0xFF5F6368),
    onStatus: Colors.white,
  );

  static const dark = StatusColors(
    online: Color(0xFF6DD58C),
    stale: Color(0xFFF2C14E),
    offline: Color(0xFFFF8A80),
    unknown: Color(0xFFB0B4BA),
    onStatus: Color(0xFF111111),
  );

  Color of(DeviceStatus s) => switch (s) {
        DeviceStatus.online => online,
        DeviceStatus.stale => stale,
        DeviceStatus.offline => offline,
        DeviceStatus.unknown => unknown,
      };

  @override
  StatusColors copyWith({
    Color? online,
    Color? stale,
    Color? offline,
    Color? unknown,
    Color? onStatus,
  }) =>
      StatusColors(
        online: online ?? this.online,
        stale: stale ?? this.stale,
        offline: offline ?? this.offline,
        unknown: unknown ?? this.unknown,
        onStatus: onStatus ?? this.onStatus,
      );

  @override
  StatusColors lerp(ThemeExtension<StatusColors>? other, double t) {
    if (other is! StatusColors) return this;
    return StatusColors(
      online: Color.lerp(online, other.online, t)!,
      stale: Color.lerp(stale, other.stale, t)!,
      offline: Color.lerp(offline, other.offline, t)!,
      unknown: Color.lerp(unknown, other.unknown, t)!,
      onStatus: Color.lerp(onStatus, other.onStatus, t)!,
    );
  }
}

extension StatusColorsX on BuildContext {
  StatusColors get statusColors =>
      Theme.of(this).extension<StatusColors>() ?? StatusColors.light;
}

class AppTheme {
  const AppTheme._();

  static const seed = Color(0xFF00696D);

  static ThemeData light() => _build(Brightness.light, StatusColors.light);
  static ThemeData dark() => _build(Brightness.dark, StatusColors.dark);

  static ThemeData _build(Brightness b, StatusColors status) {
    final scheme = ColorScheme.fromSeed(seedColor: seed, brightness: b);
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      extensions: [status],
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(builders: {
        TargetPlatform.android: ZoomPageTransitionsBuilder(),
        TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      }),
    );
  }
}

IconData statusIcon(DeviceStatus s) => switch (s) {
      DeviceStatus.online => Icons.check_circle,
      DeviceStatus.stale => Icons.schedule,
      DeviceStatus.offline => Icons.cloud_off,
      DeviceStatus.unknown => Icons.help_outline,
    };

String statusLabel(DeviceStatus s) => switch (s) {
      DeviceStatus.online => 'В сети',
      DeviceStatus.stale => 'Данные устарели',
      DeviceStatus.offline => 'Не в сети',
      DeviceStatus.unknown => 'Неизвестно',
    };
