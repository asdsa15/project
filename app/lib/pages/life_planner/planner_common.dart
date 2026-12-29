// 生活规划二级页共用的小工具（纯展示/格式化辅助）。

import 'package:flutter/material.dart';

import '../../services/life_planner_service.dart';

String plannerTwo(int v) => v.toString().padLeft(2, '0');

String plannerYmd(DateTime d) => '${d.year}-${plannerTwo(d.month)}-${plannerTwo(d.day)}';

String plannerYm(DateTime d) => '${d.year}-${plannerTwo(d.month)}';

double plannerNum(dynamic v) {
  if (v is num && v.isFinite) return v.toDouble();
  return double.tryParse((v ?? '').toString().trim()) ?? 0;
}

/// 宽松布尔解析（兼容 0/1、true/false、'0'/'1'、'false' 等）。
bool plannerBool(dynamic v, {bool fallback = false}) {
  if (v == null) return fallback;
  if (v is bool) return v;
  if (v is num) return v != 0;
  final s = v.toString().trim().toLowerCase();
  if (s.isEmpty) return fallback;
  if (s == '0' || s == 'false' || s == 'no' || s == 'off') return false;
  return true;
}

double? plannerParseNum(String raw) {
  final s = raw.trim().replaceAll(RegExp(r'[¥￥,，\s]'), '');
  if (s.isEmpty) return null;
  final v = double.tryParse(s);
  if (v == null || !v.isFinite) return null;
  return v;
}

String plannerMoney(num v, {int digits = 0}) {
  final fixed = v.toStringAsFixed(digits);
  if (digits == 0) return fixed;
  return fixed.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
}

String plannerErrorText(Object e) {
  if (e is LifePlannerException) return e.message;
  final raw = e.toString().replaceFirst(RegExp(r'^[A-Za-z]+Exception:\s*'), '').trim();
  return raw.isEmpty ? '操作失败，请稍后重试' : raw;
}

void plannerSnack(BuildContext context, String message, {bool error = false}) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final cs = Theme.of(context).colorScheme;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: error ? 3 : 2),
        backgroundColor: error ? cs.error : null,
      ),
    );
}

Future<bool> plannerConfirm(
  BuildContext context, {
  required String title,
  required String message,
  String confirmLabel = '删除',
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return ok == true;
}

/// 一行说明/提示条（统一视觉，不引入新卡片样式）。
class PlannerNote extends StatelessWidget {
  const PlannerNote(this.text, {super.key, this.icon = Icons.info_outline_rounded});

  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 需要留意的提醒行（一行式；提供 [onTap] 时可直达目标页并展示右箭头，否则为纯只读说明）。
class PlannerAlertRow extends StatelessWidget {
  const PlannerAlertRow({
    super.key,
    required this.text,
    this.icon = Icons.notifications_active_outlined,
    this.color,
    this.onTap,
  });

  final String text;
  final IconData icon;
  final Color? color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final c = color ?? cs.primary;
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: c),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                fontWeight: FontWeight.w500,
                color: cs.onSurface,
              ),
            ),
          ),
          if (onTap != null)
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
    if (onTap == null) return row;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: row,
    );
  }
}
