// ignore_for_file: deprecated_member_use
// LifeOS 2.7.x · 售后管理：页面间复用的轻量展示组件。
// 全部是纯展示/日期选择组件，不持有业务状态、不发请求。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

/// 语义色档位；实际颜色由主题亮/暗与 colorScheme 推导。
enum AfterSalesTone { neutral, info, warning, danger, success }

Color afterSalesToneColor(BuildContext context, AfterSalesTone tone) {
  final cs = Theme.of(context).colorScheme;
  final dark = Theme.of(context).brightness == Brightness.dark;
  switch (tone) {
    case AfterSalesTone.neutral:
      return cs.onSurfaceVariant;
    case AfterSalesTone.info:
      return dark ? const Color(0xFF93B7DF) : const Color(0xFF3F6E9E);
    case AfterSalesTone.warning:
      return dark ? const Color(0xFFE8B07A) : const Color(0xFFB4652B);
    case AfterSalesTone.danger:
      return dark ? const Color(0xFFF08E86) : kDanger;
    case AfterSalesTone.success:
      return dark ? const Color(0xFF8FCBA8) : const Color(0xFF3F7D5B);
  }
}

AfterSalesTone afterSalesCaseStatusTone(String status) {
  switch (status) {
    case 'partially_settled':
      return AfterSalesTone.warning;
    case 'settled':
      return AfterSalesTone.success;
    case 'open':
    default:
      return AfterSalesTone.info;
  }
}

AfterSalesTone afterSalesItemStatusTone(String status) {
  switch (status) {
    case 'settled':
    case 'replacement_received':
      return AfterSalesTone.success;
    case 'return_shipped':
    case 'awaiting_refund':
    case 'replacement_shipped':
    case 'warranty_active':
      return AfterSalesTone.info;
    case 'opened':
    case 'partially_refunded':
      return AfterSalesTone.warning;
    default:
      return AfterSalesTone.neutral;
  }
}

/// 圆角小标签（状态 / 处理方式 / 保修提示）。
class AfterSalesPill extends StatelessWidget {
  const AfterSalesPill({
    super.key,
    required this.label,
    required this.tone,
    this.icon,
    this.dense = false,
  });

  final String label;
  final AfterSalesTone tone;
  final IconData? icon;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = afterSalesToneColor(context, tone);
    final bg = fg.withValues(alpha: dark ? 0.22 : 0.12);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: dense ? 7 : 9,
        vertical: dense ? 3 : 4,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[
            Icon(icon, size: dense ? 12 : 14, color: fg),
            const SizedBox(width: 3),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: fg,
                fontSize: dense ? 11 : 12,
                fontWeight: FontWeight.w600,
                height: 1.25,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡片内的分节标题：左侧小标题，右侧可选操作。
class AfterSalesSectionTitle extends StatelessWidget {
  const AfterSalesSectionTitle({
    super.key,
    required this.title,
    this.trailing,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 8, left: 2, right: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                    letterSpacing: 0.1,
                  ),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (trailing != null) ...<Widget>[
            const SizedBox(width: 8),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// 提示 / 错误 / 结果横幅。
class AfterSalesBanner extends StatelessWidget {
  const AfterSalesBanner({
    super.key,
    required this.message,
    this.tone = AfterSalesTone.warning,
    this.icon,
    this.action,
  });

  final String message;
  final AfterSalesTone tone;
  final IconData? icon;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = afterSalesToneColor(context, tone);
    final bg = fg.withValues(alpha: dark ? 0.2 : 0.1);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              icon ?? Icons.info_outline_rounded,
              size: 18,
              color: fg,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  message,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: dark ? cs.onSurface : const Color(0xFF3A332C),
                  ),
                ),
                if (action != null) ...<Widget>[
                  const SizedBox(height: 6),
                  action!,
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 只读日期选择字段：空值显示「未填写（保持未知）」，可一键清空。
/// 不默认填充今天；只有用户明确选择才写入日期，清空即传 null。
class AfterSalesDateField extends StatelessWidget {
  const AfterSalesDateField({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.placeholder = '未填写（保持未知）',
    this.helperText,
    this.allowClear = true,
    this.enabled = true,
    this.fieldKey,
    this.clearKey,
    this.prefixIcon = Icons.event_outlined,
  });

  final String label;
  final DateTime? value;
  final ValueChanged<DateTime?> onChanged;
  final String placeholder;
  final String? helperText;
  final bool allowClear;
  final bool enabled;
  final Key? fieldKey;
  final Key? clearKey;
  final IconData prefixIcon;

  Future<void> _pick(BuildContext context) async {
    final now = DateTime.now();
    final first = DateTime(1990, 1, 1);
    final last = DateTime(now.year + 50, 12, 31);
    var initial = value ?? now;
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: label,
      confirmText: '确定',
      cancelText: '取消',
    );
    if (picked != null) onChanged(picked);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(fontSize: 14);
    return InkWell(
      key: fieldKey,
      onTap: enabled ? () => _pick(context) : null,
      borderRadius: BorderRadius.circular(12),
      child: InputDecorator(
        isEmpty: value == null,
        decoration: InputDecoration(
          labelText: label,
          helperText: helperText,
          helperMaxLines: 2,
          prefixIcon: Icon(prefixIcon, size: 20),
          suffixIcon: (allowClear && value != null && enabled)
              ? IconButton(
                  key: clearKey,
                  tooltip: '清空（保持未知）',
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () => onChanged(null),
                )
              : null,
          enabled: enabled,
        ),
        child: Text(
          value == null ? placeholder : formatYmdForAfterSales(value!),
          style: value == null
              ? (textStyle ?? const TextStyle()).copyWith(
                  color: cs.onSurfaceVariant,
                )
              : textStyle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }
}

String formatYmdForAfterSales(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
}
