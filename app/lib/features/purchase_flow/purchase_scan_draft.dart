// 扫描小票 → 采购流程的轻量草稿桥。
//
// 这里只搬运「用户可编辑的商品行 + 实付」以及商户/购买时间提示：
// 不搬运图片、不搬运服务端凭证号、不搬运命中购物项/支付事件/食材库存/价格记录等
// 副作用字段。草稿只存在内存里，取消不会产生任何业务记录；真正写入仍由
// PurchaseFlowRepository.previewReceipt / commitReceipt 完成。
import 'package:flutter/foundation.dart';

import 'purchase_flow_models.dart';

/// 扫描核对页生成的一行草稿（数量保持用户输入文本，不预设单位/食材属性）。
@immutable
class ScanReceiptLineDraft {
  const ScanReceiptLineDraft({
    required this.name,
    required this.qty,
    required this.lineTotalCents,
    this.unit,
  });

  final String name;
  final String qty;
  final int? lineTotalCents;
  final String? unit;

  bool get hasValidIdentity => name.trim().isNotEmpty && qty.trim().isNotEmpty;
}

/// 扫描核对页交给采购流程的草稿。仅含可编辑商品行、实付与展示用元信息。
@immutable
class ScanReceiptDraft {
  const ScanReceiptDraft({
    required this.lines,
    required this.paidCents,
    this.merchant = '',
    this.occurredAt = '',
  });

  final List<ScanReceiptLineDraft> lines;
  final int paidCents;
  final String merchant;
  final String occurredAt;

  /// 带入采购前的轻量校验：只要求每行有名称、数量，且实付大于 0。
  /// 有意不要求「行合计 == 实付」——整单优惠/抹零会在采购核对页里再校验。
  List<String> validateForPurchase() {
    final out = <String>[];
    if (lines.isEmpty) out.add('至少需要一条商品行');
    for (var i = 0; i < lines.length; i++) {
      final l = lines[i];
      if (l.name.trim().isEmpty) out.add('第 ${i + 1} 行商品名称为空');
      if (l.qty.trim().isEmpty) out.add('第 ${i + 1} 行数量为空');
    }
    if (paidCents <= 0) out.add('实付金额必须大于 0');
    return out;
  }

  /// 转成采购流程 preview/commit 的 payload 草稿。
  ///
  /// 扫描草稿不设置 is_food / save_pantry / record_price=true 等默认副作用：
  /// savePantry/食材入冰箱由采购核对页显式勾选决定；本方法仅搬运行与实付。
  ReceiptPayloadDraft toReceiptPayloadDraft({
    required String receiptId,
    required String occurredAtIso,
    int? subtotalCents,
    int discountCents = 0,
    int surchargeCents = 0,
    String? runId,
    bool releaseRemainingClaims = false,
    Map<String, String> shoppingItemIdByLineName = const <String, String>{},
    Map<String, String> substituteForByLineName = const <String, String>{},
  }) {
    final items = <ReceiptLineDraft>[];
    for (final l in lines) {
      final key = normalizeScanItemTitle(l.name);
      final lineTotal = l.lineTotalCents;
      items.add(
        ReceiptLineDraft(
          name: l.name.trim(),
          qty: l.qty.trim(),
          unit: (l.unit ?? '').trim().isEmpty ? null : l.unit!.trim(),
          lineTotalCents: lineTotal,
          unitPriceCents: null,
          isFood: false,
          savePantry: false,
          recordPrice: lineTotal != null,
          shoppingItemId: shoppingItemIdByLineName[key],
          substituteForShoppingItemId: substituteForByLineName[key],
        ),
      );
    }
    final m = merchant.trim();
    return ReceiptPayloadDraft(
      receiptId: receiptId,
      occurredAt: occurredAtIso,
      paidCents: paidCents,
      items: items,
      merchant: m.isEmpty ? null : m,
      subtotalCents: subtotalCents,
      discountCents: discountCents,
      surchargeCents: surchargeCents,
      runId: runId,
      releaseRemainingClaims: releaseRemainingClaims,
    );
  }
}

/// 商品名归一：去首尾空白、压缩连续空白、转小写。
String normalizeScanItemTitle(String raw) =>
    raw.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

/// 已匹配到采购计划行的带入内容。
@immutable
class PurchaseCapturePlannedPrefill {
  const PurchaseCapturePlannedPrefill({
    required this.shoppingItemId,
    required this.qty,
    this.lineTotalCents,
  });

  final String shoppingItemId;
  final num qty;
  final int? lineTotalCents;
}

/// 带入采购核对页前的解析结果：哪些行命中计划商品、哪些成为临时加购。
@immutable
class PurchaseCapturePrefill {
  const PurchaseCapturePrefill({
    required this.paidCents,
    required this.planned,
    required this.extras,
    this.merchant = '',
    this.occurredAt = '',
  });

  final int paidCents;
  final List<PurchaseCapturePlannedPrefill> planned;
  final List<ScanReceiptLineDraft> extras;
  final String merchant;
  final String occurredAt;

  int get matchedCount => planned.length;
  int get extraCount => extras.length;
}

/// 将扫描草稿映射到一份采购计划的「可编辑行」：
///  * 名称归一后与计划商品标题相同的行 → 填该计划行的实买数量与行金额；
///  * 同名多行合并（数量相加、金额相加）；
///  * 其余行 → 作为临时加购预填；
///  * 只带 merchant / occurredAt 文本提示与 paidCents，不带其它字段。
PurchaseCapturePrefill resolvePurchaseCapturePrefill(
  ShoppingRun run,
  ScanReceiptDraft draft,
) {
  final plannedByTitle = <String, RunItem>{};
  for (final item in run.plannedItems) {
    final key = normalizeScanItemTitle(item.title);
    if (key.isEmpty) continue;
    plannedByTitle.putIfAbsent(key, () => item);
  }
  final plannedAcc = <String, PurchaseCapturePlannedPrefill>{};
  final extras = <ScanReceiptLineDraft>[];
  for (final line in draft.lines) {
    final key = normalizeScanItemTitle(line.name);
    final target = plannedByTitle[key];
    if (target == null) {
      extras.add(line);
      continue;
    }
    final sid = (target.shoppingItemId ?? '').trim();
    if (sid.isEmpty) {
      extras.add(line);
      continue;
    }
    final qty = parseQuantity(line.qty, fallback: 0);
    if (qty <= 0) {
      extras.add(line);
      continue;
    }
    final prev = plannedAcc[sid];
    final amount = line.lineTotalCents;
    final int? newAmount = prev == null
        ? amount
        : (prev.lineTotalCents == null && amount == null
              ? null
              : (prev.lineTotalCents ?? 0) + (amount ?? 0));
    plannedAcc[sid] = PurchaseCapturePlannedPrefill(
      shoppingItemId: sid,
      qty: (prev?.qty ?? 0) + qty,
      lineTotalCents: newAmount,
    );
  }
  return PurchaseCapturePrefill(
    paidCents: draft.paidCents,
    planned: plannedAcc.values.toList(growable: false),
    extras: extras,
    merchant: draft.merchant,
    occurredAt: draft.occurredAt,
  );
}
