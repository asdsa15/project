// 家庭代取状态卡 API 封装。
//
// 所有请求都走 AppState.client.requestJson，不引入新的网络库。
// 创建/预览请求体只含：package_id、pickup_by、可选 note；
// 绝不提交或读取取件码、完整单号、手机号等凭证字段。

import '../../services/app_state.dart';
import 'pickup_cards_models.dart';

class PickupCardsApi {
  const PickupCardsApi(this.state);

  final AppState state;

  Future<List<PickupCard>> fetchCards(PickupCardFilter filter) async {
    final json = await state.client.requestJson(
      'GET',
      '/api/pickup-cards?role=${filter.role}&limit=100',
    );
    final raw = json['cards'];
    if (raw is! List) return const <PickupCard>[];
    return raw
        .whereType<Map>()
        .map((item) => PickupCard.fromJson(pickupMap(item)))
        .toList(growable: false);
  }

  Future<PickupPreview> preview({
    required String packageId,
    required DateTime pickupBy,
    String? note,
  }) async {
    final json = await state.client.requestJson(
      'POST',
      '/api/pickup-cards/preview',
      body: _sharedBody(packageId: packageId, pickupBy: pickupBy, note: note),
    );
    return PickupPreview.fromJson(json);
  }

  Future<PickupCard> create({
    required String packageId,
    required DateTime pickupBy,
    String? note,
  }) async {
    final json = await state.client.requestJson(
      'POST',
      '/api/pickup-cards',
      body: _sharedBody(packageId: packageId, pickupBy: pickupBy, note: note),
    );
    return PickupCard.fromJson(pickupMap(json['card']));
  }

  Future<PickupCardDetail> fetchDetail(String cardId) async {
    final json = await state.client.requestJson(
      'GET',
      '/api/pickup-cards/${Uri.encodeComponent(cardId)}',
    );
    return PickupCardDetail.fromJson(json);
  }

  Future<PickupCardActionResult> act(
    String cardId,
    PickupCardAction action,
    int expectedVersion,
  ) async {
    final json = await state.client.requestJson(
      'POST',
      '/api/pickup-cards/${Uri.encodeComponent(cardId)}/${action.segment}',
      body: <String, dynamic>{'expected_version': expectedVersion},
    );
    return PickupCardActionResult.fromJson(json);
  }

  /// 共享卡只接收包裹引用、截止时间和安全备注；不发送标题/驿站覆盖值，更不发送凭证。
  Map<String, dynamic> _sharedBody({
    required String packageId,
    required DateTime pickupBy,
    String? note,
  }) {
    final body = <String, dynamic>{
      'package_id': packageId,
      'pickup_by': pickupBy.toUtc().toIso8601String(),
    };
    final trimmed = note?.trim() ?? '';
    if (trimmed.isNotEmpty) body['note'] = trimmed;
    return body;
  }
}
