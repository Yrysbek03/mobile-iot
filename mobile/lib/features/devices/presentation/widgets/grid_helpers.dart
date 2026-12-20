import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/di/providers.dart';
import '../../../../core/widgets/shimmer.dart';

/// Breakpoints по ширине доступной области (а не экрана):
/// < 600 — телефон (2), < 900 — большой телефон/планшет портрет (3),
/// < 1200 — планшет ландшафт (4), иначе — широкий экран/десктоп (6).
int columnsForWidth(double w) {
  if (w < 600) return 2;
  if (w < 900) return 3;
  if (w < 1200) return 4;
  return 6;
}

/// Высота ячейки растёт вместе с textScaler — при 2.0 нет overflow.
double cardExtent(BuildContext context) {
  final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 3.0);
  return 216 * scale;
}

SliverGridDelegate deviceGridDelegate(BuildContext context, double width) =>
    SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columnsForWidth(width),
      mainAxisExtent: cardExtent(context),
      crossAxisSpacing: 8,
      mainAxisSpacing: 8,
    );

/// Shimmer-заглушка сетки на время загрузки.
class DeviceGridSkeleton extends StatelessWidget {
  const DeviceGridSkeleton({super.key, this.count = 8});
  final int count;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) => Shimmer(
        child: GridView.builder(
          padding: const EdgeInsets.all(12),
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: deviceGridDelegate(context, c.maxWidth),
          itemCount: count,
          itemBuilder: (_, _) => const Card(
            elevation: 0,
            child: Padding(
              padding: EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SkeletonBox(height: 18, width: 120),
                  SizedBox(height: 10),
                  SkeletonBox(height: 14, width: 70),
                  SizedBox(height: 14),
                  SkeletonBox(),
                  SizedBox(height: 6),
                  SkeletonBox(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Регистрирует устройство как «видимое», пока виджет построен.
/// GridView.builder строит только элементы в зоне видимости (+cacheExtent),
/// поэтому это и есть подписка по видимости без доп. пакетов.
class VisibilityReporter extends ConsumerStatefulWidget {
  const VisibilityReporter({super.key, required this.deviceId, required this.child});
  final String deviceId;
  final Widget child;

  @override
  ConsumerState<VisibilityReporter> createState() => _VisibilityReporterState();
}

class _VisibilityReporterState extends ConsumerState<VisibilityReporter> {
  late final _registry = ref.read(visibilityRegistryProvider);

  @override
  void initState() {
    super.initState();
    _registry.showInList(widget.deviceId);
  }

  @override
  void didUpdateWidget(VisibilityReporter old) {
    super.didUpdateWidget(old);
    if (old.deviceId != widget.deviceId) {
      _registry
        ..hideFromList(old.deviceId)
        ..showInList(widget.deviceId);
    }
  }

  @override
  void dispose() {
    _registry.hideFromList(widget.deviceId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Плавное появление карточки (staggered).
class AppearAnimation extends StatelessWidget {
  const AppearAnimation({super.key, required this.index, required this.child});
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 250 + 40 * (index % 8)),
      curve: Curves.easeOutCubic,
      builder: (context, v, child) => Opacity(
        opacity: v,
        child: Transform.translate(offset: Offset(0, 12 * (1 - v)), child: child),
      ),
      child: child,
    );
  }
}
