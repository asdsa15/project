// LifeOS v2.4 三套首页模板视觉组件（对照 2.4 布局样稿实现）：
//  1. 山水日常（mountains）：薄雾层峦 + 暖日 + 飞鸟，青绿低饱和山色，自然淡出到页面底色
//  2. 纸页时光（timeline）：米黄纸色 + 超大日期数字 + 细墨分隔线
//  3. 随听随读（leisure）：居中书封 + 半露黑胶唱片插画 + 圆角主按钮（无数据时诚实提示导入，不造假进度）
import 'package:flutter/material.dart';

import '../../utils/home_template_prefs.dart';

import '../../theme/template_style.dart';
export '../../theme/template_style.dart';

/// 顶栏可点按的模板切换胶囊（直接循环预览/切换三套模板）。
class HomeTemplateCyclePill extends StatelessWidget {
  const HomeTemplateCyclePill({
    super.key,
    required this.template,
    required this.style,
    required this.inkColor,
    required this.onTap,
  });

  final HomeTemplate template;
  final HomeTemplateStyle style;
  final Color inkColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: style.cardBg.withValues(alpha: 0.72),
      shape: StadiumBorder(
        side: BorderSide(color: style.accent.withValues(alpha: 0.35)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('home_template_cycle_btn'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.layers_outlined, size: 14, color: style.accent),
              const SizedBox(width: 4),
              Text(
                template.label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: inkColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 本地矢量薄雾山景背景（含暖日、远飞鸟、三层柔和山影并淡出到页面底色）。
class MistyMountainBackdrop extends StatelessWidget {
  const MistyMountainBackdrop({
    super.key,
    required this.seedColor,
    required this.backgroundColor,
    required this.dark,
    required this.child,
    this.heroTopColor,
  });

  final Color seedColor;
  final Color backgroundColor;
  final bool dark;
  final Color? heroTopColor;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: CustomPaint(
        painter: _MistyMountainPainter(
          seedColor: seedColor,
          backgroundColor: backgroundColor,
          heroTopColor: heroTopColor,
          dark: dark,
        ),
        child: child,
      ),
    );
  }
}

class _MistyMountainPainter extends CustomPainter {
  const _MistyMountainPainter({
    required this.seedColor,
    required this.backgroundColor,
    required this.dark,
    this.heroTopColor,
  });

  final Color seedColor;
  final Color backgroundColor;
  final Color? heroTopColor;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    final top =
        heroTopColor ??
        Color.lerp(backgroundColor, seedColor, dark ? 0.28 : 0.18)!;

    // 1. 天空渐变
    final skyPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          top,
          Color.lerp(top, backgroundColor, 0.55)!,
          backgroundColor,
        ],
        stops: const <double>[0.0, 0.72, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, w, h));
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), skyPaint);

    // 2. 柔和暖日（避开右上文字区，置于右侧山脊上方开阔天空）
    final sunCenter = Offset(w * 0.84, h * 0.56);
    final sunRadius = (h * 0.11).clamp(13.0, 22.0);
    canvas.drawCircle(
      sunCenter,
      sunRadius,
      Paint()
        ..color = Color.lerp(
          seedColor,
          const Color(0xFFF2A572),
          0.45,
        )!.withValues(alpha: dark ? 0.45 : 0.62),
    );

    // 3. 两只极简飞鸟（避开文字与胶囊）
    final birdPaint = Paint()
      ..color = seedColor.withValues(alpha: dark ? 0.36 : 0.44)
      ..strokeWidth = 1.3
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    void drawBird(Offset c, double s) {
      final path = Path()
        ..moveTo(c.dx - s, c.dy)
        ..quadraticBezierTo(c.dx - s * 0.45, c.dy - s * 0.55, c.dx, c.dy)
        ..quadraticBezierTo(c.dx + s * 0.45, c.dy - s * 0.55, c.dx + s, c.dy);
      canvas.drawPath(path, birdPaint);
    }

    drawBird(Offset(w * 0.67, h * 0.44), 6.5);
    drawBird(Offset(w * 0.73, h * 0.40), 8.0);

    // 4. 远山层
    final farPath = Path()
      ..moveTo(0, h * 0.72)
      ..quadraticBezierTo(w * 0.18, h * 0.50, w * 0.40, h * 0.66)
      ..quadraticBezierTo(w * 0.68, h * 0.44, w, h * 0.64)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      farPath,
      Paint()
        ..color = Color.lerp(
          backgroundColor,
          seedColor,
          dark ? 0.32 : 0.24,
        )!.withValues(alpha: dark ? 0.55 : 0.65),
    );

    // 5. 中山层
    final midPath = Path()
      ..moveTo(0, h * 0.80)
      ..quadraticBezierTo(w * 0.28, h * 0.56, w * 0.56, h * 0.74)
      ..quadraticBezierTo(w * 0.80, h * 0.54, w, h * 0.72)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      midPath,
      Paint()
        ..color = Color.lerp(
          backgroundColor,
          seedColor,
          dark ? 0.40 : 0.34,
        )!.withValues(alpha: dark ? 0.42 : 0.44),
    );

    // 6. 近山淡出至背景色
    final nearPath = Path()
      ..moveTo(0, h * 0.86)
      ..quadraticBezierTo(w * 0.32, h * 0.70, w * 0.62, h * 0.84)
      ..quadraticBezierTo(w * 0.85, h * 0.72, w, h * 0.86)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      nearPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Color.lerp(
              backgroundColor,
              seedColor,
              dark ? 0.46 : 0.40,
            )!.withValues(alpha: dark ? 0.36 : 0.32),
            backgroundColor,
          ],
        ).createShader(Rect.fromLTWH(0, h * 0.68, w, h * 0.32)),
    );
  }

  @override
  bool shouldRepaint(covariant _MistyMountainPainter oldDelegate) =>
      oldDelegate.seedColor != seedColor ||
      oldDelegate.backgroundColor != backgroundColor ||
      oldDelegate.heroTopColor != heroTopColor ||
      oldDelegate.dark != dark;
}

/// 纸页时光模板：大日期数字 + 星期/天气/摘要 + 细墨分隔线。
class PaperTimelineHero extends StatelessWidget {
  const PaperTimelineHero({
    super.key,
    required this.dayNumber,
    required this.weekdayLabel,
    required this.summaryLabel,
    required this.style,
    required this.inkColor,
    required this.secondaryInkColor,
  });

  final int dayNumber;
  final String weekdayLabel;
  final String summaryLabel;
  final HomeTemplateStyle style;
  final Color inkColor;
  final Color secondaryInkColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('home_paper_timeline_hero'),
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 14),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: style.inkBorder(inkColor), width: 1.0),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Text(
            dayNumber.toString().padLeft(2, '0'),
            style: TextStyle(
              fontSize: 54,
              height: 0.96,
              fontWeight: FontWeight.w500,
              fontFamily: 'serif',
              color: style.accent,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  weekdayLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: inkColor,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  summaryLabel,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, color: secondaryInkColor),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

extension on HomeTemplateStyle {
  Color inkBorder(Color ink) => ink.withValues(alpha: 0.24);
}

/// 随听随读模板的居中书封 + 半露黑胶插画卡片。
/// 无本地内容时不显示虚假进度，只提供真实「本地阅读 / 本地音乐 / 切回山水日常」操作。
/// 读取中与读取失败各有独立文案，失败时由 [onRetry] 提供重试，不再伪装成空态。
/// 空态的纯装饰插画可在本地折叠（默认展开），折叠后空态说明与全部操作仍然保留。
class LeisureContinueCard extends StatefulWidget {
  const LeisureContinueCard({
    super.key,
    required this.backgroundColor,
    required this.borderColor,
    required this.accentColor,
    required this.inkColor,
    required this.secondaryInkColor,
    this.title,
    this.subtitle,
    this.music = false,
    this.isLoading = false,
    this.errorText,
    this.onRetry,
    required this.onOpenReader,
    required this.onOpenMusic,
    this.onSwitchToDaily,
  });

  final Color backgroundColor;
  final Color borderColor;
  final Color accentColor;
  final Color inkColor;
  final Color secondaryInkColor;
  final String? title;
  final String? subtitle;
  final bool music;
  final bool isLoading;
  final String? errorText;
  final VoidCallback? onRetry;
  final VoidCallback onOpenReader;
  final VoidCallback onOpenMusic;
  final VoidCallback? onSwitchToDaily;

  @override
  State<LeisureContinueCard> createState() => _LeisureContinueCardState();
}

class _LeisureContinueCardState extends State<LeisureContinueCard> {
  bool _decorCollapsed = false;

  @override
  Widget build(BuildContext context) {
    final backgroundColor = widget.backgroundColor;
    final borderColor = widget.borderColor;
    final inkColor = widget.inkColor;
    final secondaryInkColor = widget.secondaryInkColor;
    final hasError =
        !widget.isLoading &&
        widget.errorText != null &&
        widget.errorText!.trim().isNotEmpty;
    final hasRecent =
        !widget.isLoading &&
        !hasError &&
        widget.title != null &&
        widget.title!.trim().isNotEmpty;
    final isEmpty = !widget.isLoading && !hasError && !hasRecent;
    final headline = widget.isLoading
        ? '正在读取最近听读…'
        : hasError
        ? '最近听读读取失败'
        : hasRecent
        ? widget.title!
        : '还没有正在听读的内容';
    final sub = widget.isLoading
        ? '请稍候'
        : hasError
        ? widget.errorText!.trim()
        : (widget.subtitle ?? '从手机导入小说或音乐');
    final showIllustration = !(isEmpty && _decorCollapsed);
    return Container(
      key: const ValueKey('home_leisure_continue_card'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (showIllustration)
                SizedBox(
                  key: const ValueKey('home_leisure_decor'),
                  width: 68,
                  height: 56,
                  child: FittedBox(
                    child: SizedBox(
                      width: 176,
                      height: 122,
                      child: Stack(
                        alignment: Alignment.center,
                        children: <Widget>[
                          // 黑胶唱片（向右探出）
                          Positioned(
                            right: 12,
                            child: Container(
                              width: 102,
                              height: 102,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: const Color(0xFF23222E),
                                border: Border.all(
                                  color: const Color(0xFF3E3C4F),
                                  width: 2,
                                ),
                              ),
                              child: Center(
                                child: Container(
                                  width: 30,
                                  height: 30,
                                  decoration: const BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: Color(0xFFE7B37F),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          // 书封（左侧前景）
                          Positioned(
                            left: 16,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: Container(
                                width: 102,
                                height: 118,
                                decoration: const BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: <Color>[
                                      Color(0xFF6A6096),
                                      Color(0xFFC09C9C),
                                    ],
                                  ),
                                ),
                                child: Stack(
                                  children: <Widget>[
                                    // 封面小月亮
                                    Positioned(
                                      right: 16,
                                      top: 28,
                                      child: Container(
                                        width: 22,
                                        height: 22,
                                        decoration: const BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: Color(0xFFF6D69E),
                                        ),
                                      ),
                                    ),
                                    // 封面远山剪影
                                    Positioned.fill(
                                      child: CustomPaint(
                                        painter: _CoverMountainPainter(),
                                      ),
                                    ),
                                    Positioned(
                                      left: 10,
                                      top: 14,
                                      right: 10,
                                      child: Text(
                                        hasRecent
                                            ? widget.title!.trim()
                                            : '随听随读',
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          height: 1.25,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (showIllustration) const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      headline,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: inkColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                      ),
                    ),
                    Text(
                      sub,
                      style: TextStyle(color: secondaryInkColor, fontSize: 12),
                    ),
                  ],
                ),
              ),
              if (isEmpty && widget.onSwitchToDaily != null)
                IconButton(
                  tooltip: '切回山水日常',
                  onPressed: widget.onSwitchToDaily,
                  icon: const Icon(Icons.landscape_outlined),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: widget.onOpenReader,
                icon: const Icon(Icons.menu_book_outlined, size: 17),
                label: Text(hasRecent && !widget.music ? '继续阅读' : '打开书架'),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: widget.onOpenMusic,
                icon: const Icon(Icons.headphones_outlined, size: 17),
                label: Text(widget.music ? '继续听歌' : '本地音乐'),
              ),
              if (hasError && widget.onRetry != null)
                FilledButton.tonalIcon(
                  key: const ValueKey('home_leisure_retry'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: widget.onRetry,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('重试'),
                ),
              if (isEmpty)
                TextButton.icon(
                  key: const ValueKey('home_leisure_decor_toggle'),
                  style: TextButton.styleFrom(
                    foregroundColor: secondaryInkColor,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () =>
                      setState(() => _decorCollapsed = !_decorCollapsed),
                  icon: Icon(
                    _decorCollapsed
                        ? Icons.expand_more_rounded
                        : Icons.expand_less_rounded,
                    size: 18,
                  ),
                  label: Text(_decorCollapsed ? '展开插画' : '收起插画'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CoverMountainPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final back = Path()
      ..moveTo(0, h * 0.78)
      ..lineTo(w * 0.42, h * 0.56)
      ..lineTo(w, h * 0.80)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      back,
      Paint()..color = const Color(0xFF4F4670).withValues(alpha: 0.75),
    );
    final front = Path()
      ..moveTo(0, h * 0.90)
      ..lineTo(w * 0.65, h * 0.70)
      ..lineTo(w, h * 0.84)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(front, Paint()..color = const Color(0xFF282640));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
