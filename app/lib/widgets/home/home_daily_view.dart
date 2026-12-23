import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../utils/trip_scope.dart';
import '../../pages/life_planner/trip_import_page.dart';
import '../../pages/travel_page.dart';
import '../../pages/week_view_page.dart';
import '../trip_editor_sheet.dart';

Map<String, dynamic>? nextHomeTrip(List<Map<String, dynamic>> trips, DateTime now) {
  final today = DateUtils.dateOnly(now);
  DateTime? earliest;
  Map<String, dynamic>? next;
  for (final t in trips) {
    if (t['deleted_at'] != null || t['is_deleted'] == true) continue;
    final start = DateTime.tryParse(t['start_date']?.toString() ?? '');
    if (start == null) continue;
    final end = DateTime.tryParse(t['end_date']?.toString() ?? '') ?? start;
    if (end.isBefore(today) || earliest != null && !start.isBefore(earliest)) continue;
    earliest = start;
    next = t;
  }
  return next;
}

class HomeJourneys extends StatelessWidget {
  const HomeJourneys({super.key, required this.state, required this.now});
  final AppState state;
  final DateTime now;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final id = state.displayMemberId;
    final next = id == null
        ? null
        : nextHomeTrip(
            deriveTripScope(
              TripScopeFilter(
                trips: state.trips,
                participants: state.tripParticipants,
                members: state.familyMembers,
                currentMemberId: id,
                view: kTripScopeMine,
                today: now,
              ),
            ).trips,
            now,
          );
    void open(Widget page) => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));
    Widget link(IconData icon, String label, VoidCallback tap) => Expanded(
      child: InkWell(
        onTap: tap,
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 46),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: cs.primary, size: 18),
              Text(label, style: Theme.of(context).textTheme.labelMedium, textAlign: TextAlign.center),
            ],
          ),
        ),
      ),
    );
    return Material(
      color: cs.primaryContainer.withValues(alpha: .45),
      borderRadius: BorderRadius.circular(16),
      child: Column(
        children: [
          Row(
            children: [
              link(Icons.date_range_outlined, '本周日程', () => open(WeekViewPage(state: state))),
              link(Icons.add_location_alt_outlined, '新增行程', () => showTravelEditor(context, state)),
              link(Icons.confirmation_number_outlined, '导入行程', () => open(TripImportPage(state: state))),
              link(Icons.map_outlined, '全部足迹', () => open(TravelPage(state: state))),
            ],
          ),
          if (next != null)
            ListTile(
              dense: true,
              leading: const Icon(Icons.route_outlined),
              title: Text('${next['city_name'] ?? '出行'} · ${next['start_date']}'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => open(TravelPage(state: state)),
            ),
        ],
      ),
    );
  }
}

class DailyMountainPainter extends CustomPainter {
  const DailyMountainPainter({
    required this.bg,
    required this.sky,
    required this.rock,
    required this.sun,
    required this.dark,
  });

  final Color bg;
  final Color sky;
  final Color rock;
  final Color sun;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    // 1. 顶部 bg -> 底部 sky 渐变
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[bg, sky],
        ).createShader(Rect.fromLTWH(0, 0, w, h)),
    );

    // 2. 暖橙大日（右上偏中）
    final sunR = (w * 0.072).clamp(22.0, 28.0);
    canvas.drawCircle(Offset(w * 0.77, h * 0.34), sunR, Paint()..color = sun);

    // 3. 远山层
    final far = Path()
      ..moveTo(0, h * 0.71)
      ..lineTo(w * 0.12, h * 0.60)
      ..lineTo(w * 0.25, h * 0.67)
      ..lineTo(w * 0.43, h * 0.45)
      ..lineTo(w * 0.53, h * 0.54)
      ..lineTo(w * 0.68, h * 0.36)
      ..lineTo(w * 0.82, h * 0.48)
      ..lineTo(w * 0.95, h * 0.28)
      ..lineTo(w, h * 0.34)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(far, Paint()..color = rock.withValues(alpha: 0.32));

    // 4. 中山层
    final mid = Path()
      ..moveTo(0, h * 0.74)
      ..quadraticBezierTo(w * 0.22, h * 0.66, w * 0.47, h * 0.65)
      ..quadraticBezierTo(w * 0.72, h * 0.58, w * 0.91, h * 0.43)
      ..lineTo(w, h * 0.48)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(mid, Paint()..color = rock.withValues(alpha: 0.56));

    // 5. 近山层
    final near = Path()
      ..moveTo(0, h * 0.83)
      ..quadraticBezierTo(w * 0.35, h * 0.70, w * 0.72, h * 0.64)
      ..lineTo(w, h * 0.56)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(near, Paint()..color = rock.withValues(alpha: 0.80));

    // 6. 河道浅光
    final river = Path()
      ..moveTo(w * 0.26, h * 0.89)
      ..quadraticBezierTo(w * 0.50, h * 0.84, w * 0.76, h * 0.88)
      ..lineTo(w * 0.42, h * 0.94)
      ..close();
    canvas.drawPath(river, Paint()..color = Colors.white.withValues(alpha: dark ? 0.14 : 0.35));

    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = LinearGradient(
          colors: [bg.withValues(alpha: .98), bg.withValues(alpha: .86), bg.withValues(alpha: 0)],
          stops: const [0, .49, .87],
        ).createShader(Offset.zero & size),
    );

    // 7. 两只飞鸟
    final birdPaint = Paint()
      ..color = rock.withValues(alpha: dark ? 0.8 : 0.9)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    void drawBird(Offset c, double s) {
      final p = Path()
        ..moveTo(c.dx - s, c.dy)
        ..quadraticBezierTo(c.dx - s * 0.4, c.dy - s * 0.45, c.dx, c.dy + s * 0.12)
        ..quadraticBezierTo(c.dx + s * 0.4, c.dy - s * 0.5, c.dx + s, c.dy - s * 0.08);
      canvas.drawPath(p, birdPaint);
    }

    drawBird(Offset(w * 0.57, h * 0.26), 7.0);
    drawBird(Offset(w * 0.62, h * 0.20), 5.5);
  }

  @override
  bool shouldRepaint(covariant DailyMountainPainter old) =>
      old.bg != bg || old.sky != sky || old.rock != rock || old.sun != sun || old.dark != dark;
}
