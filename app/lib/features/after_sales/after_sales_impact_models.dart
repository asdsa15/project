// LifeOS 2.7.x · 售后管理「改一处先看影响」：影响预览、逐项处理结果与回执的解析模型。
//
// 约定：
//   - 只解析服务端 GET /api/after-sales/:id/impact 预览与 POST .../impact 的结果；
//     是否可用、默认是否勾选、能否更正一律以服务端返回为准，客户端不自行推算。
//   - 三栏（本次将改 / 保留不动 / 需核对）与选项文案全部来自服务端，客户端只负责展示。

import 'after_sales_models.dart';

Map<String, dynamic> _m(dynamic v) =>
    v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};

List<Map<String, dynamic>> _lm(dynamic v) => v is List
    ? v
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false)
    : const <Map<String, dynamic>>[];

String _s(dynamic v) => v == null ? '' : v.toString();

num _n(dynamic v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v) ?? 0;
  return 0;
}

bool _b(dynamic v) => v == true || v == 1 || v?.toString().toLowerCase() == 'true';

/* -------------------------------------------------------------------------- */
/*                                  三栏行                                    */
/* -------------------------------------------------------------------------- */

/// 影响清单里的一行：key 用于测试与去重，title 是加粗短句，detail 是说明。
class AfterSalesImpactRow {
  final String key;
  final String title;
  final String detail;

  const AfterSalesImpactRow({required this.key, required this.title, required this.detail});

  factory AfterSalesImpactRow.fromJson(Map<String, dynamic> json) => AfterSalesImpactRow(
        key: _s(json['key']),
        title: _s(json['title']),
        detail: _s(json['detail']),
      );
}

/// 三栏：本次将改 / 保留不动 / 需核对。
class AfterSalesImpactSections {
  final List<AfterSalesImpactRow> willChange;
  final List<AfterSalesImpactRow> keep;
  final List<AfterSalesImpactRow> manualCheck;

  const AfterSalesImpactSections({
    required this.willChange,
    required this.keep,
    required this.manualCheck,
  });

  factory AfterSalesImpactSections.fromJson(Map<String, dynamic> json) => AfterSalesImpactSections(
        willChange: _lm(json['will_change']).map(AfterSalesImpactRow.fromJson).toList(growable: false),
        keep: _lm(json['keep']).map(AfterSalesImpactRow.fromJson).toList(growable: false),
        manualCheck: _lm(json['manual_check']).map(AfterSalesImpactRow.fromJson).toList(growable: false),
      );
}

/* -------------------------------------------------------------------------- */
/*                                可选项与预览                                 */
/* -------------------------------------------------------------------------- */

/// 一个默认不勾选的处理选项；available=false 时只用于「需核对」栏说明原因。
class AfterSalesImpactOption {
  final String key;
  final String label;
  final String description;
  final bool available;
  final bool defaultChecked;
  final String? reason;
  final AfterSalesImpactRow? effect;

  /// 提交核对用的服务端快照：库存/待购条目各自的当前状态（原样回传，不修改）。
  final Map<String, dynamic>? snapshot;

  const AfterSalesImpactOption({
    required this.key,
    required this.label,
    required this.description,
    required this.available,
    required this.defaultChecked,
    required this.reason,
    required this.effect,
    required this.snapshot,
  });

  bool get isInventory => key == 'adjust_inventory' || key == 'inventory_correct';
  bool get isShopping => key == 'readd_shopping' || key == 'shopping_correct';

  factory AfterSalesImpactOption.fromJson(Map<String, dynamic> json) {
    final eff = json['effect'];
    final snap = json['snapshot'];
    return AfterSalesImpactOption(
      key: _s(json['key']),
      label: _s(json['label']),
      description: _s(json['description']),
      available: _b(json['available']),
      defaultChecked: _b(json['default_checked']),
      reason: json['reason'] == null ? null : _s(json['reason']),
      effect: eff is Map ? AfterSalesImpactRow.fromJson(_m(eff)) : null,
      snapshot: snap is Map ? Map<String, dynamic>.from(snap) : null,
    );
  }
}

/// 「确认寄回 / 继续处理 / 更正」之前的影响预览。
class AfterSalesImpactPreview {
  /// return（确认寄回或寄回后补处理）或 correct（更正本次新增的库存差额）。
  final String mode;

  /// confirm（尚未寄回）、retry（寄回已成功，只补未完成的库存处理）、correct（更正）。
  final String phase;
  final String caseId;
  final String itemId;
  final String itemName;
  final num itemQuantity;
  final int caseVersion;
  final String itemStatus;
  final AfterSalesImpactSections sections;
  final List<AfterSalesImpactOption> options;

  /// 该条目全部历史回执（含其他入口/更早的寄回）。
  final List<AfterSalesImpactReceipt> receipts;
  final String? message;

  const AfterSalesImpactPreview({
    required this.mode,
    required this.phase,
    required this.caseId,
    required this.itemId,
    required this.itemName,
    required this.itemQuantity,
    required this.caseVersion,
    required this.itemStatus,
    required this.sections,
    required this.options,
    required this.receipts,
    required this.message,
  });

  bool get isCorrect => mode == 'correct';
  bool get isConfirm => mode == 'return' && phase == 'confirm';
  bool get isRetry => mode == 'return' && phase == 'retry';

  /// 可勾选的选项（按服务端顺序）。
  List<AfterSalesImpactOption> get availableOptions =>
      options.where((o) => o.available).toList(growable: false);

  AfterSalesImpactOption? optionByKey(String key) {
    for (final o in options) {
      if (o.key == key) return o;
    }
    return null;
  }

  factory AfterSalesImpactPreview.fromJson(Map<String, dynamic> json) => AfterSalesImpactPreview(
        mode: _s(json['mode']).isEmpty ? 'return' : _s(json['mode']),
        phase: _s(json['phase']),
        caseId: _s(json['case_id']),
        itemId: _s(json['item_id']),
        itemName: _s(json['item_name']),
        itemQuantity: _n(json['item_quantity']),
        caseVersion: _n(json['case_version']).toInt(),
        itemStatus: _s(json['item_status']),
        sections: AfterSalesImpactSections.fromJson(_m(json['sections'])),
        options: _lm(json['options']).map(AfterSalesImpactOption.fromJson).toList(growable: false),
        receipts: _lm(json['receipts']).map(AfterSalesImpactReceipt.fromJson).toList(growable: false),
        message: json['message'] == null ? null : _s(json['message']),
      );
}

/* -------------------------------------------------------------------------- */
/*                              提交结果与回执展示                              */
/* -------------------------------------------------------------------------- */

/// 一次提交里每个选择的独立结果（独立事务、独立回执）。
class AfterSalesImpactOutcome {
  /// return_shipped / adjust_inventory / readd_shopping / inventory_correct / shopping_correct。
  final String action;

  /// ok（已完成）、skipped（已无需改动，也记了回执）、conflict（需重新确认）。
  final String status;
  final String? detail;
  final String? receiptId;

  const AfterSalesImpactOutcome({
    required this.action,
    required this.status,
    required this.detail,
    required this.receiptId,
  });

  factory AfterSalesImpactOutcome.fromJson(Map<String, dynamic> json) => AfterSalesImpactOutcome(
        action: _s(json['action']),
        status: _s(json['status']),
        detail: json['detail'] == null ? null : _s(json['detail']),
        receiptId: json['receipt_id'] == null ? null : _s(json['receipt_id']),
      );
}

/// POST .../impact 成功时的响应：最新售后单 + 本次选择逐项结果。
class AfterSalesImpactResult {
  final AfterSalesCase caseView;
  final List<AfterSalesImpactOutcome> results;
  final List<AfterSalesImpactReceipt> receipts;
  final bool completed;
  final bool idempotent;

  const AfterSalesImpactResult({
    required this.caseView,
    required this.results,
    required this.receipts,
    required this.completed,
    required this.idempotent,
  });

  bool get hasConflict => results.any((r) => r.status == 'conflict');

  factory AfterSalesImpactResult.fromJson(Map<String, dynamic> json) => AfterSalesImpactResult(
        caseView: AfterSalesCase.fromJson(json),
        results: _lm(json['results']).map(AfterSalesImpactOutcome.fromJson).toList(growable: false),
        receipts: _lm(json['receipts']).map(AfterSalesImpactReceipt.fromJson).toList(growable: false),
        completed: _b(json['completed']),
        idempotent: _b(json['idempotent']),
      );
}

/* -------------------------------------------------------------------------- */
/*                                   文案                                      */
/* -------------------------------------------------------------------------- */

/// 动作的中文名（与列表选项、回执 action 一一对应）。
String impactActionLabel(String action) {
  switch (action) {
    case 'return_shipped':
      return '确认寄回';
    case 'adjust_inventory':
      return '调整库存';
    case 'readd_shopping':
      return '重新待购';
    case 'inventory_correct':
      return '更正库存调整';
    case 'shopping_correct':
      return '更正重新待购';
    default:
      return action;
  }
}

/// 逐项回执状态的展示文案。
String impactOutcomeStatusLabel(String status) {
  switch (status) {
    case 'ok':
      return '已完成';
    case 'skipped':
      return '无需改动';
    case 'conflict':
      return '需重新确认';
    default:
      return status;
  }
}
