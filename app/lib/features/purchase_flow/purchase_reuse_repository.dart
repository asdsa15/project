import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_reuse.dart';

/// F4「照上次买」的最近记录读取：复用现有 ApiClient 的鉴权与会话错误约定。
class PurchaseReuseRepository {
  PurchaseReuseRepository(this.state);

  final AppState state;

  static const String recentPath = '/api/purchase-flow/shopping-runs/recent';
  static const String receiptsPathPrefix = '/api/purchase-flow/receipts/';

  /// 读取本人、当前实例、status='matched' 且未撤销的最新清单。
  ///
  /// 返回 null 表示没有可复用的记录（接口 run=null 或返回了不满足条件的 run）。
  /// 网络/鉴权失败以异常抛出，由页面决定轻提示并保留手工入口。
  Future<ShoppingRun?> fetchRecent() async {
    final data = await state.client.requestJson('GET', recentPath);
    final raw = data['run'];
    if (raw is! Map) return null;
    final run = ShoppingRun.fromJson(raw);
    if (run.runId.trim().isEmpty) return null;
    if (run.status.trim().toLowerCase() != 'matched') return null;
    final undone = (run.undoneAt ?? '').trim();
    if (undone.isNotEmpty && undone != 'null') return null;
    return run;
  }

  /// 读取上次采购对应的收据明细，提取替代品**实际购得**的标题与数量。
  ///
  /// 只用于展示和让用户确认规格，不携带金额/价格/凭证信息进入草稿。
  /// 读取失败时返回空 map（UI 会禁用替代项的确认与勾选，不影响其它类型）。
  Future<Map<String, SubstituteActual>> fetchSubstituteActuals(
    ShoppingRun run,
  ) async {
    final receiptId = (run.receiptId ?? '').trim();
    final substitutes = run.items
        .where((it) => reuseKindOf(it) == ReuseKind.substitute)
        .toList(growable: false);
    if (receiptId.isEmpty || substitutes.isEmpty) {
      return const <String, SubstituteActual>{};
    }
    try {
      final data = await state.client.requestJson(
        'GET',
        '$receiptsPathPrefix$receiptId',
      );
      final receipt = PurchaseReceipt.fromJson(data);
      // 服务端 payload 行按真实入库格式保存：名称在 `name`（`title` 仅为兼容旧夹具），
      // 数量是字符串 `qty`，单位在独立的 `unit` 字段；同一替代目标可能有多行（例如分两次称重）。
      final grouped = <String, List<_ActualLine>>{};
      for (final line in receipt.payloadItems) {
        final target =
            (line['substitute_for_shopping_item_id'] ?? '').toString().trim();
        final name = (line['name'] ?? line['title'] ?? '').toString().trim();
        final qty = _lineQtyText(line);
        if (target.isEmpty || name.isEmpty || qty.isEmpty) continue;
        for (final item in substitutes) {
          final ref = (item.shoppingItemId ?? '').trim();
          if (target == ref || target == item.id) {
            grouped.putIfAbsent(item.id, () => <_ActualLine>[]).add(
                  _ActualLine(title: name, qtyText: qty),
                );
          }
        }
      }
      return <String, SubstituteActual>{
        for (final entry in grouped.entries)
          entry.key: _mergeActualLines(entry.value),
      };
    } catch (_) {
      return const <String, SubstituteActual>{};
    }
  }
}

class _ActualLine {
  const _ActualLine({required this.title, required this.qtyText});

  final String title;
  final String qtyText;
}

final RegExp _bareQtyNumber = RegExp(r'^\d+(?:\.\d+)?$');

/// 把 payload 行的 `qty` + `unit` 合成为可读数量：
/// 仅当 `qty` 是纯数字且 `unit` 非空时拼接单位；已带单位的数量原样保留，不重复拼接。
String _lineQtyText(Map<String, dynamic> line) {
  final rawQty = (line['qty'] ?? '').toString().trim();
  final unit = (line['unit'] ?? '').toString().trim();
  if (rawQty.isNotEmpty && unit.isNotEmpty && _bareQtyNumber.hasMatch(rawQty)) {
    return '$rawQty$unit';
  }
  if (rawQty.isNotEmpty) return rawQty;
  return unit;
}

/// 合并指向同一替代品的多条实际购入行：名称去重并列；数量仅在全部可解析且单位相同时求和，
/// 否则原样并列，绝不猜测换算。
SubstituteActual _mergeActualLines(List<_ActualLine> lines) {
  final titles = <String>[];
  for (final l in lines) {
    if (!titles.contains(l.title)) titles.add(l.title);
  }
  String qtyText;
  final parsed = <ParsedQty>[];
  var allParsed = true;
  for (final l in lines) {
    final p = parseQtyText(l.qtyText);
    if (p == null) {
      allParsed = false;
      break;
    }
    parsed.add(p);
  }
  final units = parsed.map((p) => p.unit).toSet();
  if (allParsed && parsed.length == lines.length && units.length == 1) {
    final sum = parsed.fold<num>(0, (acc, p) => acc + p.value);
    final first = lines.first.qtyText;
    final unitRaw =
        first.replaceFirst(RegExp(r'^\s*\d+(?:\.\d+)?\s*'), '').trim();
    qtyText = '${formatQty(sum)}$unitRaw';
  } else {
    qtyText = lines.map((l) => l.qtyText).join(' + ');
  }
  return SubstituteActual(title: titles.join(' / '), qtyText: qtyText);
}
