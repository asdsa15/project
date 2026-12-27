// 采购清单共享授权（仅 owner）的轻量 API 封装。
//
// 独立于 PurchaseFlowRepository：共享授权只做「owner 显式授予 / 撤销」，
// 不影响小票预览、提交、匹配等核心链路。所有请求仍走 AppState.client.requestJson，
// 由现有鉴权/超时/错误归一化处理；服务端契约见 server/src/lib/purchase-flow.ts：
//   GET    /api/purchase-flow/shopping-runs/:run_id/shares
//   POST   /api/purchase-flow/shopping-runs/:run_id/shares
//   POST   /api/purchase-flow/shopping-runs/:run_id/shares/revoke
//   DELETE /api/purchase-flow/shopping-runs/:run_id/shares（等价 revoke）

import '../../services/app_state.dart';
import 'purchase_flow_models.dart' show asString;
import 'purchase_flow_repository.dart' show PurchaseFlowFailure;

const String _kBase = '/api/purchase-flow';

/// 一条共享授权记录（服务端按当前实例/成员状态实时计算 active）。
class PurchaseRunShare {
  const PurchaseRunShare({
    required this.shareId,
    required this.runId,
    required this.scope,
    this.viewerId,
    required this.status,
    required this.active,
    this.grantedBy,
    this.grantedAt,
    this.expiresAt,
    this.revokedAt,
  });

  /// 服务端 share_id；撤销时优先用它精确定位。
  final String shareId;

  /// 所属购物计划 run_id。
  final String runId;

  /// `family`（全家可见）或 `member`（指定成员可见）。
  final String scope;

  /// scope=member 时的被授权成员 id；family 为 null。
  final String? viewerId;

  /// `active` / `revoked` / `expired`（服务端原始值，缺省 active）。
  final String status;

  /// 服务端实时判定的「现在是否仍生效」。
  final bool active;

  final String? grantedBy;
  final String? grantedAt;
  final String? expiresAt;
  final String? revokedAt;

  bool get isFamily => scope == 'family';
  bool get isMember => scope == 'member';

  factory PurchaseRunShare.fromJson(Map<String, dynamic> json) {
    final scope = asString(json['scope']).trim();
    final status = asString(json['status']).trim();
    final activeRaw = json['active'];
    return PurchaseRunShare(
      shareId: asString(json['share_id']).trim(),
      runId: asString(json['run_id']).trim(),
      scope: scope.isEmpty ? 'family' : scope,
      viewerId: _optString(json['viewer_id']),
      status: status.isEmpty ? 'active' : status,
      active: activeRaw is bool ? activeRaw : (status.isEmpty || status == 'active'),
      grantedBy: _optString(json['granted_by']),
      grantedAt: _optString(json['granted_at']),
      expiresAt: _optString(json['expires_at']),
      revokedAt: _optString(json['revoked_at']),
    );
  }

  static String? _optString(Object? v) {
    if (v == null) return null;
    final s = v.toString().trim();
    return s.isEmpty ? null : s;
  }
}

/// 共享授权操作的结果：授权列表 + 本次撤销条数（仅 revoke 有）。
class PurchaseRunShareResult {
  const PurchaseRunShareResult({
    required this.runId,
    required this.shares,
    this.revokedCount = 0,
  });

  final String runId;
  final List<PurchaseRunShare> shares;
  final int revokedCount;

  List<PurchaseRunShare> get activeShares =>
      shares.where((s) => s.active).toList(growable: false);

  factory PurchaseRunShareResult.fromJson(Map<String, dynamic> json) {
    final raw = json['shares'];
    final list = <PurchaseRunShare>[];
    if (raw is List) {
      for (final e in raw) {
        if (e is Map) {
          list.add(
            PurchaseRunShare.fromJson(Map<String, dynamic>.from(e)),
          );
        }
      }
    }
    final count = json['revoked_count'];
    return PurchaseRunShareResult(
      runId: asString(json['run_id']).trim(),
      shares: list,
      revokedCount: count is num ? count.toInt() : 0,
    );
  }
}

/// 共享授权 API。不会自动授予：只有页面上的显式点击才会调用 POST/revoke。
class PurchaseRunShareApi {
  const PurchaseRunShareApi(this.state);

  final AppState state;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    try {
      return await state.client.requestJson(method, path, body: body);
    } catch (e) {
      throw PurchaseFlowFailure.from(e);
    }
  }

  String _enc(String id) => Uri.encodeComponent(id.trim());

  /// 读取当前有效/历史授权（仅 owner；只读，不改变服务端状态）。
  Future<PurchaseRunShareResult> listShares(String runId) async {
    final data = await _request('GET', '$_kBase/shopping-runs/${_enc(runId)}/shares');
    return PurchaseRunShareResult.fromJson(data);
  }

  /// 显式共享给全家（scope=family）。可在家庭视图读到脱敏结果。
  Future<PurchaseRunShareResult> shareWithFamily(
    String runId, {
    String? expiresAt,
  }) async {
    final data = await _request(
      'POST',
      '$_kBase/shopping-runs/${_enc(runId)}/shares',
      body: <String, dynamic>{
        'scope': 'family',
        'expires_at': ?expiresAt,
      },
    );
    return PurchaseRunShareResult.fromJson(data);
  }

  /// 显式共享给指定成员（scope=member，viewer_id 逐个授权）。
  ///
  /// 服务端对重复授权做幂等 upsert；[viewerIds] 为空时不发请求。
  Future<PurchaseRunShareResult> shareWithMembers(
    String runId,
    List<String> viewerIds, {
    String? expiresAt,
  }) async {
    final ids = viewerIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (ids.isEmpty) {
      return listShares(runId);
    }
    PurchaseRunShareResult? last;
    for (final vid in ids) {
      final data = await _request(
        'POST',
        '$_kBase/shopping-runs/${_enc(runId)}/shares',
        body: <String, dynamic>{
          'scope': 'member',
          'viewer_id': vid,
          'expires_at': ?expiresAt,
        },
      );
      last = PurchaseRunShareResult.fromJson(data);
    }
    return last!;
  }

  /// 撤销：按 [shareId] 精确撤销，或 [all] 撤销全部；两者都不传时撤销全部。
  Future<PurchaseRunShareResult> revokeShares(
    String runId, {
    String? shareId,
    bool all = false,
  }) async {
    final id = shareId?.trim() ?? '';
    final data = await _request(
      'POST',
      '$_kBase/shopping-runs/${_enc(runId)}/shares/revoke',
      body: <String, dynamic>{
        if (id.isNotEmpty) 'share_id': id,
        if (all || id.isEmpty) 'all': true,
      },
    );
    return PurchaseRunShareResult.fromJson(data);
  }
}
