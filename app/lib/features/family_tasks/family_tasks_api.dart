// LifeOS 2.6.x · C 批「家庭任务与车辆交接」API 封装。
//
// 只调用 `/api/family-tasks/*` 与既有的私有 `vehicles` 资源；所有写操作都携带
// `expected_version`，由服务端做乐观并发校验。错误统一转成可直接展示的中文文案。

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import 'family_tasks_models.dart';

class FamilyTasksApi {
  FamilyTasksApi(this.state);

  final AppState state;

  Future<Map<String, dynamic>> _get(String path, [Map<String, String>? query]) {
    final target = (query == null || query.isEmpty)
        ? path
        : Uri(path: path, queryParameters: query).toString();
    return state.client.requestJson('GET', target);
  }

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) {
    return state.client.requestJson('POST', path, body: body);
  }

  String get _myId => _str(state.currentMember?['id']);

  // ---- 家务轮值与换班 ----------------------------------------------------

  /// 读取 [from, to] 日期区间内的轮值；服务端跨度上限 62 天。
  Future<List<FtOccurrence>> fetchChores({required String from, required String to}) async {
    final json = await _get('/api/family-tasks/chores', <String, String>{'from': from, 'to': to});
    final raw = json['occurrences'];
    if (raw is! List) return const <FtOccurrence>[];
    return raw
        .whereType<Map>()
        .map((e) => FtOccurrence.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  Future<List<FtSwap>> fetchSwaps() async {
    final json = await _get('/api/family-tasks/chores/swaps');
    final raw = json['swaps'];
    if (raw is! List) return const <FtSwap>[];
    return raw
        .whereType<Map>()
        .map((e) => FtSwap.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> proposeSwap({required String choreId, required Map<String, dynamic> body}) {
    return _post('/api/family-tasks/chores/${Uri.encodeComponent(choreId)}/swaps', body);
  }

  /// [action] 为 accept / decline / withdraw。
  Future<Map<String, dynamic>> respondSwap({
    required String swapId,
    required String action,
    required int expectedVersion,
  }) {
    return _post('/api/family-tasks/chores/swaps/${Uri.encodeComponent(swapId)}/$action', <String, dynamic>{
      'expected_version': expectedVersion,
    });
  }

  // ---- 车辆共享任务 ------------------------------------------------------

  Future<List<FtErrand>> fetchErrands({String? status}) async {
    final json = await _get(
      '/api/family-tasks/vehicle-errands',
      status == null ? null : <String, String>{'status': status},
    );
    final raw = json['errands'];
    if (raw is! List) return const <FtErrand>[];
    return raw
        .whereType<Map>()
        .map((e) => FtErrand.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  /// 车主自己的车辆（AppState 没有车辆缓存，走现有私有资源接口）。
  Future<List<FtVehicle>> fetchOwnedVehicles() async {
    final rows = await state.client.listResource('vehicles');
    return FtVehicle.listFromRows(rows, myId: _myId);
  }

  /// 车主可分享的条目；非车主会得到 404（服务端不暴露车辆存在性）。
  Future<List<FtErrandItem>> fetchErrandItems(String vehicleId) async {
    final json = await _get('/api/family-tasks/vehicles/${Uri.encodeComponent(vehicleId)}/errand-items');
    final raw = json['items'];
    if (raw is! List) return const <FtErrandItem>[];
    return raw
        .whereType<Map>()
        .map((e) => FtErrandItem.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> createErrand(Map<String, dynamic> body) {
    return _post('/api/family-tasks/vehicle-errands', body);
  }

  Future<Map<String, dynamic>> acceptErrand(String id, int expectedVersion) {
    return _post('/api/family-tasks/vehicle-errands/${Uri.encodeComponent(id)}/accept', <String, dynamic>{
      'expected_version': expectedVersion,
    });
  }

  Future<Map<String, dynamic>> completeErrand(String id, Map<String, dynamic> body) {
    return _post('/api/family-tasks/vehicle-errands/${Uri.encodeComponent(id)}/complete', body);
  }

  Future<Map<String, dynamic>> cancelErrand(String id, int expectedVersion) {
    return _post('/api/family-tasks/vehicle-errands/${Uri.encodeComponent(id)}/cancel', <String, dynamic>{
      'expected_version': expectedVersion,
    });
  }
}

String _str(Object? v) => v == null ? '' : v.toString();

/// 是否属于并发/状态冲突（版本过期、已被处理、已超时等）→ 调用方应刷新数据。
bool isTaskConflict(Object error) => error is ApiException && error.statusCode == 409;

/// 把 API 错误转成给用户看的一句话。
String describeTaskError(Object error) {
  if (error is ApiException) {
    final message = error.message.trim();
    if (message.isNotEmpty) return message;
    switch (error.statusCode) {
      case 400:
        return '提交的内容不完整或格式不正确';
      case 401:
        return '登录已失效，请重新登录';
      case 403:
        return '没有权限执行此操作';
      case 404:
        return '内容不存在或已被移除';
      case 409:
        return '内容已被其他人更新，请刷新后重试';
      case 429:
        return '操作太频繁，请稍后再试';
      default:
        return error.statusCode >= 500 ? '服务暂时不可用，请稍后重试' : '请求失败（${error.statusCode}）';
    }
  }
  final text = error.toString().replaceFirst('Exception: ', '').trim();
  if (text.isEmpty) return '网络异常，请稍后重试';
  return text;
}
