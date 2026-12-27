// ignore_for_file: deprecated_member_use
// LifeOS · F1/T13「改一处先看影响」共享三栏视图。
//
// 与售后 AfterSalesImpactSheet 的视觉保持一致（section 标题 + 半灰卡片），
// 供通用确认弹层（换班/车辆取消）与改签预览卡片复用。

import 'package:flutter/material.dart';

import 'change_impact_models.dart';

class ChangeImpactSections extends StatelessWidget {
  const ChangeImpactSections({super.key, required this.preview, this.showEmpty = true});

  final ChangeImpactPreview preview;

  /// 三栏都固定展示（默认）；为 false 时跳过空栏。
  final bool showEmpty;

  static const Map<String, String> _labels = <String, String>{
    kImpactWillChange: '本次要改',
    kImpactKeep: '保留不动',
    kImpactManualCheck: '需要核对',
  };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sections = <Widget>[];
    for (final id in const <String>[kImpactWillChange, kImpactKeep, kImpactManualCheck]) {
      final rows = preview.section(id);
      if (rows.isEmpty && !showEmpty) continue;
      final Color fg;
      final IconData icon;
      switch (id) {
        case kImpactWillChange:
          fg = cs.primary;
          icon = Icons.edit_outlined;
        case kImpactKeep:
          fg = cs.onSurfaceVariant;
          icon = Icons.lock_outline_rounded;
        default:
          fg = cs.error;
          icon = Icons.fact_check_outlined;
      }
      sections.add(_sectionTitle(context, id, _labels[id]!, rows.length, fg, icon));
      if (rows.isEmpty) {
        sections.add(Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 10),
          child: Text(
            '无',
            key: ValueKey('change-impact-empty-$id'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ));
        continue;
      }
      for (final r in rows) {
        sections.add(_row(context, id, r, fg, icon));
      }
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: sections);
  }

  Widget _sectionTitle(BuildContext context, String id, String title, int count, Color fg, IconData icon) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('change-impact-section-$id'),
      padding: const EdgeInsets.only(top: 2, bottom: 8),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 16, color: fg),
          const SizedBox(width: 6),
          Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: cs.onSurface)),
          const SizedBox(width: 8),
          Text('$count 项', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, String id, ChangeImpactLine r, Color fg, IconData icon) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: ValueKey('change-impact-row-$id-${r.key}'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(icon, size: 16, color: fg),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  r.title,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.4, color: cs.onSurface),
                ),
              ),
            ],
          ),
          if (r.detail.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3, left: 22),
              child: Text(
                r.detail,
                style: TextStyle(fontSize: 12, height: 1.5, color: cs.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }
}
