// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_state.dart';

/// 首页固定展示的三列油品（顺序即展示顺序）。
const List<String> kOilSlotLabels = ['92号汽油', '95号汽油', '0号柴油'];

/// 清洗油品标号：兼容 `92#汽油`、`0#柴油`、全角 `＃`、含空格等写法，统一为 `N号X油`。
String normalizeOilLabel(String raw) {
  return raw
      .replaceAll('＃', '#')
      .replaceAll('#', '号')
      .replaceAll(' ', '')
      .replaceAll('\u3000', '');
}

bool _hasStandaloneNumber(String text, String number) {
  return RegExp('(^|[^0-9])$number([^0-9]|\$)').hasMatch(text);
}

/// 把服务端/旧数据的油品 label 映射到固定三列的槽位：0=92号汽油、1=95号汽油、2=0号柴油；
/// 不是这三类（如 98号汽油、-10号柴油）返回 -1。标号必须作为独立数字出现，
/// 不会用模糊数字把 95 匹配成 92，也不会把 -10号柴油 匹配成 0号柴油。
int oilSlotIndex(String rawLabel) {
  final s = normalizeOilLabel(rawLabel);
  if (s.isEmpty) return -1;
  if (s.contains('柴油')) {
    if (s.contains('0号')) return 2;
    final digits = RegExp(r'\d+').allMatches(s).map((m) => m.group(0)!).toList();
    // “柴油”“车用柴油”“柴油(0)”这类没有其它标号的写法归到 0 号柴油；
    // -10号、-20号柴油含非零标号，不匹配。
    if (digits.every((d) => d == '0')) return 2;
    return -1;
  }
  if (_hasStandaloneNumber(s, '92')) return 0;
  if (_hasStandaloneNumber(s, '95')) return 1;
  return -1;
}

/// 解析价格：只接受有限正数；0、负数、NaN、非数字一律当作“暂无”，绝不显示 0 元。
double? parseOilPriceValue(dynamic raw) {
  double? v;
  if (raw is num) {
    v = raw.toDouble();
  } else if (raw is String) {
    v = double.tryParse(raw.trim());
  }
  if (v == null || v.isNaN || v.isInfinite) return null;
  if (v <= 0 || v > 99) return null;
  return v;
}

/// 两位小数；缺失显示“暂无”。
String formatOilPrice(double? price) => price == null ? '暂无' : price.toStringAsFixed(2);

/// 旧版摘要清洗：`92#` / `0#` → `92号` / `0号`；多余的 # 去掉，不把“#”留在界面上。
String cleanOilSummary(String raw) {
  var s = raw.trim();
  s = s.replaceAllMapped(RegExp(r'(\d{1,2})\s*[#＃]'), (m) => '${m[1]}号');
  s = s.replaceAllMapped(RegExp(r'[#＃]\s*(\d{1,2})'), (m) => '${m[1]}号');
  s = s.replaceAll('#', '').replaceAll('＃', '');
  return s;
}

/// 只有 summary 明确写出上调/上涨/涨价等字样时，才允许出现“预计上调”标签。
bool oilSummaryIndicatesRise(String summary) {
  if (summary.isEmpty) return false;
  for (final token in const ['上调', '上涨', '涨价', '提价', '上浮']) {
    if (summary.contains(token)) return true;
  }
  return false;
}

// ============================================================================
// v1.6 多源 / 兜底 / 调价窗口：纯函数（便于单测；旧版 briefing 没有这些字段时全部返回空/未知）
// ============================================================================

const Map<String, String> kOilSourceLabels = {
  'qiyoujiage': '奇游油价网',
  'youjiacha': '油价查',
  'xiaoxiongyouhao': '小熊油耗',
  'static': '内置兜底参考价',
};

String _oilStr(Map oil, String key) {
  final v = oil[key];
  return v is String ? v.trim() : '';
}

/// 是否内置静态兜底（全部实时源失败）：看来源种类/来源名是否为 static，而不是看 stale。
/// 注意：stale 也可能是“上次抓到的 live 结果已过时”，那种情况仍标注真实来源名。
bool isOilStaticFallback(Map oil) {
  return oil['oil_source_kind'] == 'static' ||
      oil['oil_source'] == 'static' ||
      oil['oil_fallback'] == true ||
      oil['source'] == 'static';
}

/// 是否为旧数据/旧 mock（没有任何 v1.6 来源或时效字段）：此时不标注实时，沿用旧页脚。
bool isOilV16MetaPresent(Map oil) {
  return oil.containsKey('oil_source') ||
      oil.containsKey('oil_source_kind') ||
      oil.containsKey('oil_stale') ||
      oil.containsKey('oil_updated_at');
}

/// 来源中文名：优先服务端给的 label，其次内置映射，再退源 key。
String oilSourceName(Map oil) {
  final label = _oilStr(oil, 'oil_source_label');
  if (label.isNotEmpty) return label;
  final name = _oilStr(oil, 'oil_source');
  if (name.isEmpty) return '';
  return kOilSourceLabels[name] ?? name;
}

/// 来源一句话：明确 live 源名 / static 静态兜底（非实时）；旧数据返回空串，由旧页脚兜底显示“来源待核实”。
String oilSourceLine(Map oil) {
  if (!isOilV16MetaPresent(oil)) return '';
  final name = oilSourceName(oil);
  if (isOilStaticFallback(oil)) {
    return '来源：${name.isEmpty ? kOilSourceLabels['static'] : name} · 静态兜底（非实时，仅供参考）';
  }
  final live = name.isEmpty ? '实时源' : name;
  final stale = oil['oil_stale'] == true;
  final suffix = stale ? ' · 上次抓取结果，可能已过时' : ' · 实时抓取';
  return '来源：$live$suffix';
}

/// 数据时间：静态兜底显示参考日期，live 显示来源更新时间；缺字段返回空串。
String oilUpdatedText(Map oil) {
  final updated = _oilStr(oil, 'oil_updated_at');
  final fetched = _oilStr(oil, 'oil_fetched_at');
  final raw = updated.isNotEmpty ? updated : fetched;
  if (raw.isEmpty) return '';
  final dt = DateTime.tryParse(raw);
  String two(int v) => v.toString().padLeft(2, '0');
  if (isOilStaticFallback(oil)) {
    final date = raw.length >= 10 ? raw.substring(0, 10) : raw;
    return '静态参考日期：$date';
  }
  if (dt != null) {
    final local = dt.toLocal();
    final now = DateTime.now();
    final md = '${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
    return local.year == now.year ? '来源更新：$md' : '来源更新：${local.year}-$md';
  }
  return '来源更新：$raw';
}

/// 调价窗口提示（估算/来源提示，非官方公告）：调价日、是否估算、已知窗口/来源提示/10 工作日规则估算。
/// 没有调价日期时返回空串（不展示）。
String oilAdjustHint(Map oil) {
  final date = _oilStr(oil, 'adjust_date');
  if (date.isEmpty) return '';
  final source = _oilStr(oil, 'adjust_source');
  final estimate = oil['adjust_estimate'] == true || source != 'known';
  final parts = <String>[];
  final kind = switch (source) {
    'known' => '已知窗口',
    'hint' => '来源页面提示',
    'estimated' => '按 10 工作日规则估算',
    _ => '估算',
  };
  parts.add('调价窗口：$date 起生效（$kind）');
  final days = oil['adjust_days_until'];
  if (days is num) {
    final d = days.round();
    parts.add(d == 0 ? '今天' : (d > 0 ? '还有 $d 天' : '已过 ${-d} 天'));
  }
  if (estimate) {
    parts.add('估算提示，非官方公告，以发改委正式通知为准');
  } else {
    parts.add('以官方公告为准');
  }
  return parts.join(' · ');
}

/// 在 items 里为固定槽位找价格：[slot] 见 [oilSlotIndex]。只看标号、不看顺序；
/// 同一槽位有多条时取第一条有效价格。
double? findOilPriceForSlot(List<dynamic> rawItems, int slot) {
  for (final raw in rawItems) {
    if (raw is! Map) continue;
    final label = raw['label'];
    if (label is! String) continue;
    if (oilSlotIndex(label) != slot) continue;
    final price = parseOilPriceValue(raw['price']);
    if (price != null) return price;
  }
  return null;
}

/// 固定三列以外的油品（如 98号汽油、-10号柴油），仅简报详情页按需展示。
class OilPriceItem {
  const OilPriceItem(this.label, this.price);

  final String label;
  final double? price;
}

List<OilPriceItem> extraOilItems(List<dynamic> rawItems) {
  final seen = <String>{};
  final result = <OilPriceItem>[];
  for (final raw in rawItems) {
    if (raw is! Map) continue;
    final label = raw['label'];
    if (label is! String) continue;
    if (oilSlotIndex(label) != -1) continue;
    final normalized = normalizeOilLabel(label);
    if (normalized.isEmpty || !seen.add(normalized)) continue;
    result.add(OilPriceItem(normalized, parseOilPriceValue(raw['price'])));
  }
  return result;
}

/// 首页紧凑油价卡的展示顺序：92号 / 95号 / 98号 / 0号（缺失价格的槽位 price 为 null）。
List<({String label, double? price})> oilCompactGrades(Map oil) {
  final rawItems =
      oil['items'] is List ? oil['items'] as List : const <dynamic>[];
  double? price98;
  for (final raw in rawItems) {
    if (raw is! Map) continue;
    final label = raw['label'];
    if (label is! String) continue;
    final s = normalizeOilLabel(label);
    if (s.contains('柴油')) continue;
    if (!_hasStandaloneNumber(s, '98')) continue;
    final p = parseOilPriceValue(raw['price']);
    if (p != null) {
      price98 = p;
      break;
    }
  }
  return <({String label, double? price})>[
    (label: '92号', price: findOilPriceForSlot(rawItems, 0)),
    (label: '95号', price: findOilPriceForSlot(rawItems, 1)),
    (label: '98号', price: price98),
    (label: '0号', price: findOilPriceForSlot(rawItems, 2)),
  ];
}

/// 紧凑行价格文案：`92号 7.20  95号 7.60  98号 8.10  0号 6.80`（只包含有有效价格的油品）。
String oilCompactPriceLine(Map oil, {int maxGrades = 4}) {
  final grades = oilCompactGrades(oil);
  final parts = <String>[];
  for (final g in grades) {
    if (parts.length >= maxGrades) break;
    if (g.price == null) continue;
    parts.add('${g.label} ${formatOilPrice(g.price)}');
  }
  return parts.join('  ');
}

/// 是否预计上涨（服务端 is_rising 或 summary 明确写「上调/上涨/涨价」等）。
bool oilIsRising(Map oil) {
  if (oil['is_rising'] == true) return true;
  final summary = oil['summary'];
  return summary is String && oilSummaryIndicatesRise(cleanOilSummary(summary));
}

/// 是否预计下跌（summary 明确写「下调/下跌/降价/回落」）。
bool oilIsFalling(Map oil) {
  if (oilIsRising(oil)) return false;
  final summary = oil['summary'];
  if (summary is! String) return false;
  final s = cleanOilSummary(summary);
  for (final token in const ['下调', '下跌', '降价', '回落']) {
    if (s.contains(token)) return true;
  }
  return false;
}

/// 紧凑卡的「下次调价」短文案：`下次调价：3 天后` / `下次调价：今天` / `下次调价：12-20`；
/// 无调价信息时返回空串（不展示）。
String oilNextAdjustText(Map oil) {
  final days = oil['adjust_days_until'];
  if (days is num) {
    final d = days.round();
    if (d == 0) return '下次调价：今天';
    if (d > 0) return '下次调价：$d 天后';
    return '调价日已过 ${-d} 天';
  }
  final date = oil['adjust_date'];
  if (date is String && date.trim().isNotEmpty) {
    return '下次调价：${date.trim()}';
  }
  return '';
}

/// 静态兜底（参考价）时紧凑行必须标注的中文标签；实时数据返回空串。
String oilCompactRealtimeTag(Map oil) => isOilStaticFallback(oil) ? '非实时' : '';

/// 服务端返回的 oil.region 是否与当前选择的地区明显不一致。
/// - oil.region 为空、或包含“全国” → 不算不一致（不在本地价上冒充）；
/// - current.province / cityQuery 任一出现在 oil.region 里 → 视为一致；
/// - 否则视为不一致，界面会显式标出“数据地区”。
bool isOilRegionMismatch(String oilRegion, RegionOption current) {
  final r = oilRegion.trim();
  if (r.isEmpty) return false;
  if (r.contains('全国')) return false;
  final candidates = <String>[current.province, current.cityQuery]
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  if (candidates.isEmpty) return false;
  return !candidates.any(r.contains);
}

void _showOpenFailToast(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.showSnackBar(SnackBar(content: Text(message)));
}

/// 用外部浏览器打开来源链接；仅接受 http/https。
Future<void> openOilSourceUrl(BuildContext context, String rawSource) async {
  final src = rawSource.trim();
  final uri = Uri.tryParse(src);
  if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) return;
  try {
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok && context.mounted) _showOpenFailToast(context, '无法打开来源链接，请稍后重试');
  } catch (_) {
    if (context.mounted) _showOpenFailToast(context, '无法打开来源链接，请稍后重试');
  }
}

/// 结构化油价卡：首页独立卡片；[embedded] 为 true 时用于简报详情页内嵌（不套外层 Card）。
/// [compact] 为 true 时渲染为固定高度的「单行」首页条目（≥48 可点），
/// 点击默认弹出复用三列完整视图的详情弹层（也可用 [onTap] 覆盖）。
class OilPriceCard extends StatelessWidget {
  const OilPriceCard({
    super.key,
    required this.state,
    this.embedded = false,
    this.showExtraGrades = false,
    this.margin,
    this.compact = false,
    this.onTap,
  });

  final AppState state;

  /// 内嵌在简报详情页里时去掉外层 Card / 边距。
  final bool embedded;

  /// 详情页额外展示 98号等其他品种。
  final bool showExtraGrades;

  final EdgeInsetsGeometry? margin;

  /// 首页一屏模式的紧凑单行样式（始终占一行，失败/加载也不跳动）。
  final bool compact;

  /// 紧凑模式点击回调；为空时弹出内置的完整三列油价详情弹层。
  final VoidCallback? onTap;

  static Map<String, dynamic>? _asOilMap(dynamic rawOil) {
    if (rawOil is Map) {
      final oil = <String, dynamic>{};
      rawOil.forEach((key, value) {
        oil[key.toString()] = value;
      });
      return oil;
    }
    return null;
  }

  static String _shortRegion(String raw, RegionOption current) {
    var s = raw.trim();
    if (s.isEmpty) s = current.province.trim().isNotEmpty ? current.province.trim() : current.label;
    for (final suffix in const ['维吾尔自治区', '壮族自治区', '回族自治区', '自治区', '省', '市']) {
      if (s.length > suffix.length + 1 && s.endsWith(suffix)) {
        s = s.substring(0, s.length - suffix.length);
        break;
      }
    }
    return s;
  }

  static String _compactLine({
    required String regionLabel,
    required List<String> grades,
    required String unit,
    String suffix = '',
  }) {
    final parts = <String>[
      '$regionLabel参考价$suffix',
      ...grades,
      unit,
      '›',
    ];
    return parts.join('\u3000');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final briefing = state.briefing;
    final generating = state.isGeneratingBriefing;

    if (compact) return _buildCompact(context, cs, briefing, generating);

    // 没有简报且不在生成中（例如未配置服务器）：不显示油价卡。
    if (briefing == null && !generating) return const SizedBox.shrink();

    final rawOil = briefing?['oil_price'];
    Map<String, dynamic>? oil;
    String? legacySummary;
    if (rawOil is Map) {
      oil = <String, dynamic>{};
      rawOil.forEach((key, value) {
        oil![key.toString()] = value;
      });
    } else if (rawOil is String && rawOil.trim().isNotEmpty) {
      legacySummary = rawOil.trim();
    }

    // 油价为空但正在拉取（刚切地区、旧 briefing 已清空）：只显示加载占位，不显示旧数据。
    if (oil == null && generating) {
      return _wrap(context, _buildGenerating(cs));
    }

    // 能走到这里：要么 oil 有值，要么 briefing 存在（briefing 为空且不在生成中已在上方返回）。
    if (oil == null) {
      return _wrap(context, _buildMissingOil(context, cs, legacySummary));
    }
    return _wrap(context, _buildContent(context, cs, oil));
  }

  /// 紧凑单行：固定占满父级给定高度（首页一屏态为 48），不因加载/失败而变化。
  Widget _buildCompact(
    BuildContext context,
    ColorScheme cs,
    Map<String, dynamic>? briefing,
    bool generating,
  ) {
    final oil = _asOilMap(briefing?['oil_price']);
    final radius = BorderRadius.circular(16);
    final borderColor = cs.outlineVariant.withValues(alpha: 0.55);
    final openDetail = onTap ?? () => showOilPriceDetailSheet(context, state);

    Widget leadingIcon() => Icon(Icons.local_gas_station_outlined, size: 20, color: cs.primary);

    Widget line(String text, {Color? color, FontWeight weight = FontWeight.w600}) {
      return Expanded(
        child: Text(
          text,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14,
            fontWeight: weight,
            color: color ?? cs.onSurface,
            height: 1.2,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      );
    }

    Widget body;
    if (oil == null && generating) {
      body = Row(
        children: [
          leadingIcon(),
          const SizedBox(width: 8),
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '正在获取本地油价…',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant, height: 1.2),
            ),
          ),
        ],
      );
    } else if (oil == null) {
      body = Row(
        children: [
          leadingIcon(),
          const SizedBox(width: 8),
          line('本地区暂无报价', color: cs.onSurfaceVariant, weight: FontWeight.w500),
          Icon(Icons.chevron_right, size: 20, color: cs.onSurfaceVariant),
        ],
      );
    } else {
      final rawItems = oil['items'] is List ? oil['items'] as List : const <dynamic>[];
      final prices = <double?>[for (var slot = 0; slot < 3; slot++) findOilPriceForSlot(rawItems, slot)];
      final anyPrice = prices.any((p) => p != null);
      if (!anyPrice) {
        body = Row(
          children: [
            leadingIcon(),
            const SizedBox(width: 8),
            line('本地区暂无报价', color: cs.onSurfaceVariant, weight: FontWeight.w500),
            Icon(Icons.chevron_right, size: 20, color: cs.onSurfaceVariant),
          ],
        );
      } else {
        final oilRegion = oil['region'] is String ? (oil['region'] as String).trim() : '';
        final regionLabel = _shortRegion(oilRegion, state.region);
        final unitRaw = oil['unit'];
        final unit = unitRaw is String && unitRaw.trim().isNotEmpty ? unitRaw.trim() : '元/升';
        final labels = const ['92号', '95号', '0号'];
        final all = <String>[
          for (var i = 0; i < 3; i++)
            if (prices[i] != null) '${labels[i]} ${formatOilPrice(prices[i])}',
        ];
        final common = <String>[
          if (prices[0] != null) '${labels[0]} ${formatOilPrice(prices[0])}',
          if (prices[1] != null) '${labels[1]} ${formatOilPrice(prices[1])}',
        ];
        final first = <String>[all.first];
        // 兜底数据在紧凑行也明确标「非实时」，不让静态参考价伪装成实时价。
        final suffix = isOilStaticFallback(oil) ? '（静态兜底·非实时）' : '';
        final candidates = <String>[
          _compactLine(regionLabel: regionLabel, grades: all, unit: unit, suffix: suffix),
          _compactLine(regionLabel: regionLabel, grades: common.isEmpty ? first : common, unit: unit, suffix: suffix),
          _compactLine(regionLabel: regionLabel, grades: first, unit: '', suffix: suffix),
          first.first,
        ];
        body = LayoutBuilder(
          builder: (ctx, constraints) {
            final scaler = MediaQuery.textScalerOf(ctx);
            final style = TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              height: 1.2,
              fontFeatures: const [FontFeature.tabularFigures()],
            );
            final staticFallback = isOilStaticFallback(oil);
            final maxWidth = constraints.maxWidth - 28 - 8 - 20 - (staticFallback ? 40 : 0);
            var chosen = candidates.last;
            for (final c in candidates) {
              final tp = TextPainter(
                text: TextSpan(text: c, style: style),
                maxLines: 1,
                textDirection: TextDirection.ltr,
                textScaler: scaler,
              )..layout(maxWidth: double.infinity);
              if (tp.width <= maxWidth) {
                chosen = c;
                break;
              }
            }
            final priceColor = oil['is_rising'] == true ? cs.error : cs.onSurface;
            return Row(
              children: [
                leadingIcon(),
                if (staticFallback) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '兜底',
                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant, height: 1.2),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    chosen,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: style.copyWith(color: priceColor),
                  ),
                ),
                Icon(Icons.chevron_right, size: 20, color: cs.onSurfaceVariant),
              ],
            );
          },
        );
      }
    }

    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: borderColor)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: openDetail,
        customBorder: RoundedRectangleBorder(borderRadius: radius),
        child: Semantics(
          button: true,
          label: '本地油价，点按查看完整油价',
          child: SizedBox.expand(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: body,
            ),
          ),
        ),
      ),
    );
  }

  Widget _wrap(BuildContext context, Widget child) {
    final cs = Theme.of(context).colorScheme;
    if (embedded) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.4)),
        ),
        child: child,
      );
    }
    return Card(
      margin: margin ?? const EdgeInsets.only(bottom: 12),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        child: child,
      ),
    );
  }

  Widget _buildGenerating(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(
          cs,
          regionLabel: state.region.label,
          priceType: null,
          unit: null,
          risingColor: false,
          showRiseBadge: false,
          dataRegionNote: null,
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '正在获取该地区油价…',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildMissingOil(BuildContext context, ColorScheme cs, String? legacySummary) {
    final summary = legacySummary == null ? '' : cleanOilSummary(legacySummary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(
          cs,
          regionLabel: state.region.label,
          priceType: '价格类型待核实',
          unit: '元/升',
          risingColor: false,
          showRiseBadge: false,
          dataRegionNote: null,
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Expanded(child: _priceTile(cs, kOilSlotLabels[i], null, false)),
            ],
          ],
        ),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            summary.isNotEmpty ? summary : '暂未获取到该地区的分项油价，可下拉刷新简报或稍后重试。',
            maxLines: summary.isNotEmpty ? 3 : 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 8),
        _buildFooter(context, cs, effectiveAtRaw: '', source: ''),
      ],
    );
  }

  Widget _buildContent(BuildContext context, ColorScheme cs, Map<String, dynamic> oil) {
    final summaryRaw = oil['summary'];
    final summary = summaryRaw is String ? cleanOilSummary(summaryRaw) : '';
    final isRising = oil['is_rising'] == true;
    final showRiseBadge = isRising && oilSummaryIndicatesRise(summary);

    final oilRegion = oil['region'] is String ? (oil['region'] as String).trim() : '';
    final current = state.region;
    final query = current.cityQuery.trim();
    final headerRegion = oilRegion.isEmpty
        ? current.label
        : query.isNotEmpty && oilRegion.toLowerCase().endsWith(' ${query.toLowerCase()}')
        ? oilRegion.replaceRange(
            oilRegion.length - query.length,
            oilRegion.length,
            current.label.split('（').first,
          )
        : oilRegion;
    final mismatch = isOilRegionMismatch(oilRegion, current);
    String? dataRegionNote;
    if (oilRegion.isNotEmpty) {
      if (mismatch) {
        dataRegionNote = '数据地区：$oilRegion（与当前选择「${current.label}」不一致，以下为服务器返回数据）';
      } else if (oilRegion.contains('全国')) {
        dataRegionNote = '数据地区：$oilRegion（为全国价，非本地价）';
      }
    }

    final priceTypeRaw = oil['price_type'];
    final priceType = priceTypeRaw is String && priceTypeRaw.trim().isNotEmpty ? priceTypeRaw.trim() : '价格类型待核实';
    final unitRaw = oil['unit'];
    final unit = unitRaw is String && unitRaw.trim().isNotEmpty ? unitRaw.trim() : '元/升';

    final rawItems = oil['items'] is List ? oil['items'] as List : const <dynamic>[];
    final prices = <double?>[for (var slot = 0; slot < 3; slot++) findOilPriceForSlot(rawItems, slot)];
    final anyPrice = prices.any((p) => p != null);
    final extras = showExtraGrades ? extraOilItems(rawItems) : const <OilPriceItem>[];

    final effectiveRaw = oil['effective_at'] is String ? (oil['effective_at'] as String).trim() : '';
    final source = oil['source'] is String ? (oil['source'] as String).trim() : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(
          cs,
          regionLabel: headerRegion,
          priceType: priceType,
          unit: unit,
          risingColor: isRising,
          showRiseBadge: showRiseBadge,
          dataRegionNote: dataRegionNote,
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Expanded(child: _priceTile(cs, kOilSlotLabels[i], prices[i], isRising)),
            ],
          ],
        ),
        if (extras.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final e in extras)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '${e.label}  ${formatOilPrice(e.price)}',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: e.price == null ? cs.onSurfaceVariant : (isRising ? cs.error : cs.onSurface),
                    ),
                  ),
                ),
            ],
          ),
        ],
        if (!anyPrice) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              summary.isNotEmpty ? summary : '暂未获取到该地区的分项油价，请稍后刷新简报。',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
            ),
          ),
        ],
        const SizedBox(height: 8),
        _buildFooter(
          context,
          cs,
          effectiveAtRaw: effectiveRaw,
          source: isOilStaticFallback(oil) ? '' : source,
          showUnknownSource: !isOilV16MetaPresent(oil),
        ),
        if (isOilV16MetaPresent(oil)) _buildV16Meta(cs, oil),
      ],
    );
  }

  /// v1.6 来源/时效/调价提示：live 源名与更新时间、static 兜底（非实时）必须明示；调价日为估算提示。
  Widget _buildV16Meta(ColorScheme cs, Map<String, dynamic> oil) {
    final sourceLine = oilSourceLine(oil);
    final updated = oilUpdatedText(oil);
    final adjust = oilAdjustHint(oil);
    final staticFallback = isOilStaticFallback(oil);
    final headParts = <String>[
      if (sourceLine.isNotEmpty) sourceLine,
      if (updated.isNotEmpty) updated,
    ];
    if (headParts.isEmpty && adjust.isEmpty) return const SizedBox.shrink();
    final baseStyle = TextStyle(fontSize: 11.5, height: 1.45, color: cs.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        key: const Key('oil-source-meta'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(8),
          border: staticFallback ? Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (headParts.isNotEmpty)
              Text(
                headParts.join(' · '),
                style: baseStyle.copyWith(color: staticFallback ? cs.error : cs.onSurfaceVariant, fontWeight: FontWeight.w600),
              ),
            if (adjust.isNotEmpty)
              Padding(
                padding: EdgeInsets.only(top: headParts.isEmpty ? 0 : 3),
                child: Text(adjust, style: baseStyle),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(
    ColorScheme cs, {
    required String regionLabel,
    required String? priceType,
    required String? unit,
    required bool risingColor,
    required bool showRiseBadge,
    required String? dataRegionNote,
  }) {
    final iconColor = risingColor ? cs.error : cs.primary;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: iconColor.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(Icons.local_gas_station, size: 23, color: iconColor),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      '今日油价',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: cs.onSurface),
                    ),
                  ),
                  if (showRiseBadge) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: cs.errorContainer,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '预计上调',
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.onErrorContainer),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 3),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    regionLabel,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: cs.onSurface, height: 1.3),
                  ),
                  if (priceType != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(priceType, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.3)),
                    ),
                  if (unit != null)
                    Text(
                      unit,
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant, height: 1.3),
                    ),
                ],
              ),
              if (dataRegionNote != null)
                Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Text(
                    dataRegionNote,
                    style: TextStyle(fontSize: 11.5, height: 1.4, color: cs.error),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _priceTile(ColorScheme cs, String title, double? price, bool risingColor) {
    final priceColor = price == null ? cs.onSurfaceVariant.withValues(alpha: 0.55) : (risingColor ? cs.error : cs.onSurface);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              title,
              maxLines: 1,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant, height: 1.3),
            ),
          ),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              formatOilPrice(price),
              maxLines: 1,
              style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800, height: 1.15, color: priceColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFooter(
    BuildContext context,
    ColorScheme cs, {
    required String effectiveAtRaw,
    required String source,
    bool showUnknownSource = true,
  }) {
    final effectiveText = effectiveAtRaw.isEmpty ? '生效时间待核实' : '生效时间：$effectiveAtRaw';
    final infoStyle = TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant);
    final isHttp = source.startsWith('http://') || source.startsWith('https://');
    if (isHttp) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(child: Text(effectiveText, style: infoStyle)),
          const SizedBox(width: 6),
          TextButton(
            onPressed: () => openOilSourceUrl(context, source),
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 44),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              tapTargetSize: MaterialTapTargetSize.padded,
              visualDensity: VisualDensity.compact,
            ),
            child: const Text('查看来源 ›', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          ),
        ],
      );
    }
    if (!showUnknownSource && source.isEmpty) {
      return Text(effectiveText, style: infoStyle);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(effectiveText, style: infoStyle),
        const SizedBox(height: 2),
        Text(
          source.isEmpty ? '来源待核实' : '来源：$source',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: infoStyle,
        ),
      ],
    );
  }
}

/// 首页紧凑油价行点按后的详情弹层：复用 [OilPriceCard] 的三列完整视图（含额外油品、
/// 生效时间、来源链接与失败提示），并跟随 [AppState] 刷新。
Future<void> showOilPriceDetailSheet(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) {
      final cs = Theme.of(sheetCtx).colorScheme;
      return AnimatedBuilder(
        animation: state,
        builder: (ctx, _) {
          final hasBriefing = state.briefing != null;
          final busy = state.isSyncing || state.isGeneratingBriefing;
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.86),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '今日油价',
                          style: Theme.of(ctx)
                              .textTheme
                              .titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新油价',
                        onPressed: busy ? null : () => state.syncAll(),
                        icon: busy
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.refresh),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Flexible(
                    child: SingleChildScrollView(
                      child: hasBriefing || state.isGeneratingBriefing
                          ? OilPriceCard(
                              state: state,
                              embedded: true,
                              showExtraGrades: true,
                            )
                          : Padding(
                              padding: const EdgeInsets.symmetric(vertical: 24),
                              child: Text(
                                '本地区暂无报价，可点右上角刷新重试。',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    height: 48,
                    child: FilledButton.tonal(
                      onPressed: () => Navigator.pop(sheetCtx),
                      child: const Text('知道了'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}
