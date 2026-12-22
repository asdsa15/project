// v1.7 P1.1 同行确认（trip-participants）行为测试：真实 AppState + Outbox（不 mock 存储层）。
//   纯逻辑：offered 不算同行；owner 退出同行（declined）后行程保留、仍计入本人城市，但不再算「一起去过」。
//   真实写入：离线排队 → 联网补发；服务端 4xx 回滚并保留 failed；409 以服务端行刷新为准；DELETE 404 视为成功。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/trip_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TripApi extends LifeOsApiClient {
  _TripApi() : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final Map<String, Map<String, Map<String, dynamic>>> store = {};
  final List<(String, Map<String, dynamic>)> upserts = [];
  final List<(String, String)> deletes = [];
  Future<Map<String, dynamic>> Function(String resource, Map<String, dynamic> row)? onUpsert;
  Future<Map<String, dynamic>> Function(String resource, String id)? onDelete;

  static String keyOf(String resource, Map<String, dynamic> row) {
    if (resource == 'trip-participants') return '${row['trip_id']}|${row['member_id']}';
    return (row['id'] ?? '').toString();
  }

  @override
  Future<Map<String, dynamic>> upsertResource(String resource, Map<String, dynamic> row) async {
    upserts.add((resource, Map<String, dynamic>.from(row)));
    if (onUpsert != null) return onUpsert!(resource, row);
    final id = keyOf(resource, row);
    final stored = <String, dynamic>{
      ...(store[resource]?[id] ?? const <String, dynamic>{}),
      ...row,
      'id': id,
    };
    (store[resource] ??= <String, Map<String, dynamic>>{})[id] = stored;
    return <String, dynamic>{'ok': true, 'row': stored};
  }

  @override
  Future<Map<String, dynamic>> deleteResource(String resource, String id) async {
    deletes.add((resource, id));
    if (onDelete != null) return onDelete!(resource, id);
    store[resource]?.remove(id);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<List<Map<String, dynamic>>> listResource(
    String resource, {
    int pageSize = 2000,
    String? cursor,
  }) async {
    return [
      for (final r in (store[resource] ?? const <String, Map<String, dynamic>>{}).values)
        Map<String, dynamic>.from(r),
    ];
  }
}

// 真实 AppState：持有假客户端，仅屏蔽写后的单资源同步（避免用空列表覆盖本地内存行）。
class _RealState extends AppState {
  _RealState(this._api, {List<Map<String, dynamic>> participantsInit = const [], bool online = true}) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = online ? 'test-key' : '';
    tripParticipants = participantsInit.map(Map<String, dynamic>.from).toList();
    currentMember = <String, dynamic>{'id': 'yi', 'name': '乙'};
  }

  final _TripApi _api;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<void> syncAll() async {}

  Map<String, dynamic>? row(String tripId, String memberId) {
    for (final r in tripParticipants) {
      if (r['trip_id'] == tripId && r['member_id'] == memberId) return r;
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('纯逻辑：owner 退出同行后行程仍保留并计入本人城市，但不再算「一起去过」', () {
    final c1 = <String, dynamic>{
      'id': 'c1',
      'owner_id': 'jia',
      'visibility': 'family',
      'city_name': '乐山',
      'province': '四川',
      'start_date': '2023-10-01',
      'end_date': '2023-10-02',
      'companion_ids_json': '["yi"]',
    };
    final members = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'jia', 'name': '甲'},
      <String, dynamic>{'id': 'yi', 'name': '乙'},
    ];
    final confirmed = <Map<String, dynamic>>[
      <String, dynamic>{'trip_id': 'c1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
    ];
    TripScopeResult derive(List<Map<String, dynamic>> parts, {String view = kTripScopeAll}) {
      return deriveTripScope(TripScopeFilter(
        trips: <Map<String, dynamic>>[c1],
        participants: parts,
        members: members,
        currentMemberId: 'jia',
        view: view,
        today: DateTime(2026, 1, 1),
      ));
    }

    final before = derive(confirmed);
    expect(before.togetherCount, 1);
    expect(before.sharedCityNames, <String>['乐山']);

    final after = derive(<Map<String, dynamic>>[
      ...confirmed,
      <String, dynamic>{'trip_id': 'c1', 'member_id': 'jia', 'status': 'declined', 'hidden': 0},
    ]);
    expect(after.trips.map((t) => t['id']), <String>['c1'], reason: '行程仍保留在全家/我的视野');
    expect(after.participationByTrip['c1']!.includes('jia'), isTrue, reason: 'owner 仍计入本人城市');
    expect(after.cityKeys, <String>{'四川|乐山'});
    expect(after.togetherCount, 0, reason: 'owner 退出同行后不再算一起');
    expect(after.participantStatusOf('c1', 'jia'), kTripParticipantDeclined,
        reason: '卡片据此提示「重新加入同行」');

    final mine = derive(
      <Map<String, dynamic>>[
        ...confirmed,
        <String, dynamic>{'trip_id': 'c1', 'member_id': 'jia', 'status': 'declined', 'hidden': 0},
      ],
      view: kTripScopeMine,
    );
    expect(mine.trips.map((t) => t['id']), <String>['c1']);
    expect(mine.cityCount, 1);
    expect(mine.togetherCount, 0);
  });

  test('真实 AppState：离线确认参加 → 本地立即生效并排队；联网 flush 送达后出队；隐藏只改 hidden', () async {
    final api = _TripApi();
    final state = _RealState(api, online: false);
    addTearDown(state.dispose);

    final res = await state.respondToTripInvitation('c1', accept: true);
    expect(res.queued, isTrue);
    expect(res.ok, isFalse);
    expect(res.message, contains('已保存在本机'));
    expect(state.row('c1', 'yi')?['status'], 'confirmed', reason: '乐观更新：本地立即生效');
    expect(
      state.outbox.entries.where((e) => e.resource == 'trip-participants' && e.id == 'c1|yi' && e.isPending),
      hasLength(1),
    );
    expect(api.upserts, isEmpty, reason: '离线不发请求');

    state.apiKey = 'test-key';
    await state.flushOutbox(includeFailed: false);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(api.upserts, hasLength(1));
    expect(api.upserts.single.$1, 'trip-participants');
    expect(api.upserts.single.$2['trip_id'], 'c1');
    expect(api.upserts.single.$2['member_id'], 'yi');
    expect(api.upserts.single.$2['status'], 'confirmed');
    expect(api.upserts.single.$2['hidden'], 0);
    expect(state.outbox.entries.where((e) => e.resource == 'trip-participants'), isEmpty, reason: '送达后出队');
    expect(state.row('c1', 'yi')?['status'], 'confirmed');

    final hid = await state.setTripCompanionHidden('c1', true);
    expect(hid.ok, isTrue);
    expect(api.upserts.last.$2['hidden'], 1);
    expect(api.upserts.last.$2['member_id'], 'yi');
    expect(state.row('c1', 'yi')?['hidden'], 1);
    expect(state.row('c1', 'yi')?['status'], 'confirmed', reason: '隐藏名字不改变确认状态');
  });

  test('真实 AppState：服务端 4xx 拒绝 → 回滚本地乐观值并保留 failed 队列，结果可提示', () async {
    final api = _TripApi();
    api.onUpsert = (resource, row) async => throw ApiException(400, 'invalid', code: 'invalid');
    final state = _RealState(api, participantsInit: <Map<String, dynamic>>[
      <String, dynamic>{'trip_id': 'c1', 'member_id': 'yi', 'status': 'offered', 'hidden': 0},
    ]);
    addTearDown(state.dispose);

    final res = await state.respondToTripInvitation('c1', accept: true);
    expect(res.rolledBack, isTrue);
    expect(res.ok, isFalse);
    expect(res.message, contains('已恢复原状态'));
    expect(state.row('c1', 'yi')?['status'], 'offered', reason: '回滚到操作前的 offered');
    final failed = state.outbox.entries
        .where((e) => e.resource == 'trip-participants' && e.id == 'c1|yi')
        .toList();
    expect(failed, hasLength(1));
    expect(failed.single.isFailed, isTrue);
    expect(failed.single.lastError ?? '', contains('400'));
  });

  test('真实 AppState：409 冲突 → 以服务端行刷新本地（对方最新状态为准），出队并提示', () async {
    final api = _TripApi();
    final serverRow = <String, dynamic>{
      'trip_id': 'c1',
      'member_id': 'yi',
      'status': 'declined',
      'hidden': 0,
      'updated_by': 'jia',
    };
    api.store['trip-participants'] = <String, Map<String, dynamic>>{
      'c1|yi': Map<String, dynamic>.from(serverRow),
    };
    api.onUpsert = (resource, row) async =>
        throw ApiException(409, '同行状态已被更新', code: 'version_conflict', row: Map<String, dynamic>.from(serverRow));
    final state = _RealState(api, participantsInit: <Map<String, dynamic>>[
      <String, dynamic>{'trip_id': 'c1', 'member_id': 'yi', 'status': 'offered', 'hidden': 0},
    ]);
    addTearDown(state.dispose);

    final res = await state.respondToTripInvitation('c1', accept: true);
    expect(res.conflicted, isTrue);
    expect(res.ok, isFalse);
    expect(res.rolledBack, isFalse);
    expect(res.message, contains('已被其他人更新'));
    expect(state.row('c1', 'yi')?['status'], 'declined', reason: '以服务端 409 携带的 row 为准');
    expect(state.row('c1', 'yi')?['updated_by'], 'jia');
    expect(state.outbox.entries.where((e) => e.resource == 'trip-participants'), isEmpty,
        reason: '冲突已解决：出队');
  });

  test('真实 AppState：同行人退出 = 删除自己的参与者行；DELETE 404（已不在）视为成功', () async {
    final api = _TripApi();
    api.onDelete = (resource, id) async => throw ApiException(404, 'not_found', code: 'not_found');
    final state = _RealState(api, participantsInit: <Map<String, dynamic>>[
      <String, dynamic>{'trip_id': 'c1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
    ]);
    addTearDown(state.dispose);

    final res = await state.leaveTripCompanionship('c1');
    expect(res.ok, isTrue);
    expect(res.message, isNotEmpty);
    expect(state.row('c1', 'yi'), isNull, reason: '本地行已移除');
    expect(api.deletes, contains(('trip-participants', 'c1|yi')));
    expect(state.outbox.entries.where((e) => e.resource == 'trip-participants'), isEmpty);
  });
}
