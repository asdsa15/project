// v1.8 profile-slim：「我的」二级设置页共用的小组件。
//
// 设计语言：大留白、小字灰分组标题、圆角描边卡片；
// 每个入口行只保留「图标 + 标题 + 一句话当前摘要 + 右箭头」，降低压迫感。
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

/// 二级设置页统一外壳：统一的 AppBar、页面左右留白与底部安全留白。
class SettingsScaffold extends StatelessWidget {
  const SettingsScaffold({
    super.key,
    required this.title,
    required this.children,
    this.bodyKey,
  });

  final String title;
  final List<Widget> children;
  final Key? bodyKey;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: SafeArea(
        top: false,
        child: ListView(
          key: bodyKey,
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          children: children,
        ),
      ),
    );
  }
}

/// 分组标题：小字、灰色、轻字重。
class SettingsSectionLabel extends StatelessWidget {
  const SettingsSectionLabel(this.text, {super.key, this.compact = false});

  final String text;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(4, compact ? 8 : 12, 4, compact ? 5 : 7),
      child: Text(
        text,
        style: TextStyle(
          fontSize: compact ? 11.5 : 12,
          height: 1.2,
          fontWeight: FontWeight.w500,
          letterSpacing: 0.2,
          color: cs.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 圆角描边卡片：
/// - [children] 直接作为一组列表行时（[padding] 为空），自动在行间插入细分隔线；
/// - 传入 [padding] 时按自定义内容卡片排版（如主题配色、备份按钮）。
class SettingsCard extends StatelessWidget {
  const SettingsCard({
    super.key,
    required this.children,
    this.padding,
    this.dividerIndent = 18,
  });

  final List<Widget> children;
  final EdgeInsetsGeometry? padding;
  final double dividerIndent;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final Widget content;
    if (padding != null) {
      content = Padding(
        padding: padding!,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      );
    } else {
      final rows = <Widget>[];
      for (var i = 0; i < children.length; i++) {
        if (i > 0) {
          rows.add(
            Divider(
              height: 1,
              thickness: 0.6,
              indent: dividerIndent,
              endIndent: dividerIndent,
              color: cs.outlineVariant.withValues(alpha: 0.45),
            ),
          );
        }
        rows.add(children[i]);
      }
      content = Column(mainAxisSize: MainAxisSize.min, children: rows);
    }
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusCard),
        side: BorderSide(color: kCardBorder(cs)),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }
}

/// 核心设置入口行：图标 + 标题 + 一句话当前摘要 + 右箭头（紧凑但留白充足）。
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    super.key,
    required this.icon,
    required this.title,
    required this.summary,
    required this.onTap,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String summary;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final boxSize = compact ? 30.0 : 34.0;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 12 : 14,
          vertical: compact ? 6.5 : 8,
        ),
        child: Row(
          children: [
            Container(
              width: boxSize,
              height: boxSize,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(compact ? 9 : 10),
              ),
              child: Icon(icon, size: compact ? 17 : 19, color: cs.primary),
            ),
            SizedBox(width: compact ? 10 : 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 14 : 15,
                      height: 1.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  SizedBox(height: compact ? 1.5 : 2),
                  Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 11.5 : 12,
                      height: 1.25,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              Icons.chevron_right_rounded,
              size: compact ? 18 : 20,
              color: cs.onSurfaceVariant.withValues(alpha: 0.7),
            ),
          ],
        ),
      ),
    );
  }
}

/// 卡片内的灰色说明文字（小字、行高舒展）。
class SettingsNote extends StatelessWidget {
  const SettingsNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Text(
      text,
      style: TextStyle(fontSize: 12, height: 1.5, color: cs.onSurfaceVariant),
    );
  }
}
