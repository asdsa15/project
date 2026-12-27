// LifeOS 2.7.x · 售后管理：服务端 API 封装。
//
// 所有请求都走 AppState.client.requestJson（自动带服务器地址与 API Key，
// 统一把非 2xx 转成 ApiException）。这里不直接拼 HTTP、不引新依赖。

import 'dart:async';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import 'after_sales_impact_models.dart';
import 'after_sales_models.dart';

/// 售后域的 HTTP 调用集合；无本地缓存，每次从服务端取事实。
class AfterSalesRepository {
  AfterSalesRepository(this.state);

  final AppState state;

  static const String _base = '/api/after-sales';

  AppState get _state => state;

  /// 列表 / 汇总。服务端返回 `{items, count, summary}`；
  /// summary 始终是全量（不受 status/resolution 过滤影响）。
  Future<AfterSalesListResult> list({
    String? status,
    String? resolution,
    int limit = 50,
    int offset = 0,
  }) async {
    final query = <String, String>{
      'limit': '$limit',
      'offset': '$offset',
      if (status != null && status.isNotEmpty) 'status': status,
      if (resolution != null && resolution.isNotEmpty) 'resolution': resolution,
    };
    final path = '$_base?${Uri(queryParameters: query).query}';
    final json = await _state.client.requestJson('GET', path);
    return AfterSalesListResult.fromJson(json);
  }

  /// 首页所需的轻汇总：复用列表接口的 summary（limit=1 省流量）。
  Future<AfterSalesSummary> summary() async {
    final res = await list(limit: 1, offset: 0);
    return res.summary;
  }

  Future<AfterSalesCase> detail(String caseId) async {
    final json = await _state.client.requestJson('GET', '$_base/${Uri.encodeComponent(caseId)}');
    return AfterSalesCase.fromJson(_casePayload(json));
  }

  /// 创建售后单。body 结构见 `AfterSalesCreatePage._buildBody`。
  Future<AfterSalesCase> create(Map<String, dynamic> body) async {
    final json = await _state.client.requestJson('POST', _base, body: body);
    return AfterSalesCase.fromJson(_casePayload(json));
  }

  /// 编辑（标题、备注、整单期限、逐项期限/保修期/物流/备注）。
  /// 必须带 expected_version；内容无变化时服务端不升版。
  Future<AfterSalesCase> update(String caseId, Map<String, dynamic> body) async {
    final json = await _state.client.requestJson(
      'PATCH',
      '$_base/${Uri.encodeComponent(caseId)}',
      body: body,
    );
    return AfterSalesCase.fromJson(_casePayload(json));
  }

  /// 登记一笔真实到账退款。body 必须包含：item_id、amount_cents、
  /// expected_version、idempotency_key；可选 txn_id / occurred_at / note。
  Future<AfterSalesRefundResult> recordRefund(String caseId, Map<String, dynamic> body) async {
    final json = await _state.client.requestJson(
      'POST',
      '$_base/${Uri.encodeComponent(caseId)}/refunds',
      body: body,
    );
    final caseJson = json['case'] is Map
        ? Map<String, dynamic>.from(json['case'] as Map)
        : _casePayload(json);
    Map<String, dynamic>? refundJson;
    if (json['refund'] is Map) {
      refundJson = Map<String, dynamic>.from(json['refund'] as Map);
    } else if (json['refund'] is String) {
      final rid = json['refund'] as String;
      for (final r in (json['refunds'] as List? ?? const [])) {
        if (r is Map && r['id']?.toString() == rid) {
          refundJson = Map<String, dynamic>.from(r);
          break;
        }
      }
    }
    return AfterSalesRefundResult(
      caseView: AfterSalesCase.fromJson(caseJson),
      refund: refundJson == null ? null : AfterSalesRefund.fromJson(refundJson),
      idempotent: json['idempotent'] == true ||
          (json['created'] is Map && (json['created'] as Map)['idempotent'] == true),
    );
  }

  /// 记录一条进展事件（已寄回 / 等待退款 / 换货寄出 / 换货收到 / 备注）。
  Future<AfterSalesCase> addEvent(String caseId, Map<String, dynamic> body) async {
    final json = await _state.client.requestJson(
      'POST',
      '$_base/${Uri.encodeComponent(caseId)}/events',
      body: body,
    );
    return AfterSalesCase.fromJson(_casePayload(json));
  }

  /// 「改一处先看影响」只读预览：三栏影响清单 + 默认不勾选的库存处理选项 + 案例最新版本。
  /// mode=return：确认寄回前 / 寄回成功但库存处理未完成时；mode=correct：更正本次新增的库存差额。
  Future<AfterSalesImpactPreview> impactPreview(
    String caseId, {
    required String itemId,
    String mode = 'return',
  }) async {
    final query = Uri(queryParameters: {'item_id': itemId, 'mode': mode}).query;
    final json = await _state.client.requestJson(
      'GET',
      '$_base/${Uri.encodeComponent(caseId)}/impact?$query',
    );
    return AfterSalesImpactPreview.fromJson(json);
  }

  /// 按选择逐项提交影响处理（每个选择独立回执）。冲突（409）由服务端返回最新 caseView、
  /// 最新 preview 与已落地/冲突的逐项结果；成功时返回完整 caseView（含 impact_receipts）。
  Future<AfterSalesImpactResult> submitImpact(String caseId, Map<String, dynamic> body) async {
    final json = await _state.client.requestJson(
      'POST',
      '$_base/${Uri.encodeComponent(caseId)}/impact',
      body: body,
    );
    return AfterSalesImpactResult.fromJson(json);
  }

  /// 把条目关联到资产（assets / asset_documents）；资产 id 可选。
  Future<AfterSalesCase> linkAsset(String caseId, Map<String, dynamic> body) async {
    final json = await _state.client.requestJson(
      'POST',
      '$_base/${Uri.encodeComponent(caseId)}/link-asset',
      body: body,
    );
    return AfterSalesCase.fromJson(_casePayload(json));
  }

  /// 服务端提醒候选（期限临近/逾期、等待退款）。本客户端暂未挂提醒入口，
  /// 预留供首页/通知复用。
  Future<List<AfterSalesReminder>> reminders({String? today, int withinDays = 7}) async {
    final query = <String, String>{
      'within_days': '$withinDays',
      if (today != null && today.isNotEmpty) 'today': today,
    };
    final path = '$_base/reminders?${Uri(queryParameters: query).query}';
    final json = await _state.client.requestJson('GET', path);
    final raw = json['items'];
    if (raw is! List) return const <AfterSalesReminder>[];
    return raw
        .whereType<Map>()
        .map((e) => AfterSalesReminder.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }
}

/// 兼容两种返回形态：直接是 CaseView，或包了一层 `{case: {...}}`。
Map<String, dynamic> _casePayload(Map<String, dynamic> json) {
  final wrapped = json['case'];
  if (wrapped is Map) return Map<String, dynamic>.from(wrapped);
  return json;
}

/* -------------------------------------------------------------------------- */
/*                          ApiException 便捷解析（409 等）                       */
/* -------------------------------------------------------------------------- */

/// 从 ApiException 里取服务端附带的最新 CaseView（`body.latest`）。
/// 其它异常或没有 latest 时返回 null。
Map<String, dynamic>? latestCaseFromError(Object error) {
  if (error is! ApiException) return null;
  final latest = error.body?['latest'];
  if (latest is Map) return Map<String, dynamic>.from(latest);
  return null;
}

/// `latest` 可能是完整 CaseView，也可能只含 `{version, items, status}`；
/// 仅在确实像 CaseView（有 id 或 version 或 items）时解析。
AfterSalesCase? latestAfterSalesCaseFromError(Object error) {
  final map = latestCaseFromError(error);
  if (map == null) return null;
  if (!map.containsKey('id') && !map.containsKey('version') && !map.containsKey('items')) {
    return null;
  }
  try {
    return AfterSalesCase.fromJson(map);
  } catch (_) {
    return null;
  }
}

/// 409 冲突里服务端附带的重新生成的预览（body.preview）；没有则返回 null。
AfterSalesImpactPreview? impactPreviewFromError(Object error) {
  if (error is! ApiException) return null;
  final raw = error.body?['preview'];
  if (raw is! Map) return null;
  try {
    return AfterSalesImpactPreview.fromJson(Map<String, dynamic>.from(raw));
  } catch (_) {
    return null;
  }
}

/// 409 冲突前已逐项落地的结果（body.results）；没有则返回空列表。
List<AfterSalesImpactOutcome> impactOutcomesFromError(Object error) {
  if (error is! ApiException) return const <AfterSalesImpactOutcome>[];
  final raw = error.body?['results'];
  if (raw is! List) return const <AfterSalesImpactOutcome>[];
  return raw
      .whereType<Map>()
      .map((e) => AfterSalesImpactOutcome.fromJson(Map<String, dynamic>.from(e)))
      .toList(growable: false);
}

String afterSalesErrorCode(Object error) {
  if (error is ApiException) return (error.code ?? '').trim();
  return '';
}

/// 把异常翻译成给用户看的中文说明；409 类冲突会明确提示「已载入最新」。
String afterSalesErrorText(Object error) {
  if (error is ApiException) {
    final code = (error.code ?? '').trim();
    switch (code) {
      case 'version_conflict':
        return '记录已被其他操作更新，已载入最新内容，请核对后重试。';
      case 'over_refund':
        return '退款金额超过该条目的待退余额，已刷新最新金额，请调整后再提交。';
      case 'idempotency_conflict':
        return '幂等键已被另一笔内容不同的退款占用，请返回修改后重新发起。';
      case 'not_refundable':
        return '只有「退货退款」条目可以登记退款，换货不会产生退款。';
      case 'refund_transaction_invalid':
        return '所选流水不是本人的「收入 · 退款」流水，请改选或留空。';
      case 'refund_transaction_already_linked':
        return '所选退款流水已关联到另一笔退款，请改选或留空。';
      case 'invalid_transition':
        return '当前状态不允许该操作，已刷新最新状态，请按最新进度继续。';
      case 'after_sales_not_found':
        return '售后单不存在或无权查看。';
      case 'forbidden':
        return '无权操作该售后单（仅创建者本人可管理）。';
      case 'item_not_found':
      case 'unknown_item':
        return '这条商品记录已不存在，已刷新售后单。';
      case 'empty_items':
        return '至少需要一个售后条目。';
      case 'refundable_required':
        return '退货退款条目必须填写可退金额（大于 0）。';
      case 'not_found':
        return '售后单不存在或无权查看。';
      case 'unauthorized':
        return '登录状态已失效，请重新登录后再试。';
    }
    final msg = error.message.trim();
    if (msg.isNotEmpty && !msg.startsWith('HTTP ')) return msg;
    if (code.isNotEmpty) {
      final friendly = _codeText[code];
      if (friendly != null) return friendly;
    }
    return '操作失败（${error.statusCode}），请稍后重试。';
  }
  if (error is TimeoutException) {
    return '请求超时，结果未知；请刷新后确认，不要盲目重复提交。';
  }
  if (error is FormatException) {
    return '服务器返回了无法识别的内容，请稍后重试或升级服务端。';
  }
  return '网络异常或操作失败：$error';
}

/// 影响清单专用：优先展示服务端给出的具体原因（库存变了、已被更正等），再退回通用文案。
String afterSalesImpactErrorText(Object error) {
  if (error is ApiException) {
    final code = (error.code ?? '').trim();
    final msg = error.message.trim();
    switch (code) {
      case 'idempotency_conflict':
        return '这次选择与之前的提交不一致，已刷新影响清单，请核对后重新确认。';
      case 'invalid_options':
        return '当前选择不可提交，请按影响清单重新勾选。';
      case 'already_corrected':
        return '这次库存调整已被更正过，已刷新影响清单。';
      case 'nothing_to_correct':
        return '当时的库存调整已没有可更正的项目。';
      case 'version_conflict':
        return '售后单刚被其他操作更新，已载入最新内容；请核对影响清单后再确认。';
      case 'inventory_conflict':
      case 'shopping_conflict':
      case 'inventory_needs_check':
      case 'shopping_needs_check':
        if (msg.isNotEmpty && !msg.startsWith('HTTP ')) return msg;
        return afterSalesErrorText(error);
    }
  }
  return afterSalesErrorText(error);
}

const Map<String, String> _codeText = <String, String>{
  'bad_request': '提交内容不完整或有误，请检查后重试。',
  'note_required': '请填写备注内容。',
  'item_required': '请选择要更新进度的商品条目。',
  'asset_required': '请选择要关联的资产。',
  'item_not_return': '只有退货退款条目支持此操作。',
  'invalid_amount': '金额不合法，请重新输入。',
  'idempotency_key_required': '缺少幂等键，请重试。',
  'unsupported_item_resolution': '不支持的售后处理方式。',
};
