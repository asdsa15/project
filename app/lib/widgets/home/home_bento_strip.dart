// LifeOS 路线 C：首页轻量 Bento 状态带（天气 / 油价 / 今日限号 / 在途快递）。
//
// 特点：
//  - 独立拆分文件，不向 home_view.dart 堆叠大段 UI；
//  - 统一继承当前首页模板的 cardBg / hairline / accent，无重投影，留出呼吸感；
//  - 常规屏一行 4 格等宽，窄屏（<340dp）或大字（textScale >= 1.25）自动折成 2×2，无溢出；
//  - 核心数字使用 tabularFigures，辅助标签 11.5sp 弱灰。
import 'package:flutter/material.dart';

import '../../theme/template_style.dart';
import '../../utils/vehicle_restriction.dart';
import '../../utils/workday_override.dart';

class HomeBentoCellData {
  const HomeBentoCellData({
    required this.keyName,
    required this.icon,
    required this.label,
    required this.value,
    this.highlight = false,
    this.onTap,
  });

  final String keyName;
  final IconData icon;
  final String label;
  final String value;
  final bool highlight;
  final VoidCallback? onTap;
}

/// 计算首页 Bento 限行格的简洁文案（不依赖异步加载，保证首屏立即可见）。
({String value, bool highlight}) computeHomeBentoTrafficStatus(
  DateTime now, {
  String cityId = 'chengdu',
}) {
  final preset = trafficCityPresetById(cityId);
  final workday = resolveWorkday(now);
  if (!workday.isWorkday) {
    return (value: '不限行', highlight: false);
  }
  final digits = preset.rules[now.weekday];
  if (digits == null || digits.isEmpty) {
    return (value: '不限行', highlight: false);
  }
  return (value: '尾号 ${digits.join('/')}', highlight: true);
}

class HomeBentoStrip extends StatelessWidget {
  const HomeBentoStrip({
    super.key,
    required this.style,
    required this.inkColor,
    required this.secondaryInkColor,
    required this.cells,
  });

  final HomeTemplateStyle style;
  final Color inkColor;
  final Color secondaryInkColor;
  final List<HomeBentoCellData> cells;

  @override
  Widget build(BuildContext context) {
    if (cells.isEmpty) return const SizedBox.shrink();
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final useGrid = constraints.maxWidth < 296 || textScale >= 1.25;
        return Container(
          key: const ValueKey('home_bento_strip'),
          decoration: BoxDecoration(
            color: style.cardBg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: style.hairline, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: useGrid ? _buildTwoByTwo() : _buildSingleRow(),
        );
      },
    );
  }

  Widget _buildSingleRow() {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (var i = 0; i < cells.length; i++) ...<Widget>[
            if (i > 0)
              VerticalDivider(
                width: 1,
                thickness: 1,
                indent: 10,
                endIndent: 10,
                color: style.hairline,
              ),
            Expanded(child: _buildCell(cells[i])),
          ],
        ],
      ),
    );
  }

  Widget _buildTwoByTwo() {
    final top = cells.take(2).toList(growable: false);
    final bottom = cells.skip(2).take(2).toList(growable: false);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (var i = 0; i < top.length; i++) ...<Widget>[
                if (i > 0)
                  VerticalDivider(
                    width: 1,
                    thickness: 1,
                    indent: 8,
                    endIndent: 8,
                    color: style.hairline,
                  ),
                Expanded(child: _buildCell(top[i])),
              ],
            ],
          ),
        ),
        if (bottom.isNotEmpty) ...<Widget>[
          Divider(height: 1, thickness: 1, color: style.hairline),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var i = 0; i < bottom.length; i++) ...<Widget>[
                  if (i > 0)
                    VerticalDivider(
                      width: 1,
                      thickness: 1,
                      indent: 8,
                      endIndent: 8,
                      color: style.hairline,
                    ),
                  Expanded(child: _buildCell(bottom[i])),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCell(HomeBentoCellData cell) {
    final valueColor = cell.highlight ? style.accent : inkColor;
    return InkWell(
      key: ValueKey('home_bento_${cell.keyName}'),
      onTap: cell.onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 54),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    cell.icon,
                    size: 13,
                    color: cell.highlight ? style.accent : secondaryInkColor,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      cell.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.15,
                        color: secondaryInkColor.withValues(alpha: 0.78),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  cell.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    height: 1.15,
                    color: valueColor,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
