import 'package:flutter/material.dart';

/// 球面与自绘平面之间的连续投影过渡。
///
/// 0–0.82 只渲染同一张、持续变形的经纬几何；最后 18% 仅用于把平面层的
/// Widget 控件（省名、图例、InteractiveViewer）平滑交接进来，避免硬切换。
class TravelMapMorph extends StatefulWidget {
  const TravelMapMorph({
    super.key,
    required this.sphereActive,
    required this.disableAnimations,
    required this.sphereBuilder,
    required this.flatBuilder,
  });

  final bool sphereActive;
  final bool disableAnimations;
  final Widget Function(BuildContext context, double morph) sphereBuilder;
  final WidgetBuilder flatBuilder;

  @override
  State<TravelMapMorph> createState() => _TravelMapMorphState();
}

class _TravelMapMorphState extends State<TravelMapMorph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
    value: widget.sphereActive ? 0 : 1,
  );

  @override
  void didUpdateWidget(covariant TravelMapMorph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sphereActive == widget.sphereActive &&
        oldWidget.disableAnimations == widget.disableAnimations) {
      return;
    }
    final target = widget.sphereActive ? 0.0 : 1.0;
    _controller.stop();
    if (widget.disableAnimations || MediaQuery.disableAnimationsOf(context)) {
      _controller.value = target;
    } else {
      _controller.animateTo(
        target,
        duration: const Duration(milliseconds: 460),
        curve: Curves.easeInOutCubic,
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final t = _controller.value.clamp(0.0, 1.0).toDouble();
        final buildSphere = t < 1.0 || widget.sphereActive;
        final buildFlat = t > 0.82 || (!widget.sphereActive && t == 1.0);
        final flatOpacity = ((t - 0.82) / 0.18).clamp(0.0, 1.0).toDouble();
        return Stack(
          key: const ValueKey('travel-map-morph'),
          fit: StackFit.expand,
          children: <Widget>[
            if (buildSphere)
              Positioned.fill(child: widget.sphereBuilder(context, t)),
            if (buildFlat)
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: t < 1.0,
                  child: ExcludeSemantics(
                    excluding: t < 1.0,
                    child: Opacity(
                      opacity: flatOpacity,
                      child: widget.flatBuilder(context),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
