// E2 行前清单与旅后整理：客户端 API 封装与展示辅助。
//
// 仅通过 [AppState.client] 的 `requestJson` 访问 `/api/trip-prep`，
// 不依赖任何新的网络库，也不改动全局 AppState。
import '../../services/api_client.dart';
import '../../services/app_state.dart';

Map<String, dynamic> asMap(Object? value) {
  if (value is Map) return Map<String, dynamic>.from(value);
  return <String, dynamic>{};
}

List<Map<String, dynamic>> asMapList(Object? value) {
  if (value is! List) return const <Map<String, dynamic>>[];
  return value
      .whereType<Map>()
      .map((e) => Map<String, dynamic>.from(e))
      .toList(growable: false);
}

String asText(Object? value, [String fallback = '']) {
  if (value == null) return fallback;
  final text = value.toString().trim();
  return text.isEmpty ? fallback : text;
}

String? asTextOrNull(Object? value) {
  final text = asText(value);
  return text.isEmpty ? null : text;
}

int asInt(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is num) return value.round();
  return int.tryParse(asText(value)) ?? fallback;
}

double asDouble(Object? value, [double fallback = 0]) {
  if (value is num) return value.toDouble();
  return double.tryParse(asText(value)) ?? fallback;
}

bool asBool(Object? value, [bool fallback = false]) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  final text = asText(value).toLowerCase();
  if (text == 'true' || text == '1') return true;
  if (text == 'false' || text == '0') return false;
  return fallback;
}

String _two(int value) => value.toString().padLeft(2, '0');

/// 本地日期 → YYYY-MM-DD。
String isoDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${_two(date.month)}-${_two(date.day)}';

String localTodayIso() => isoDate(DateTime.now());

String? addDaysIso(String base, int days) {
  final parsed = DateTime.tryParse(base);
  if (parsed == null) return null;
  return isoDate(DateTime(parsed.year, parsed.month, parsed.day + days));
}

String formatTripDate(Object? raw) {
  final text = asText(raw);
  if (text.isEmpty) return '—';
  return text.length >= 10 ? text.substring(0, 10) : text;
}

String formatTripDateTime(Object? raw) {
  final text = asText(raw);
  if (text.isEmpty) return '—';
  final parsed = DateTime.tryParse(text)?.toLocal();
  if (parsed == null) return formatTripDate(text);
  return '${parsed.year}-${_two(parsed.month)}-${_two(parsed.day)} ${_two(parsed.hour)}:${_two(parsed.minute)}';
}

const List<String> _weekdaysZh = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

String formatTripDateWeek(Object? raw) {
  final date = formatTripDate(raw);
  final parsed = DateTime.tryParse(date);
  if (parsed == null) return date;
  return '$date ${_weekdaysZh[parsed.weekday - 1]}';
}

String formatTripMoney(Object? raw) {
  final amount = raw is num ? raw.toDouble() : double.tryParse(asText(raw));
  if (amount == null) return '¥—';
  return '¥${amount.toStringAsFixed(2)}';
}

String templateLabel(Object? key) {
  switch (asText(key)) {
    case 'general':
      return '通用出行';
    case 'business':
      return '商务出差';
    case 'family':
      return '家庭出游';
    default:
      return asText(key, '通用出行');
  }
}

String visibilityLabel(Object? visibility) =>
    asText(visibility) == 'family' ? '家庭共享' : '仅自己';

String tripPlaceLabel(Map<String, dynamic> trip) {
  final parts = <String>[];
  for (final raw in <Object?>[
    trip['city_name'],
    trip['province'],
    trip['country'],
  ]) {
    final part = asText(raw);
    if (part.isNotEmpty && !parts.contains(part)) parts.add(part);
  }
  return parts.isEmpty ? '未命名行程' : parts.join(' · ');
}

String tripTitleLabel(Map<String, dynamic> trip) =>
    asText(trip['city_name'], '行程准备');

String tripVisibilityFromDetail(Map<String, dynamic> detail) {
  if (asText(detail['role']) == 'participant') return 'family';
  return asText(asMap(detail['trip'])['visibility'], 'self');
}

/// 把接口/网络异常转成用户可读提示。
String describeTripPrepError(Object error) {
  if (error is ApiException) {
    switch (error.code) {
      case 'task_dropped':
        return '该准备事项已丢弃，不能再勾选。';
      case 'invalid_candidate':
        return '该候选已失效或不属于当前行程，请刷新后重试。';
      case 'transaction_linked_elsewhere':
        return '该消费已关联其它行程，本次未做修改。';
      case 'invalid_keep_ids':
        return '保留列表里含有不属于本行程的事项，请刷新后重试。';
      case 'unauthorized':
        return '登录状态已失效，请重新登录后再试。';
      case 'trip_deleted':
        return '这个预置行程已被删除，无法重新导入。';
    }
    if (error.statusCode == 403) return '仅行程创建者可以执行该操作。';
    if (error.statusCode == 404) return '行程不存在，或你没有查看权限。';
    final message = error.message.trim();
    return message.isNotEmpty ? message : '请求失败，请稍后重试。';
  }
  return '网络异常，请检查连接后重试。';
}

/// `/api/trip-prep` 的类型化入口。
class TripPrepApi {
  TripPrepApi(this.state);

  final AppState state;

  static const String _base = '/api/trip-prep';

  String _trip(String tripId) => '$_base/${Uri.encodeComponent(tripId)}';

  Future<Map<String, dynamic>> listTrips() async {
    final res = await state.client.requestJson('GET', _base);
    return <String, dynamic>{...res, 'trips': asMapList(res['trips'])};
  }

  Future<Map<String, dynamic>> previewImport(Map<String, dynamic> payload) =>
      state.client.requestJson('POST', '$_base/preview', body: payload);

  Future<Map<String, dynamic>> createTrip(Map<String, dynamic> payload) =>
      state.client.requestJson('POST', _base, body: payload);

  Future<Map<String, dynamic>> getDetail(String tripId) =>
      state.client.requestJson('GET', _trip(tripId));

  Future<Map<String, dynamic>> toggleTask(
    String tripId,
    String taskId, {
    required bool completed,
  }) => state.client.requestJson(
    'POST',
    '${_trip(tripId)}/checklist/${Uri.encodeComponent(taskId)}/toggle',
    body: <String, dynamic>{'completed': completed},
  );

  Future<Map<String, dynamic>> reschedulePreview(
    String tripId, {
    required String departureDate,
    String? returnDate,
  }) => state.client.requestJson(
    'POST',
    '${_trip(tripId)}/reschedule/preview',
    body: <String, dynamic>{
      'departure_date': departureDate,
      if (returnDate != null && returnDate.isNotEmpty)
        'return_date': returnDate,
    },
  );

  Future<Map<String, dynamic>> rescheduleApply(
    String tripId, {
    required String departureDate,
    String? returnDate,
    int? expectedVersion,
  }) => state.client.requestJson(
    'POST',
    '${_trip(tripId)}/reschedule/apply',
    body: <String, dynamic>{
      'departure_date': departureDate,
      if (returnDate != null && returnDate.isNotEmpty)
        'return_date': returnDate,
      // T13：确认时复查版本；旧调用不传时服务端按原行为处理（兼容）。
      'expected_version': ?expectedVersion,
    },
  );

  Future<Map<String, dynamic>> cancelPreview(String tripId) =>
      state.client.requestJson('POST', '${_trip(tripId)}/cancel/preview');

  Future<Map<String, dynamic>> cancelApply(
    String tripId,
    List<String> keepTaskIds,
  ) => state.client.requestJson(
    'POST',
    '${_trip(tripId)}/cancel/apply',
    body: <String, dynamic>{'keep_task_ids': keepTaskIds},
  );

  Future<Map<String, dynamic>> candidates(String tripId) async {
    final res = await state.client.requestJson(
      'GET',
      '${_trip(tripId)}/post-trip/candidates',
    );
    return <String, dynamic>{
      ...res,
      'photos': asMapList(res['photos']),
      'transactions': asMapList(res['transactions']),
      'selected': asMap(res['selected']),
      'counts': asMap(res['counts']),
      'window': asMap(res['window']),
    };
  }

  Future<Map<String, dynamic>> selectCandidates(
    String tripId,
    List<String> candidateIds,
  ) => state.client.requestJson(
    'POST',
    '${_trip(tripId)}/post-trip/select',
    body: <String, dynamic>{'candidate_ids': candidateIds},
  );

  Future<Map<String, dynamic>> unselectCandidates(
    String tripId,
    List<String> candidateIds,
  ) => state.client.requestJson(
    'POST',
    '${_trip(tripId)}/post-trip/unselect',
    body: <String, dynamic>{'candidate_ids': candidateIds},
  );

  Future<Map<String, dynamic>> familyPreview(String tripId) async {
    final res = await state.client.requestJson(
      'GET',
      '${_trip(tripId)}/family-preview',
    );
    final shared = asMap(res['shared']);
    return <String, dynamic>{
      ...res,
      'participants': asMapList(res['participants']),
      'checklist': asMapList(res['checklist']),
      'shared': <String, dynamic>{
        ...shared,
        'photos': asMapList(shared['photos']),
        'transactions': asMapList(shared['transactions']),
      },
      'privacy': asMap(res['privacy']),
    };
  }
}
