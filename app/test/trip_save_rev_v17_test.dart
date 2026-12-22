// v1.7 P1.1 行程保存乐观锁：编辑已有行程必须带 rev；409 rev_conflict 先 syncAll 刷新再抛
// TripSaveConflictException；新建不带 rev、不误写空字段；其它错误原样抛出且不触发刷新。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/place_services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SaveApi extends LifeOsApiClient {
  _SaveApi() : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final List<(String, Map<String, dynamic>)> upserts = [];
  Future<Map<String, dynamic>> Function(String resource, Map<String, dynamic> row)? onUpsert;

  @override
  Future<Map<String, dynamic>> upsertResource(String resource, Map<String, dynamic> row) async {
    upserts.add((resource, Map<String, dynamic>.from(row)));
    if (onUpsert != null) return onUpsert!(resource, row);
    return <String, dynamic>{'ok': true, ...row};
  }
}

class _SaveState extends AppState {
  _SaveState(this._api) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
  }

  final _SaveApi _api;
  int syncAllCalls = 0;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<void> syncAll() async {
    syncAllCalls++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('编辑已有行程：载荷带当前 rev（缺省 1）与原照片清单，保存后 syncAll 刷新', () async {
    final api = _SaveApi();
    final state = _SaveState(api);
    addTearDown(state.dispose);

    await saveTripWithPhotos(
      state,
      existing: <String, dynamic>{
        'id': 't1',
        'rev': 3,
        'city_name': '成都',
        'province': '四川',
        'lat': 30.6,
        'lng': 104.1,
      },
      id: 't1',
      cityName: ' 成都 ',
      province: ' 四川 ',
      startDate: '2026-05-01',
      endDate: '2026-05-05',
      notes: ' 带娃看熊猫 ',
      photos: const <String>['https://img.example/1.jpg'],
    );

    expect(api.upserts, hasLength(1));
    final (resource, row) = api.upserts.single;
    expect(resource, 'trips');
    expect(row['id'], 't1');
    expect(row['rev'], 3, reason: '编辑必须带当前 rev');
    expect(row['city_name'], '成都');
    expect(row['province'], '四川');
    expect(row['start_date'], '2026-05-01');
    expect(row['end_date'], '2026-05-05');
    expect(row['notes'], '带娃看熊猫');
    expect(row['lat'], 30.6, reason: '未传坐标时沿用原值');
    expect(row['lng'], 104.1);
    expect(row['photo_urls_json'], '["https://img.example/1.jpg"]');
    expect(state.syncAllCalls, 1);

    // rev 缺失的旧本地行按 1 发送。
    await saveTripWithPhotos(
      state,
      existing: <String, dynamic>{'id': 't2', 'city_name': '乐山'},
      id: 't2',
      cityName: '乐山',
      province: '四川',
      startDate: '2023-10-01',
      endDate: '',
      notes: '',
      photos: const <String>[],
    );
    final row2 = api.upserts.last.$2;
    expect(row2['rev'], 1);
    expect(row2['end_date'], isNull, reason: '编辑时清空结束日期要显式写 null');
    expect(row2['photo_urls_json'], '[]', reason: '删光照片也要写 []');
    expect(state.syncAllCalls, 2);
  });

  test('新建行程：不带 rev，不写未填写的可选字段', () async {
    final api = _SaveApi();
    final state = _SaveState(api);
    addTearDown(state.dispose);

    await saveTripWithPhotos(
      state,
      id: 'new-1',
      cityName: '杭州',
      province: '浙江',
      startDate: '2026-03-12',
      endDate: '',
      notes: '西湖',
      photos: const <String>[],
    );

    final row = api.upserts.single.$2;
    expect(row.containsKey('rev'), isFalse);
    expect(row.containsKey('end_date'), isFalse);
    expect(row.containsKey('lat'), isFalse);
    expect(row.containsKey('lng'), isFalse);
    expect(row['photo_urls_json'], '[]');
    expect(state.syncAllCalls, 1);
  });

  test('编辑遇 409：先 syncAll 刷新本地最新 rev，再抛 TripSaveConflictException（带服务端消息）', () async {
    final api = _SaveApi();
    api.onUpsert = (resource, row) async => throw ApiException(
          409,
          '该行程已被其他成员修改',
          code: 'rev_conflict',
        );
    final state = _SaveState(api);
    addTearDown(state.dispose);

    await expectLater(
      saveTripWithPhotos(
        state,
        existing: <String, dynamic>{'id': 't1', 'rev': 2},
        id: 't1',
        cityName: '成都',
        province: '四川',
        startDate: '2026-05-01',
        endDate: '2026-05-05',
        notes: '',
        photos: const <String>[],
      ),
      throwsA(isA<TripSaveConflictException>()
          .having((e) => e.id, 'id', 't1')
          .having((e) => e.message, 'message', '该行程已被其他成员修改')),
    );
    expect(state.syncAllCalls, 1, reason: '409 后先尽力刷新一次；不重复 syncAll');
  });

  test('非 409 错误（或新建时的 409）原样抛出，不吞成冲突、不触发 syncAll', () async {
    final api = _SaveApi();
    final state = _SaveState(api);
    addTearDown(state.dispose);

    api.onUpsert = (resource, row) async => throw ApiException(500, 'boom');
    await expectLater(
      saveTripWithPhotos(
        state,
        existing: <String, dynamic>{'id': 't1', 'rev': 2},
        id: 't1',
        cityName: '成都',
        province: '四川',
        startDate: '2026-05-01',
        endDate: '',
        notes: '',
        photos: const <String>[],
      ),
      throwsA(isA<ApiException>().having((e) => e.statusCode, 'statusCode', 500)),
    );
    expect(state.syncAllCalls, 0);

    ApiException? conflictOnCreate;
    api.onUpsert = (resource, row) async =>
        throw ApiException(409, 'id 已存在', code: 'conflict');
    try {
      await saveTripWithPhotos(
        state,
        id: 'new-1',
        cityName: '杭州',
        province: '浙江',
        startDate: '2026-03-12',
        endDate: '',
        notes: '',
        photos: const <String>[],
      );
    } on ApiException catch (e) {
      conflictOnCreate = e;
    }
    expect(conflictOnCreate?.statusCode, 409, reason: '新建没有 rev 可重试，原样抛出 ApiException');
    expect(state.syncAllCalls, 0);
  });
}
