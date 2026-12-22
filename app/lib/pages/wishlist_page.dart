// LifeOS v1.6 0.6/G：心愿价格追踪页。
//
// - 心愿条目列表：当前价、历史最低、目标价与达标状态、迷你走势图（CustomPainter，不依赖图表包）；
// - 加价格记录：价格（正数校验）+ 来源（手动/截图/扫码/导入）+ 备注；
// - 条码入口：pubspec 未引入 mobile_scanner，因此提供条码输入（查本地价史 / 为条码记录价格 / 给心愿绑定条码）；
// - 目标价提醒：服务端幂等生成，本页展示未读徽标与提醒列表，可单条/全部标记已读；
// - 服务端是事实来源：每次写操作成功后重新拉取列表；统计用纯函数 priceStatsFromItem 展示。

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/price_service.dart';
import '../widgets/common/app_picker_fields.dart';

/// 心愿购买平台下拉选项（与 v1.8.1 方案一致，允许自定义）。
const List<String> kWishlistPlatforms = <String>[
  '淘宝',
  '天猫',
  '京东',
  '拼多多',
  '抖音',
  '闲鱼',
  '山姆',
  '盒马',
  '线下',
  '其他',
];

/// 外部打开商品页；失败/不支持时给出轻提示，绝不抛异常（单测环境无 url_launcher 插件也能跑）。
Future<void> _openExternalUrl(BuildContext context, String rawUrl) async {
  final url = rawUrl.trim();
  final uri = Uri.tryParse(url);
  if (url.isEmpty || uri == null || !uri.hasScheme) {
    _lightToast(context, '商品链接无效，无法打开');
    return;
  }
  var ok = false;
  try {
    ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    ok = false;
  }
  if (!ok && context.mounted) _lightToast(context, '无法打开商品页，请检查是否安装了对应 App 或浏览器');
}

void _lightToast(BuildContext context, String msg) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(content: Text(msg)));
}

/// 第三方比价/历史价外跳入口（放弃自建比价库，按商品名直达）。
Future<void> _showPriceCompareSheet(BuildContext context, String keyword) async {
  final q = keyword.trim();
  if (q.isEmpty) {
    _lightToast(context, '请先填写商品名称');
    return;
  }
  final encoded = Uri.encodeComponent(q);
  final links = <({String label, String subtitle, String url})>[
    (
      label: '什么值得买',
      subtitle: '好价爆料与值友评价',
      url: 'https://search.smzdm.com/?c=home&s=$encoded',
    ),
    (
      label: '慢慢买',
      subtitle: '全网比价与历史价格趋势',
      url: 'https://s.manmanbuy.com/Default.aspx?key=$encoded',
    ),
  ];
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
            child: Text(
              '去比价 · $q',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: Theme.of(ctx).colorScheme.onSurface,
              ),
            ),
          ),
          for (final item in links)
            ListTile(
              leading: const Icon(Icons.open_in_new_rounded, size: 20),
              title: Text(item.label, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(item.subtitle, style: const TextStyle(fontSize: 12)),
              trailing: const Icon(Icons.chevron_right_rounded, size: 20),
              onTap: () {
                Navigator.pop(ctx);
                _openExternalUrl(context, item.url);
              },
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

/// 价格走势迷你图（CustomPainter 手绘，不依赖任何图表包）。
/// 少于 2 个点时显示占位提示；目标价以虚线叠加（在可视范围内时）。
class PriceSparkline extends StatelessWidget {
  const PriceSparkline({
    super.key,
    required this.points,
    this.targetPrice,
    this.height = 40,
    this.width,
    this.strokeWidth = 2,
  });

  final List<PricePoint> points;
  final double? targetPrice;
  final double height;
  final double? width;
  final double strokeWidth;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (points.length < 2) {
      return SizedBox(
        width: width,
        height: height,
        child: Center(
          child: Text(
            '走势：再记 1 次价格后显示',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ),
      );
    }
    return SizedBox(
      width: width,
      height: height,
      child: CustomPaint(
        painter: _SparklinePainter(
          points: points,
          targetPrice: targetPrice,
          lineColor: cs.primary,
          targetColor: cs.tertiary,
          fillColor: cs.primary.withValues(alpha: 0.08),
          strokeWidth: strokeWidth,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  _SparklinePainter({
    required this.points,
    required this.targetPrice,
    required this.lineColor,
    required this.targetColor,
    required this.fillColor,
    required this.strokeWidth,
  });

  final List<PricePoint> points;
  final double? targetPrice;
  final Color lineColor;
  final Color targetColor;
  final Color fillColor;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2 || size.width <= 0 || size.height <= 0) return;
    final prices = points.map((p) => p.price).toList(growable: false);
    var lo = prices.reduce(math.min);
    var hi = prices.reduce(math.max);
    final t = targetPrice;
    if (t != null && t.isFinite) {
      // 目标价纳入值域，方便看出现价相对目标的位置（但不过度压缩价格波动）
      lo = math.min(lo, t);
      hi = math.max(hi, t);
    }
    final span = (hi - lo).abs() < 0.005 ? 1.0 : hi - lo;
    const padY = 5.0;
    const padX = 4.0;
    final w = size.width - padX * 2;
    final h = size.height - padY * 2;
    double x(int i) => padX + w * i / (points.length - 1);
    double y(double v) => padY + h * (1 - (v - lo) / span);

    // 目标价虚线
    if (t != null && t.isFinite) {
      final ty = y(t);
      final paint = Paint()
        ..color = targetColor.withValues(alpha: 0.7)
        ..strokeWidth = 1
        ..style = PaintingStyle.stroke;
      const dash = 4.0;
      const gap = 3.0;
      var cx = padX;
      while (cx < size.width - padX) {
        canvas.drawLine(Offset(cx, ty), Offset(math.min(cx + dash, size.width - padX), ty), paint);
        cx += dash + gap;
      }
    }

    final path = Path();
    final fill = Path();
    for (var i = 0; i < points.length; i++) {
      final px = x(i);
      final py = y(points[i].price);
      if (i == 0) {
        path.moveTo(px, py);
        fill.moveTo(px, size.height);
        fill.lineTo(px, py);
      } else {
        path.lineTo(px, py);
        fill.lineTo(px, py);
      }
    }
    fill.lineTo(x(points.length - 1), size.height);
    fill.close();
    canvas.drawPath(fill, Paint()..color = fillColor);
    canvas.drawPath(
      path,
      Paint()
        ..color = lineColor
        ..strokeWidth = strokeWidth
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
    final dot = Paint()..color = lineColor;
    for (var i = 0; i < points.length; i++) {
      canvas.drawCircle(Offset(x(i), y(points[i].price)), math.max(1.6, strokeWidth * 0.85), dot);
    }
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter old) {
    if (old.lineColor != lineColor || old.targetColor != targetColor) return true;
    if (old.targetPrice != targetPrice || old.points.length != points.length) return true;
    for (var i = 0; i < points.length; i++) {
      if (old.points[i].price != points[i].price || old.points[i].at != points[i].at) return true;
    }
    return false;
  }
}

/// 单个心愿条目的价格追踪卡片（列表项；也便于单测单独泵出）。
class PriceTrackerTile extends StatelessWidget {
  const PriceTrackerTile({
    super.key,
    required this.item,
    this.onAddPrice,
    this.onOpenHistory,
    this.onTap,
  });

  final Map<String, dynamic> item;
  final VoidCallback? onAddPrice;
  final VoidCallback? onOpenHistory;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final stats = priceStatsFromItem(item);
    final title = priceItemTitle(item);
    final platform = priceItemPlatform(item);
    final barcode = priceItemBarcode(item);
    final productUrl = priceItemProductUrl(item);
    final imageUrl = priceItemImageUrl(item);
    final itemId = item['id']?.toString() ?? '';
    final atTarget = stats.atTarget;
    final currentText = stats.current == null ? '—' : formatPriceAmount(stats.current);
    final lowestText = formatPriceAmount(stats.lowest);
    final targetText = stats.targetPrice == null ? '未设' : formatPriceAmount(stats.targetPrice);

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpenHistory ?? onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (imageUrl != null) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.network(
                        imageUrl,
                        width: 52,
                        height: 52,
                        fit: BoxFit.cover,
                        // v2.1 P1-B §8 D：52px 列表缩略图按显示尺寸解码。
                        cacheWidth: (52 * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1080).toInt(),
                        errorBuilder: (_, _, _) => Container(
                          width: 52,
                          height: 52,
                          color: cs.surfaceContainerHighest,
                          child: Icon(Icons.image_not_supported_outlined, size: 20, color: cs.onSurfaceVariant),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: cs.onSurface),
                        ),
                        if (platform != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: cs.secondaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                platform,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSecondaryContainer,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (atTarget) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        '已达标',
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.onPrimaryContainer),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.end,
                      spacing: 6,
                      runSpacing: 2,
                      children: [
                        Text(
                          currentText,
                          style: TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w800,
                            height: 1.1,
                            color: atTarget ? cs.primary : cs.onSurface,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text('当前价', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  PriceSparkline(points: stats.history, targetPrice: stats.targetPrice, height: 36, width: 104),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  _metaChip(context, Icons.trending_down, '历史最低 $lowestText'),
                  _metaChip(context, Icons.flag_outlined, '目标价 $targetText'),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                targetStatusText(stats),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: atTarget ? cs.primary : cs.onSurfaceVariant,
                ),
              ),
              if (barcode != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    children: [
                      Icon(Icons.qr_code_2, size: 14, color: cs.onSurfaceVariant),
                      const SizedBox(width: 3),
                      Flexible(
                        child: Text(
                          '条码 $barcode',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: onAddPrice,
                    icon: const Icon(Icons.add_chart, size: 17),
                    label: const Text('加价格记录'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    ),
                  ),
                  OutlinedButton.icon(
                    key: ValueKey(itemId.isEmpty ? 'wishlist-compare-price' : 'wishlist-compare-price-$itemId'),
                    onPressed: () => _showPriceCompareSheet(context, title),
                    icon: const Icon(Icons.compare_arrows_rounded, size: 16),
                    label: const Text('去比价'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    ),
                  ),
                  if (productUrl != null)
                    OutlinedButton.icon(
                      key: ValueKey(itemId.isEmpty ? 'wishlist-open-product' : 'wishlist-open-product-$itemId'),
                      onPressed: () => _openExternalUrl(context, productUrl),
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: const Text('打开商品页'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      ),
                    ),
                  TextButton(
                    onPressed: onOpenHistory,
                    child: Text('价史 ${stats.count} 条'),
                  ),
                  Text(
                    stats.latestSourceLabel,
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _metaChip(BuildContext context, IconData icon, String text) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: cs.onSurfaceVariant),
        const SizedBox(width: 3),
        Text(text, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
      ],
    );
  }
}

/// 价格追踪首页：心愿条目 + 目标价提醒。
class WishlistPage extends StatefulWidget {
  const WishlistPage({super.key, this.service, this.initialItems});

  /// 默认使用 [PriceService.instance]；单测可注入 fake。
  final PriceService? service;

  /// 可选的首屏快照（先展示再刷新）。
  final List<Map<String, dynamic>>? initialItems;

  @override
  State<WishlistPage> createState() => _WishlistPageState();
}

class _WishlistPageState extends State<WishlistPage> {
  late final PriceService _service = widget.service ?? PriceService.instance;

  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _alerts = [];
  int _unread = 0;
  bool _loading = true;
  String? _error;
  String _filter = 'all';

  @override
  void initState() {
    super.initState();
    if (widget.initialItems != null) {
      _items = List<Map<String, dynamic>>.from(widget.initialItems!);
      _loading = false;
    }
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      if (_items.isEmpty) _loading = true;
      _error = null;
    });
    try {
      final items = await _service.listItems();
      var alerts = <Map<String, dynamic>>[];
      var unread = 0;
      try {
        final a = await _service.listAlerts();
        alerts = a.alerts;
        unread = a.unread;
      } on PriceApiException {
        // 提醒接口失败不影响价格列表展示
      }
      if (!mounted) return;
      setState(() {
        _items = items;
        _alerts = alerts;
        _unread = unread;
        _loading = false;
        _error = null;
      });
    } on PriceApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '加载价格数据失败，请稍后重试';
      });
    }
  }

  void _toast(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  List<Map<String, dynamic>> get _visibleItems {
    if (_filter == 'target') {
      return _items.where((it) => priceStatsFromItem(it).atTarget).toList();
    }
    if (_filter == 'watching') {
      return _items.where((it) => !priceStatsFromItem(it).atTarget).toList();
    }
    return _items;
  }

  Future<void> _createItemFlow() async {
    final draft = await showDialog<_NewWishDraft>(
      context: context,
      builder: (_) => _NewWishDialog(service: _service),
    );
    if (draft == null) return;
    try {
      final id = await _service.createWishItem(
        title: draft.title,
        platform: draft.platform,
        barcode: draft.barcode,
        targetPrice: draft.targetPrice,
        productUrl: draft.productUrl,
        imageUrl: draft.imageUrl,
      );
      var recorded = false;
      if (draft.currentPrice != null) {
        try {
          await _service.recordPrice(itemId: id, price: draft.currentPrice!, source: 'manual', note: '初始价格');
          recorded = true;
        } on PriceApiException catch (e) {
          if (mounted) _toast('心愿已创建，但初始价格记录失败：${e.message}');
        }
      }
      if (mounted && recorded) _toast('已创建心愿并记录当前价 ${formatPriceAmount(draft.currentPrice)}');
      if (mounted && draft.currentPrice == null) _toast('已创建心愿「${draft.title}」');
    } on PriceApiException catch (e) {
      if (mounted) _toast(e.message);
    } catch (_) {
      if (mounted) _toast('创建失败，请稍后重试');
    }
    await _load();
  }

  Future<void> _openAddPrice({Map<String, dynamic>? item, String? barcode, String? title}) async {
    final ok = await addPriceRecordFlow(
      context,
      _service,
      itemId: item?['id']?.toString(),
      barcode: barcode,
      title: title ?? priceItemTitle(item),
    );
    if (ok) await _load();
  }

  Future<void> _startRecordFlow() async {
    if (_items.isEmpty) {
      _toast('还没有心愿条目，先新建一个心愿再记录价格');
      await _createItemFlow();
      return;
    }
    if (_items.length == 1) {
      await _openAddPrice(item: _items.first);
      return;
    }
    final chosen = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text('为哪个心愿记录价格？', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Theme.of(ctx).colorScheme.onSurface)),
            ),
            for (final it in _items)
              Builder(builder: (context) {
                final s = priceStatsFromItem(it);
                return ListTile(
                  leading: const Icon(Icons.shopping_bag_outlined),
                  title: Text(priceItemTitle(it), maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('当前 ${s.current == null ? '—' : formatPriceAmount(s.current)} · 历史最低 ${formatPriceAmount(s.lowest)}'),
                  onTap: () => Navigator.pop(ctx, it),
                );
              }),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen != null) await _openAddPrice(item: chosen);
  }

  Future<void> _lookupBarcodeFlow() async {
    final barcode = await showDialog<String>(
      context: context,
      builder: (_) => const _BarcodePromptDialog(title: '按条码查本地价史', confirmLabel: '查询'),
    );
    if (barcode == null) return;
    try {
      final res = await _service.historyByBarcode(barcode);
      if (!mounted) return;
      final changed = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => _BarcodeResultSheet(service: _service, barcode: barcode, initial: res, onChanged: _load),
      );
      if (changed == true) await _load();
    } on PriceApiException catch (e) {
      if (mounted) _toast(e.message);
    } catch (_) {
      if (mounted) _toast('查询失败，请稍后重试');
    }
  }

  Future<void> _openHistory(Map<String, dynamic> item) async {
    final id = item['id']?.toString();
    if (id == null || id.isEmpty) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _HistorySheet(
        service: _service,
        itemId: id,
        initialItem: item,
        onChanged: _load,
        onToast: _toast,
      ),
    );
  }

  Future<void> _openAlerts() async {
    final changed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _AlertsSheet(service: _service, initialAlerts: _alerts, onChanged: _load),
    );
    if (changed == true) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final visible = _visibleItems;
    final atTargetCount = _items.where((it) => priceStatsFromItem(it).atTarget).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('心愿与追价'),
        actions: [
          IconButton(
            tooltip: '按条码查本地价史',
            onPressed: _lookupBarcodeFlow,
            icon: const Icon(Icons.qr_code_scanner),
          ),
          IconButton(
            tooltip: '目标价提醒',
            onPressed: _openAlerts,
            icon: Badge(
              isLabelVisible: _unread > 0,
              label: Text(_unread > 99 ? '99+' : '$_unread'),
              child: const Icon(Icons.notifications_none),
            ),
          ),
          IconButton(
            tooltip: '新建心愿',
            onPressed: _createItemFlow,
            icon: const Icon(Icons.add_circle_outline),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _startRecordFlow,
        icon: const Icon(Icons.add),
        label: const Text('记价格'),
      ),
      body: _buildBody(context, cs, visible, atTargetCount),
    );
  }

  Widget _buildBody(BuildContext context, ColorScheme cs, List<Map<String, dynamic>> visible, int atTargetCount) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined, size: 40, color: cs.onSurfaceVariant),
              const SizedBox(height: 10),
              Text('价格追踪暂时不可用', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: cs.onSurface)),
              const SizedBox(height: 6),
              Text(_error!, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant)),
              const SizedBox(height: 12),
              FilledButton.tonal(onPressed: _load, child: const Text('重试')),
            ],
          ),
        ),
      );
    }

    final header = Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(Icons.savings_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '在追 ${_items.length} 件 · 已达标 $atTargetCount 件 · 未读提醒 $_unread 条',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              ChoiceChip(label: Text('全部 ${_items.length}'), selected: _filter == 'all', onSelected: (_) => setState(() => _filter = 'all')),
              ChoiceChip(label: Text('待降价 ${_items.length - atTargetCount}'), selected: _filter == 'watching', onSelected: (_) => setState(() => _filter = 'watching')),
              ChoiceChip(label: Text('已达标 $atTargetCount'), selected: _filter == 'target', onSelected: (_) => setState(() => _filter = 'target')),
            ],
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('刷新失败：$_error', style: TextStyle(fontSize: 12, color: cs.error)),
            ),
        ],
      ),
    );

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 96),
        children: [
          header,
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 36, 8, 24),
              child: Column(
                children: [
                  Icon(Icons.shopping_bag_outlined, size: 44, color: cs.onSurfaceVariant),
                  const SizedBox(height: 10),
                  Text('还没有在追的心愿', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: cs.onSurface)),
                  const SizedBox(height: 6),
                  Text(
                    '点右上角「＋」新建心愿并设目标价，\n之后每次看到好价就记一笔，跌到目标价会提醒你。',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(onPressed: _createItemFlow, icon: const Icon(Icons.add), label: const Text('新建心愿')),
                ],
              ),
            )
          else if (visible.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 36, 8, 24),
              child: Text(
                _filter == 'target' ? '还没有达标的条目，继续记价格吧' : '这里暂时没有条目',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
              ),
            )
          else
            for (final it in visible)
              PriceTrackerTile(
                item: it,
                onAddPrice: () => _openAddPrice(item: it),
                onOpenHistory: () => _openHistory(it),
              ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 对话框 / 底部弹层
// ---------------------------------------------------------------------------

class _NewWishDraft {
  const _NewWishDraft({
    required this.title,
    this.platform,
    this.barcode,
    this.targetPrice,
    this.currentPrice,
    this.productUrl,
    this.imageUrl,
  });
  final String title;
  final String? platform;
  final String? barcode;
  final double? targetPrice;
  final double? currentPrice;
  final String? productUrl;
  final String? imageUrl;
}

class _NewWishDialog extends StatefulWidget {
  const _NewWishDialog({required this.service});
  final PriceService service;
  @override
  State<_NewWishDialog> createState() => _NewWishDialogState();
}

class _NewWishDialogState extends State<_NewWishDialog> {
  final _link = TextEditingController();
  final _title = TextEditingController();
  final _barcode = TextEditingController();
  final _target = TextEditingController();
  final _current = TextEditingController();
  String? _platform;
  String? _productUrl;
  String? _imageUrl;
  String? _previewTitle;
  double? _previewPrice;
  String? _previewImage;
  String? _clipboardText;
  String? _error;
  String? _parseStatus;
  List<String> _warnings = const [];
  bool _parsing = false;

  @override
  void initState() {
    super.initState();
    // 打开弹窗时只"检测"剪贴板，不静默覆盖用户输入；用户点提示条才填入。
    WidgetsBinding.instance.addPostFrameCallback((_) => _peekClipboard());
  }

  Future<void> _peekClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (!mounted || text.isEmpty) return;
      if (!looksLikeEcommerceLinkText(text)) return;
      setState(() => _clipboardText = text);
    } catch (_) {
      // 无剪贴板权限/测试环境：静默忽略
    }
  }

  @override
  void dispose() {
    _link.dispose();
    _title.dispose();
    _barcode.dispose();
    _target.dispose();
    _current.dispose();
    super.dispose();
  }

  Future<void> _parseLink() async {
    final text = _link.text.trim();
    if (text.isEmpty) {
      setState(() {
        _error = '请先粘贴商品链接或分享文案';
        _parseStatus = null;
      });
      return;
    }
    setState(() {
      _parsing = true;
      _error = null;
      _parseStatus = '正在解析…';
      _warnings = const [];
    });
    try {
      final res = await widget.service.parseLink(text);
      if (!mounted) return;
      final title = (res['title'] ?? '').toString().trim();
      final platform = (res['platform'] ?? '').toString().trim();
      final price = parsePositivePriceValue(res['price']);
      final url = (res['url'] ?? '').toString().trim();
      final image = (res['image_url'] ?? '').toString().trim();
      final warnings = (res['warnings'] is List)
          ? (res['warnings'] as List).map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
          : const <String>[];
      setState(() {
        _parsing = false;
        if (title.isNotEmpty) {
          _title.text = title;
          _previewTitle = title;
        }
        if (platform.isNotEmpty) _platform = platform;
        if (price != null) {
          _current.text = price.toStringAsFixed(price.truncateToDouble() == price ? 0 : 2);
          _previewPrice = price;
        }
        if (url.isNotEmpty) _productUrl = url;
        if (image.isNotEmpty) {
          _previewImage = image;
          _imageUrl = image;
        }
        _warnings = warnings;
        _parseStatus = (title.isEmpty && price == null && url.isEmpty)
            ? '没有解析出商品信息，请检查链接或手动填写'
            : '已解析，请核对后保存';
        if (_clipboardText != null && _link.text.trim() == _clipboardText) {
          _clipboardText = null;
        }
      });
    } on PriceApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _parseStatus = null;
        _error = '解析失败：${e.message}';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _parseStatus = null;
        _error = '解析失败，请检查网络后重试';
      });
    }
  }

  void _fillFromClipboard() {
    final text = _clipboardText ?? '';
    if (text.isEmpty) return;
    setState(() {
      _link.text = text;
      _clipboardText = null;
    });
  }

  String? _normBarcode(String raw) {
    final s = raw.replaceAll(RegExp(r'[^0-9A-Za-z]'), '');
    if (s.isEmpty) return null;
    if (s.length < 4 || s.length > 32) return '';
    return s;
  }

  void _submit() {
    final title = _title.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '请填写心愿名称');
      return;
    }
    final targetRaw = _target.text.trim();
    final currentRaw = _current.text.trim();
    final target = targetRaw.isEmpty ? null : parsePositivePriceValue(targetRaw);
    final current = currentRaw.isEmpty ? null : parsePositivePriceValue(currentRaw);
    if (targetRaw.isNotEmpty && target == null) {
      setState(() => _error = '目标价需为大于 0 的数字');
      return;
    }
    if (currentRaw.isNotEmpty && current == null) {
      setState(() => _error = '当前价需为大于 0 的数字');
      return;
    }
    String? barcode;
    if (_barcode.text.trim().isNotEmpty) {
      final b = _normBarcode(_barcode.text);
      if (b == null || b.isEmpty) {
        setState(() => _error = '条码需为 4-32 位数字/字母');
        return;
      }
      barcode = b;
    }
    final platform = _platform?.trim() ?? '';
    Navigator.pop(
      context,
      _NewWishDraft(
        title: title,
        platform: platform.isEmpty ? null : platform,
        barcode: barcode,
        targetPrice: target,
        currentPrice: current,
        productUrl: _productUrl,
        imageUrl: _imageUrl,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final platforms = <String>[
      ...kWishlistPlatforms,
      if (_platform != null && _platform!.trim().isNotEmpty && !kWishlistPlatforms.contains(_platform!.trim()))
        _platform!.trim(),
    ];
    return AlertDialog(
      title: const Text('新建心愿'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('wishlist-link-input'),
              controller: _link,
              minLines: 2,
              maxLines: 4,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(
                labelText: '粘贴商品链接或分享文案',
                hintText: '如：淘宝/京东/拼多多分享链接或整段分享口令',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton.tonalIcon(
                  key: const ValueKey('wishlist-parse-link'),
                  onPressed: _parsing ? null : _parseLink,
                  icon: _parsing
                      ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.auto_awesome, size: 17),
                  label: Text(_parsing ? '解析中…' : '一键解析'),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _parseStatus ?? '粘贴链接后自动识别平台/标题/价格',
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            if (_clipboardText != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: ActionChip(
                  key: const ValueKey('wishlist-clipboard-fill'),
                  avatar: const Icon(Icons.content_paste_go, size: 16),
                  label: const Text('检测到剪贴板商品链接，点击填入'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _fillFromClipboard,
                ),
              ),
            if (_warnings.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final w in _warnings)
                      Text('· $w', style: TextStyle(fontSize: 11.5, color: Colors.orange.shade800)),
                  ],
                ),
              ),
            if (_previewTitle != null || _previewPrice != null || _previewImage != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_previewImage != null) ...[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: Image.network(
                            _previewImage!,
                            width: 44,
                            height: 44,
                            fit: BoxFit.cover,
                            // v2.1 P1-B §8 D：44px 预览缩略图按显示尺寸解码。
                            cacheWidth: (44 * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1080).toInt(),
                            errorBuilder: (_, _, _) => Container(
                              width: 44,
                              height: 44,
                              color: cs.surfaceContainerHighest,
                              child: Icon(Icons.image_not_supported_outlined, size: 18, color: cs.onSurfaceVariant),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (_previewTitle != null)
                              Text(
                                _previewTitle!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurface),
                              ),
                            if (_previewPrice != null)
                              Text(
                                '解析价格 ${formatPriceAmount(_previewPrice)}',
                                style: TextStyle(fontSize: 12, color: cs.primary, fontWeight: FontWeight.w600),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 10),
            TextField(
              key: const Key('new-wish-title'),
              controller: _title,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(labelText: '心愿名称（必填）', hintText: '如：降噪蓝牙耳机'),
            ),
            const SizedBox(height: 8),
            AppDropdownField<String>(
              key: const ValueKey('new-wish-platform'),
              label: '购买平台',
              hint: '选择平台或自定义',
              value: (_platform == null || _platform!.trim().isEmpty) ? null : _platform!.trim(),
              items: [
                for (final p in platforms) AppDropdownOption<String>(value: p, label: p),
              ],
              allowCustom: true,
              customLabel: '自定义平台…',
              customDialogTitle: '输入购买平台',
              onChanged: (v) => setState(() => _platform = v),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('new-wish-current'),
                    controller: _current,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                    decoration: const InputDecoration(labelText: '当前价（可选）', prefixText: '¥ '),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const Key('new-wish-target'),
                    controller: _target,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                    decoration: const InputDecoration(labelText: '目标价（可选）', prefixText: '¥ '),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 4),
                title: const Text('更多 / 条码（线下超市比价可选）', style: TextStyle(fontSize: 13)),
                children: [
                  TextField(
                    key: const Key('new-wish-barcode'),
                    controller: _barcode,
                    decoration: const InputDecoration(labelText: '条码（可选，4-32 位）', hintText: '扫码枪/包装上的 EAN/UPC 数字'),
                  ),
                ],
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(fontSize: 12.5, color: cs.error)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(key: const Key('new-wish-save'), onPressed: _submit, child: const Text('创建')),
      ],
    );
  }
}

/// 记录价格对话框的返回值。
typedef PriceDraft = ({double price, String source, String? note});

class _PriceEntryDialog extends StatefulWidget {
  const _PriceEntryDialog({required this.title});
  final String title;

  @override
  State<_PriceEntryDialog> createState() => _PriceEntryDialogState();
}

class _PriceEntryDialogState extends State<_PriceEntryDialog> {
  final _price = TextEditingController();
  final _note = TextEditingController();
  String _source = 'manual';
  String? _error;

  @override
  void dispose() {
    _price.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    final p = parsePositivePriceValue(_price.text);
    if (p == null) {
      setState(() => _error = '请输入大于 0 的价格（最多两位小数）');
      return;
    }
    final note = _note.text.trim();
    Navigator.pop<PriceDraft>(context, (price: p, source: _source, note: note.isEmpty ? null : note));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text('加价格记录${widget.title.isEmpty ? '' : ' · ${widget.title}'}', maxLines: 2, overflow: TextOverflow.ellipsis),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const Key('price-input'),
              controller: _price,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,，¥￥]'))],
              decoration: InputDecoration(
                labelText: '价格（元，必填，需大于 0）',
                prefixText: '¥ ',
                errorText: _error,
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            Text('价格来源', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final s in kPriceSources)
                  ChoiceChip(
                    key: Key('price-source-$s'),
                    label: Text(priceSourceLabel(s)),
                    selected: _source == s,
                    onSelected: (_) => setState(() => _source = s),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('price-note-input'),
              controller: _note,
              maxLength: 60,
              decoration: const InputDecoration(labelText: '备注（可选）', hintText: '如：券后价 / 百亿补贴 / 门店特价', counterText: ''),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(key: const Key('price-cancel'), onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(key: const Key('price-save'), onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}

/// 弹出「加价格记录」对话框并提交；返回是否成功写入。页面与弹层共用。
Future<bool> addPriceRecordFlow(
  BuildContext context,
  PriceService service, {
  String? itemId,
  String? barcode,
  String? title,
}) async {
  final draft = await showDialog<PriceDraft>(
    context: context,
    builder: (_) => _PriceEntryDialog(title: title ?? ''),
  );
  if (draft == null) return false;
  try {
    final res = await service.recordPrice(
      itemId: itemId,
      barcode: barcode,
      price: draft.price,
      source: draft.source,
      note: draft.note,
    );
    final messenger = context.mounted ? ScaffoldMessenger.maybeOf(context) : null;
    String msg;
    if (res['alert_created'] == true) {
      msg = '已到目标价！已记录 ${formatPriceAmount(draft.price)}，并生成一条提醒';
    } else if (res['at_target'] == true) {
      msg = '已记录 ${formatPriceAmount(draft.price)}（已达标，同一目标价此前已提醒过）';
    } else {
      msg = '已记录 ${formatPriceAmount(draft.price)}';
    }
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(msg)));
    return true;
  } on PriceApiException catch (e) {
    if (context.mounted) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(SnackBar(content: Text(e.message)));
    }
    return false;
  } catch (_) {
    if (context.mounted) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(const SnackBar(content: Text('保存失败，请稍后重试')));
    }
    return false;
  }
}

class _BarcodePromptDialog extends StatefulWidget {
  const _BarcodePromptDialog({required this.title, required this.confirmLabel});
  final String title;
  final String confirmLabel;

  @override
  State<_BarcodePromptDialog> createState() => _BarcodePromptDialogState();
}

class _BarcodePromptDialogState extends State<_BarcodePromptDialog> {
  final _ctrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final s = _ctrl.text.replaceAll(RegExp(r'[^0-9A-Za-z]'), '');
    if (s.length < 4 || s.length > 32) {
      setState(() => _error = '请输入 4-32 位条码（数字/字母，可含空格或短横线）');
      return;
    }
    Navigator.pop(context, s);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('barcode-input'),
            controller: _ctrl,
            autofocus: true,
            textInputAction: TextInputAction.done,
            keyboardType: TextInputType.text,
            decoration: InputDecoration(labelText: '商品条码', hintText: '如 6901234567890', errorText: _error),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 8),
          Text(
            '支持扫码枪或手动输入，仅匹配本人价史。',
            style: TextStyle(fontSize: 12, height: 1.45, color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(key: const Key('barcode-confirm'), onPressed: _submit, child: Text(widget.confirmLabel)),
      ],
    );
  }
}

class _BarcodeResultSheet extends StatefulWidget {
  const _BarcodeResultSheet({required this.service, required this.barcode, required this.initial, required this.onChanged});
  final PriceService service;
  final String barcode;
  final Map<String, dynamic> initial;
  final Future<void> Function() onChanged;

  @override
  State<_BarcodeResultSheet> createState() => _BarcodeResultSheetState();
}

class _BarcodeResultSheetState extends State<_BarcodeResultSheet> {
  late Map<String, dynamic> _data = widget.initial;

  Future<void> _reload() async {
    try {
      final res = await widget.service.historyByBarcode(widget.barcode);
      if (!mounted) return;
      setState(() => _data = res);
    } on PriceApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _record() async {
    final ok = await addPriceRecordFlow(context, widget.service, barcode: widget.barcode, title: '条码 ${widget.barcode}');
    if (ok) {
      await _reload();
      await widget.onChanged();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final stats = computePriceStats(_data['history'], null);
    final rawItems = _data['items'];
    final items = rawItems is List ? rawItems.whereType<Map>().toList() : const <Map>[];
    final current = _data['current'] ?? stats.current;
    final lowest = _data['lowest'] ?? stats.lowest;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Text('条码 ${widget.barcode}', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: cs.onSurface)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  '本地记录 ${stats.count} 条 · 当前 ${formatPriceAmount(current)} · 历史最低 ${formatPriceAmount(lowest)}',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (stats.count == 0)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '本地还没有这个条码的价史。可以在心愿条目详情里把条码绑定到心愿，之后扫码/输入条码记价就会归到这件心愿下。',
                            style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
                          ),
                        )
                      else ...[
                        for (final it in items)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              '关联心愿：${priceItemTitle(it)} · 历史最低 ${formatPriceAmount(priceStatsFromItem(Map<String, dynamic>.from(it)).lowest)}',
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface),
                            ),
                          ),
                        const SizedBox(height: 4),
                        for (final p in stats.history.reversed)
                          _HistoryRow(point: p, onDelete: null),
                      ],
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: FilledButton.icon(
                  key: const Key('barcode-record-btn'),
                  onPressed: _record,
                  icon: const Icon(Icons.add_chart),
                  label: const Text('为该条码记录价格'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({required this.point, this.onDelete});
  final PricePoint point;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Container(
            width: 6,
            height: 6,
            margin: const EdgeInsets.only(right: 8),
            decoration: BoxDecoration(color: cs.primary.withValues(alpha: 0.65), shape: BoxShape.circle),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${formatPriceAmount(point.price)} · ${priceSourceLabel(point.source)}${point.note == null ? '' : ' · ${point.note}'}',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(formatPriceTime(point.at), style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
              ],
            ),
          ),
          if (onDelete != null)
            IconButton(
              tooltip: '删除这条记录',
              onPressed: onDelete,
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.delete_outline, size: 18, color: cs.onSurfaceVariant),
            ),
        ],
      ),
    );
  }
}

class _HistorySheet extends StatefulWidget {
  const _HistorySheet({
    required this.service,
    required this.itemId,
    required this.initialItem,
    required this.onChanged,
    required this.onToast,
  });
  final PriceService service;
  final String itemId;
  final Map<String, dynamic> initialItem;
  final Future<void> Function() onChanged;
  final void Function(String message) onToast;

  @override
  State<_HistorySheet> createState() => _HistorySheetState();
}

class _HistorySheetState extends State<_HistorySheet> {
  late Map<String, dynamic> _item = widget.initialItem;
  bool _busy = false;

  Future<void> _reload() async {
    try {
      final item = await widget.service.itemDetail(widget.itemId);
      if (!mounted) return;
      if (item != null) setState(() => _item = item);
    } on PriceApiException catch (e) {
      if (mounted) widget.onToast(e.message);
    } catch (_) {
      // 保留旧数据展示
    }
  }

  Future<void> _addPrice() async {
    final ok = await addPriceRecordFlow(context, widget.service, itemId: widget.itemId, title: priceItemTitle(_item));
    if (ok) {
      await _reload();
      await widget.onChanged();
    }
  }

  Future<void> _editTarget() async {
    final stats = priceStatsFromItem(_item);
    final draft = await showDialog<({double? price, bool clear})>(
      context: context,
      builder: (_) => _TargetDialog(initial: stats.targetPrice, title: priceItemTitle(_item)),
    );
    if (draft == null) return;
    setState(() => _busy = true);
    try {
      await widget.service.updateItem(widget.itemId, targetPrice: draft.price, clearTarget: draft.clear);
      widget.onToast(draft.clear ? '已清除目标价' : '目标价已设为 ${formatPriceAmount(draft.price)}');
      await _reload();
      await widget.onChanged();
    } on PriceApiException catch (e) {
      if (mounted) widget.onToast(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editBarcode() async {
    final stats = priceItemBarcode(_item);
    final bc = await showDialog<String>(
      context: context,
      builder: (_) => _BarcodePromptDialog(title: stats == null ? '绑定条码' : '修改条码', confirmLabel: '保存'),
    );
    if (bc == null) return;
    setState(() => _busy = true);
    try {
      await widget.service.updateItem(widget.itemId, barcode: bc);
      widget.onToast('条码已绑定：$bc');
      await _reload();
      await widget.onChanged();
    } on PriceApiException catch (e) {
      if (mounted) widget.onToast(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deletePoint(int index, PricePoint p) async {
    final cs = Theme.of(context).colorScheme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这条价格记录？'),
        content: Text('${formatPriceTime(p.at)} · ${formatPriceAmount(p.price)} · ${priceSourceLabel(p.source)}。删除后当前价与历史最低会重新计算。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: cs.error, foregroundColor: cs.onError),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final res = await widget.service.deleteRecord(widget.itemId, index: index);
      final updated = res['item'];
      if (updated is Map && mounted) {
        setState(() => _item = Map<String, dynamic>.from(updated));
      } else {
        await _reload();
      }
      widget.onToast('已删除 1 条价格记录');
      await widget.onChanged();
    } on PriceApiException catch (e) {
      if (mounted) widget.onToast(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final stats = priceStatsFromItem(_item);
    final title = priceItemTitle(_item);
    final barcode = priceItemBarcode(_item);
    final history = stats.history;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.86),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: cs.onSurface)),
                    ),
                    if (stats.atTarget)
                      Container(
                        margin: const EdgeInsets.only(left: 8),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(color: cs.primaryContainer, borderRadius: BorderRadius.circular(8)),
                        child: Text('已达标', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.onPrimaryContainer)),
                      ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: double.infinity,
                              height: 108,
                              child: history.length >= 2
                                  ? CustomPaint(
                                      key: const Key('price-history-chart'),
                                      painter: _SparklinePainter(
                                        points: history,
                                        targetPrice: stats.targetPrice,
                                        lineColor: cs.primary,
                                        targetColor: cs.tertiary,
                                        fillColor: cs.primary.withValues(alpha: 0.08),
                                        strokeWidth: 2.2,
                                      ),
                                      child: const SizedBox.expand(),
                                    )
                                  : Center(
                                      child: Text(
                                        history.isEmpty ? '还没有价格记录' : '再记 1 次价格后显示走势图',
                                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                                      ),
                                    ),
                            ),
                            const SizedBox(height: 4),
                            Row(
                              children: [
                                Expanded(child: _stat(context, '当前价', stats.current == null ? '—' : formatPriceAmount(stats.current), highlight: stats.atTarget)),
                                Expanded(child: _stat(context, '历史最低', formatPriceAmount(stats.lowest))),
                                Expanded(child: _stat(context, '目标价', stats.targetPrice == null ? '未设' : formatPriceAmount(stats.targetPrice))),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(targetStatusText(stats), style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: stats.atTarget ? cs.primary : cs.onSurfaceVariant)),
                            if (stats.lowestAt != null)
                              Padding(
                                padding: const EdgeInsets.only(top: 2),
                                child: Text('历史最低出现在 ${formatPriceTime(stats.lowestAt)}', style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          FilledButton.tonalIcon(
                            key: const Key('sheet-add-price'),
                            onPressed: _busy ? null : _addPrice,
                            icon: const Icon(Icons.add_chart, size: 17),
                            label: const Text('加价格记录'),
                          ),
                          OutlinedButton.icon(
                            key: const Key('sheet-edit-target'),
                            onPressed: _busy ? null : _editTarget,
                            icon: const Icon(Icons.flag_outlined, size: 17),
                            label: Text(stats.targetPrice == null ? '设目标价' : '改目标价'),
                          ),
                          OutlinedButton.icon(
                            key: const Key('sheet-edit-barcode'),
                            onPressed: _busy ? null : _editBarcode,
                            icon: const Icon(Icons.qr_code_2, size: 17),
                            label: Text(barcode == null ? '绑定条码' : '条码 $barcode', overflow: TextOverflow.ellipsis),
                          ),
                          OutlinedButton.icon(
                            key: const Key('sheet-compare-price'),
                            onPressed: () => _showPriceCompareSheet(context, title),
                            icon: const Icon(Icons.compare_arrows_rounded, size: 17),
                            label: const Text('去比价'),
                          ),
                          if (priceItemProductUrl(_item) != null)
                            OutlinedButton.icon(
                              key: const Key('sheet-open-product'),
                              onPressed: () => _openExternalUrl(context, priceItemProductUrl(_item)!),
                              icon: const Icon(Icons.open_in_new, size: 17),
                              label: const Text('打开商品页'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text('价格记录（${history.length} 条）', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: cs.onSurface)),
                      const SizedBox(height: 4),
                      if (history.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Text('还没有价格记录。点「加价格记录」记下第一次看到的价格，之后每次降价都记一笔。', style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant)),
                        )
                      else
                        for (var i = history.length - 1; i >= 0; i--)
                          _HistoryRow(point: history[i], onDelete: _busy ? null : () => _deletePoint(i, history[i])),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _stat(BuildContext context, String label, String value, {bool highlight = false}) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(value, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: highlight ? cs.primary : cs.onSurface)),
        Text(label, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
      ],
    );
  }
}

class _TargetDialog extends StatefulWidget {
  const _TargetDialog({required this.initial, required this.title});
  final double? initial;
  final String title;

  @override
  State<_TargetDialog> createState() => _TargetDialogState();
}

class _TargetDialogState extends State<_TargetDialog> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initial == null ? '' : widget.initial!.toStringAsFixed(2));
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _ctrl.text.trim();
    if (raw.isEmpty) {
      Navigator.pop(context, (price: null, clear: true));
      return;
    }
    final p = parsePositivePriceValue(raw);
    if (p == null) {
      setState(() => _error = '目标价需为大于 0 的数字（最多两位小数）');
      return;
    }
    Navigator.pop(context, (price: p, clear: false));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text('设置目标价 · ${widget.title}', maxLines: 2, overflow: TextOverflow.ellipsis),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('target-input'),
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,，¥￥]'))],
            decoration: InputDecoration(labelText: '目标价（元）', prefixText: '¥ ', errorText: _error, hintText: '留空表示清除目标价'),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 8),
          Text(
            '价格 ≤ 目标价时提醒一次，修改后重置。',
            style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(key: const Key('target-save'), onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}

class _AlertsSheet extends StatefulWidget {
  const _AlertsSheet({required this.service, required this.initialAlerts, required this.onChanged});
  final PriceService service;
  final List<Map<String, dynamic>> initialAlerts;
  final Future<void> Function() onChanged;

  @override
  State<_AlertsSheet> createState() => _AlertsSheetState();
}

class _AlertsSheetState extends State<_AlertsSheet> {
  late List<Map<String, dynamic>> _alerts = List<Map<String, dynamic>>.from(widget.initialAlerts);
  late int _unread = widget.initialAlerts.where((a) => a['read_at'] == null).length;
  bool _busy = false;

  Future<void> _reload() async {
    try {
      final res = await widget.service.listAlerts();
      if (!mounted) return;
      setState(() {
        _alerts = res.alerts;
        _unread = res.unread;
      });
    } on PriceApiException catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _markRead(Map<String, dynamic> alert) async {
    if (alert['read_at'] != null) return;
    final id = alert['id']?.toString();
    if (id == null) return;
    setState(() => _busy = true);
    try {
      await widget.service.markAlertRead(id);
      await _reload();
      await widget.onChanged();
    } on PriceApiException catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(e.message)));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _markAll() async {
    setState(() => _busy = true);
    try {
      await widget.service.markAllAlertsRead();
      await _reload();
      await widget.onChanged();
    } on PriceApiException catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(e.message)));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 12, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text('目标价提醒${_unread > 0 ? '（$_unread 条未读）' : ''}', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: cs.onSurface)),
                  ),
                  TextButton(
                    key: const Key('alerts-read-all'),
                    onPressed: _busy || _unread == 0 ? null : _markAll,
                    child: const Text('全部已读'),
                  ),
                ],
              ),
            ),
            Flexible(
              child: _alerts.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
                      child: Text(
                        '还没有目标价提醒。记录的价格跌到或低于目标价时，会在这里出现一条提醒（同一目标价只提醒一次，不重复轰炸）。',
                        style: TextStyle(fontSize: 12.5, height: 1.55, color: cs.onSurfaceVariant),
                      ),
                    )
                  : ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      children: [
                        for (final a in _alerts)
                          ListTile(
                            leading: Icon(
                              a['read_at'] == null ? Icons.notifications_active_outlined : Icons.notifications_none,
                              color: a['read_at'] == null ? cs.primary : cs.onSurfaceVariant,
                            ),
                            title: Text((a['message'] ?? a['title'] ?? '已达到目标价').toString(), style: TextStyle(fontSize: 13.5, fontWeight: a['read_at'] == null ? FontWeight.w700 : FontWeight.w500)),
                            subtitle: Text(formatPriceTime(a['created_at']), style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                            trailing: a['read_at'] == null ? Text('未读', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.primary)) : null,
                            onTap: _busy ? null : () => _markRead(a),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
