// 足迹 v1.7「家庭共享 · 分人展示」验收样例（纯函数 trip_scope.dart）。
//
// 覆盖：全家/我/选成员 + 年份筛选；甲乙各自成都 → 全家 1 城 2 次、都去过=成都、
// 一起去过=0；同一 family 行程含甲乙 → 一起去过 1；乙 self 行程甲不可见/不计；
// companion offered/declined/软删不计入；hidden 仍计入本人统计只是别人看到「一位家人」；
// participants 未同步时 companion_ids_json 只算「已邀请待确认」，不信任为已确认；
// 旧数据 owner_id 为空 = 家庭历史不参与成员统计；计划中行程标「计划」不计入统计。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/trip_scope.dart';

void main() {
  final jia = <String, dynamic>{'id': 'jia', 'name': '甲'};
  final yi = <String, dynamic>{'id': 'yi', 'name': '乙'};
  final bing = <String, dynamic>{'id': 'bing', 'name': '丙'};
  final members = [jia, yi, bing];
  final today = DateTime(2026, 12, 20);

  Map<String, dynamic> trip(
    String id, {
    String? owner,
    String visibility = 'family',
    String city = '成都',
    String province = '四川',
    String start = '2023-08-01',
    String end = '2023-08-03',
    Object? companionIdsJson,
  }) =>
      {
        'id': id,
        if (owner != null) 'owner_id': owner,
        'visibility': visibility,
        'city_name': city,
        'province': province,
        'start_date': start,
        'end_date': end,
        if (companionIdsJson != null) 'companion_ids_json': companionIdsJson,
      };

  Map<String, dynamic> participant(
    String tripId,
    String memberId, {
    String status = 'confirmed',
    Object hidden = 0,
    Object? deletedAt,
  }) =>
      {
        'trip_id': tripId,
        'member_id': memberId,
        'status': status,
        'hidden': hidden,
        if (deletedAt != null) 'deleted_at': deletedAt,
      };

  TripScopeResult derive({
    required List<Map<String, dynamic>> trips,
    String? me = 'jia',
    String view = kTripScopeAll,
    Set<String> picked = const <String>{},
    List<Map<String, dynamic>> participants = const [],
    int? year,
    List<Map<String, dynamic>>? mems,
  }) =>
      deriveTripScope(TripScopeFilter(
        trips: trips,
        participants: participants,
        members: mems ?? members,
        currentMemberId: me,
        view: view,
        memberIds: picked,
        year: year,
        today: today,
      ));

  test('甲 2019 成都 + 乙 2023 成都（family、owner 分属甲乙、无共同行程）', () {
    final trips = [
      trip('j1', owner: 'jia', start: '2019-05-01', end: '2019-05-03'),
      trip('y1', owner: 'yi', city: '成都市', province: '四川省', start: '2023-08-01', end: '2023-08-03'),
    ];

    // 全家：1 城 2 次。
    final all = derive(trips: trips);
    expect(all.tripCount, 2);
    expect(all.cityCount, 1);
    expect(all.trips.map((t) => t['id']), ['j1', 'y1']);
    expect(all.availableYears, [2023, 2019]);
    expect(all.isLegacy('j1'), isFalse);

    // 选成员 甲 + 乙：都去过 = 成都（province+city 归一：四川/成都 与 四川省/成都市 等价）。
    final both = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'});
    expect(both.sharedCityKeys, {'四川|成都'});
    expect(both.sharedCityNames, ['成都']);
    expect(both.sharedCityCount, 1);
    expect(both.togetherCount, 0);
    expect(both.togetherTripIds, isEmpty);
    // 合体足迹：甲乙各自的行程都在列表里。
    expect(both.trips.map((t) => t['id']).toSet(), {'j1', 'y1'});
    // 只选乙：交集就是乙自己的城市，一起去过仍为 0。
    final onlyYi = derive(trips: trips, view: kTripScopeMembers, picked: {'yi'});
    expect(onlyYi.trips.map((t) => t['id']), ['y1']);
    expect(onlyYi.sharedCityNames, ['成都']);
    expect(onlyYi.togetherCount, 0);

    // 我（甲）：只看得到自己的行程，统计也只算自己的。
    final mineJia = derive(trips: trips, view: kTripScopeMine);
    expect(mineJia.trips.map((t) => t['id']), ['j1']);
    expect(mineJia.cityCount, 1);
    expect(mineJia.tripCount, 1);
    expect(mineJia.sharedCityNames, ['成都']);
    expect(mineJia.togetherCount, 0);

    // 我（乙）：看不到甲的 j1。
    final mineYi = derive(trips: trips, me: 'yi', view: kTripScopeMine);
    expect(mineYi.trips.map((t) => t['id']), ['y1']);
    expect(mineYi.tripCount, 1);
    expect(mineYi.togetherCount, 0);
  });

  test('同一 family 行程同时含甲乙 → 一起去过 = 1（甲 owner，乙为确认同行）', () {
    final trips = [
      trip('j1', owner: 'jia', start: '2019-05-01'),
      trip('y1', owner: 'yi', start: '2023-08-01'),
      trip('c1', owner: 'jia', city: '乐山', province: '四川', start: '2024-10-01', end: '2024-10-03',
          companionIdsJson: '["yi"]'),
    ];
    final parts = [participant('c1', 'yi')];

    final both = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'}, participants: parts);
    expect(both.togetherCount, 1);
    expect(both.togetherTripIds, {'c1'});
    expect(both.sharedCityNames.toSet(), {'成都', '乐山'});
    expect(both.cityCount, 2, reason: '成都（甲乙各一次）+ 乐山 → 2 城');
    expect(both.tripCount, 3);
    expect(both.companionsOf('c1'), ['乙']);

    // 全家默认：1 个家庭（成都）+ 一起去过的乐山 → 2 城 3 次，一起去过 1（全家成员含甲乙丙，
    // 乐山行程未含丙 → 不满足「全部成员」，所以全家视图的一起去过按全部成员口径为 0）。
    final all = derive(trips: trips, participants: parts);
    expect(all.tripCount, 3);
    expect(all.cityCount, 2, reason: '四川|成都、四川|乐山 → 2 城');
    expect(all.togetherCount, 0, reason: '全家统计成员含丙，c1 未含丙');

    // 选成员 甲 + 丙：一起去过仍只算同时含甲丙的行程。
    final jiaBing = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'bing'}, participants: parts);
    expect(jiaBing.togetherCount, 0);
    // 选成员 甲 + 乙 + 丙：c1 缺丙 → 0；丙不参与任何行程 → 交集为空。
    final allThree = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi', 'bing'}, participants: parts);
    expect(allThree.togetherCount, 0);
    expect(allThree.sharedCityNames, isEmpty);

    // 我（乙）：我参与的 c1 出现，并标一起去过 1（有同行人）。
    final mineYi = derive(trips: trips, me: 'yi', view: kTripScopeMine, participants: parts);
    expect(mineYi.trips.map((t) => t['id']).toSet(), {'y1', 'c1'});
    expect(mineYi.togetherCount, 1);
    // 我（甲）：j1 + c1，都发生且有同行人 → 2 次里有同行人的 1 次。
    final mineJia = derive(trips: trips, me: 'jia', view: kTripScopeMine, participants: parts);
    expect(mineJia.trips.map((t) => t['id']).toSet(), {'j1', 'c1'});
    expect(mineJia.togetherCount, 1);
    // 我（丙）：没有行程 → 空态。
    final mineBing = derive(trips: trips, me: 'bing', view: kTripScopeMine, participants: parts);
    expect(mineBing.trips, isEmpty);
    expect(mineBing.tripCount, 0);
    expect(mineBing.sharedCityNames, isEmpty);

    // participants 尚未同步（没有 participant 行）→ JSON 只是邀请名单：待确认，不计同行/成就。
    final fallback = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'});
    expect(fallback.togetherCount, 0, reason: '乙尚未确认 → 不算一起');
    expect(fallback.companionsOf('c1'), isEmpty);
    expect(fallback.invitedNamesOf('c1'), ['乙']);
    final mineYiFallback = derive(trips: trips, me: 'yi', view: kTripScopeMine);
    expect(mineYiFallback.trips.map((t) => t['id']).toSet(), {'y1'}, reason: '未确认邀请不进「我」');
    expect(mineYiFallback.invitations.map((i) => i.tripId), ['c1'], reason: '但能看到待确认邀请');
    final allFallback = derive(trips: trips, me: 'yi');
    expect(allFallback.trips.map((t) => t['id']).toSet(), {'j1', 'y1', 'c1'}, reason: '全家仍展示该家庭行程');

    // companion_ids_json 也可能是已解析的 List；乙有确认行后才算同行。
    final listJson = derive(
      trips: [trip('c2', owner: 'jia', companionIdsJson: ['yi', 'yi', 'jia'])],
      participants: [participant('c2', 'yi')],
      view: kTripScopeMembers,
      picked: {'jia', 'yi'},
    );
    expect(listJson.togetherCount, 1);
    expect(listJson.companionsOf('c2'), ['乙'], reason: 'owner 自己不算同行人，重复 id 去重');
  });

  test('乙的 self 行程：甲不可见、不计入统计；乙自己可见并计入', () {
    final trips = [
      trip('j1', owner: 'jia', start: '2019-05-01'),
      trip('y1', owner: 'yi', start: '2023-08-01'),
      trip('ySelf', owner: 'yi', visibility: 'self', city: '西安', province: '陕西', start: '2025-04-01', end: '2025-04-02'),
    ];

    // 甲视角：全家没有 ySelf；我 没有；选成员（含乙）也没有 ySelf，西安不计入都去过/城市数。
    final allJia = derive(trips: trips, me: 'jia');
    expect(allJia.trips.map((t) => t['id']), ['j1', 'y1']);
    expect(allJia.cityCount, 1);
    expect(allJia.tripCount, 2);
    expect(allJia.cityKeys.contains('陕西|西安'), isFalse);

    final mineJia = derive(trips: trips, me: 'jia', view: kTripScopeMine);
    expect(mineJia.trips.map((t) => t['id']), ['j1']);
    expect(mineJia.cityKeys, {'四川|成都'});

    final membersJia = derive(trips: trips, me: 'jia', view: kTripScopeMembers, picked: {'jia', 'yi'});
    expect(membersJia.trips.map((t) => t['id']).toSet(), {'j1', 'y1'});
    expect(membersJia.cityKeys, {'四川|成都'});
    expect(membersJia.sharedCityNames, ['成都']);
    expect(membersJia.togetherCount, 0);
    final mineJiaOfYi = derive(trips: trips, me: 'jia', view: kTripScopeMembers, picked: {'yi'});
    expect(mineJiaOfYi.trips.map((t) => t['id']), ['y1'], reason: '乙私人行程对甲不可见');

    // 乙视角：全家 = 家庭可见的 j1（甲的家庭行程对全家可见）+ y1，ySelf 不出现；
    // 我 里有 y1 + ySelf（2 城 2 次）。
    final allYi = derive(trips: trips, me: 'yi');
    expect(allYi.trips.map((t) => t['id']), ['j1', 'y1']);
    final mineYi = derive(trips: trips, me: 'yi', view: kTripScopeMine);
    expect(mineYi.trips.map((t) => t['id']).toSet(), {'y1', 'ySelf'});
    expect(mineYi.cityCount, 2);
    expect(mineYi.tripCount, 2);
    expect(mineYi.cityKeys, {'四川|成都', '陕西|西安'});

    // 没有当前成员 / 当前成员不匹配时，self 一律不显示（防串）。
    final noMe = derive(trips: trips, me: null, view: kTripScopeMine);
    expect(noMe.trips, isEmpty);
    final jiaSelf = derive(trips: [trip('s', owner: 'jia', visibility: 'self')], me: 'yi');
    expect(jiaSelf.trips, isEmpty);
    expect(isTripVisibleTo(trip('s', owner: 'jia', visibility: 'self'), 'yi'), isFalse);
    expect(isTripVisibleTo(trip('s', owner: 'jia', visibility: 'self'), 'jia'), isTrue);
  });

  test('同行需本人确认：offered / declined / 已删除 不计入；hidden 仍计入统计只隐去姓名；owner 也算参与', () {
    final trips = [
      trip('h1', owner: 'jia', companionIdsJson: '["yi","bing"]'),
      trip('h2', owner: 'yi', city: '重庆', province: '重庆', companionIdsJson: '["jia"]'),
      trip('h3', owner: 'yi', companionIdsJson: '["bing"]'),
    ];
    final parts = [
      participant('h1', 'yi', status: 'declined'),
      participant('h1', 'bing', hidden: 1),
      participant('h1', 'jia'), // owner 自己的 confirmed 行
      participant('h2', 'jia'), // confirmed && hidden=0
      participant('h3', 'bing', deletedAt: '2026-01-01 00:00:00'),
    ];

    final all = derive(trips: trips, participants: parts);
    expect(all.trips.length, 3, reason: 'hidden 只隐去名字，行程本身仍可见');
    // v1.7：yi 拒绝/退出 → 不算同行；bing 已确认且 hidden=1 → 仍算同行（统计计入），
    // 只是别人看到的同行名单里显示为代称「一位家人」。
    expect(all.companionsOf('h1'), [kTripHiddenCompanionLabel]);
    expect(all.companionsOf('h2'), ['甲']);
    expect(all.companionsOf('h3'), isEmpty, reason: '软删的 participant 不算');
    final h1 = all.participationByTrip['h1']!;
    expect(h1.confirmedIds, {'jia', 'bing'});
    expect(h1.hiddenIds, {'bing'});
    expect(h1.companionIds, isEmpty, reason: 'hidden 的名字不进公开同行名单');
    expect(h1.isDeclined('yi'), isTrue, reason: 'declined 不算同行');
    expect(h1.offeredIds, isEmpty, reason: 'companion_ids_json 里有行且已拒绝 → 不再是待确认邀请');
    expect(h1.invitedIds, isEmpty);
    expect(all.participationByTrip['h1']!.includes('jia'), isTrue, reason: 'owner 也算参与');
    // 隐藏了名字的本人：仍计入本人足迹与「一起」，但自己的同行名单里不报自己的名字。
    final selfHidden = computeTripParticipation(trips[0], parts, {'jia': '甲', 'bing': '丙'}, viewerId: 'bing');
    expect(selfHidden.includes('bing'), isTrue);
    expect(selfHidden.companionNames, isEmpty);
    // 其他人（无 viewer / 丙以外的人）看到的是代称。
    final otherView = computeTripParticipation(trips[0], parts, {'jia': '甲', 'bing': '丙'}, viewerId: 'yi');
    expect(otherView.companionNames, [kTripHiddenCompanionLabel]);

    // 我（甲）：h1（owner）+ h2（confirmed 同行），没有 h3。
    final mineJia = derive(trips: trips, me: 'jia', view: kTripScopeMine, participants: parts);
    expect(mineJia.trips.map((t) => t['id']).toSet(), {'h1', 'h2'});
    expect(mineJia.cityCount, 2);
    expect(mineJia.togetherCount, 2, reason: 'h1 与隐藏名字的丙一起（仍计入）；h2 与乙一起');
    // 我（乙）：h1（declined 不算参与）不在；h2 owner、h3 owner。
    final mineYi = derive(trips: trips, me: 'yi', view: kTripScopeMine, participants: parts);
    expect(mineYi.trips.map((t) => t['id']).toSet(), {'h2', 'h3'});
    expect(mineYi.togetherCount, 1, reason: 'h2 含乙与甲；h3 仅乙');
    // 我（丙）：h1 已确认（hidden 只隐去名字，不影响本人统计）；h3 软删 → 只剩 h1。
    final mineBing = derive(trips: trips, me: 'bing', view: kTripScopeMine, participants: parts);
    expect(mineBing.trips.map((t) => t['id']).toList(), ['h1']);
    expect(mineBing.togetherCount, 1, reason: '与 owner 甲一起');
    expect(mineBing.companionsOf('h1'), isEmpty, reason: '名单里不报隐藏了自己的丙');

    // 选成员 甲 + 乙：一起去过只有 h2；甲去过成都/重庆，乙去过重庆/成都 → 都去过 = 2 城。
    final both = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'}, participants: parts);
    expect(both.togetherTripIds, {'h2'});
    expect(both.togetherCount, 1);
    expect(both.sharedCityCount, 2);
    expect(both.sharedCityNames.toSet(), {'成都', '重庆'});
    // 只选乙：h3 的 companion bing 被软删，h3 仅乙一人 → 不算一起；h2 与甲一起 → 1。
    final onlyYi = derive(trips: trips, view: kTripScopeMembers, picked: {'yi'}, participants: parts);
    expect(onlyYi.trips.map((t) => t['id']).toSet(), {'h2', 'h3'});
    expect(onlyYi.togetherCount, 1);
    // 只选丙：只有 h1（h3 的丙行已软删）；与甲一起 → 一起去过 1 次、丙去过成都。
    final onlyBing = derive(trips: trips, view: kTripScopeMembers, picked: {'bing'}, participants: parts);
    expect(onlyBing.trips.map((t) => t['id']).toList(), ['h1']);
    expect(onlyBing.togetherCount, 1);
    expect(onlyBing.sharedCityCount, 1);
  });

  test('年份筛选：全部年份 + 有行程年份；统计/地图与列表共用筛选结果', () {
    final trips = [
      trip('j1', owner: 'jia', start: '2019-05-01', end: '2019-05-03'),
      trip('y1', owner: 'yi', start: '2023-08-01', end: '2023-08-03'),
      trip('c1', owner: 'jia', city: '乐山', province: '四川', start: '2023-10-01', end: '2023-10-02',
          companionIdsJson: '["yi"]'),
      trip('j2', owner: 'jia', city: '拉萨', province: '西藏', start: '2025-06-01', end: '2025-06-05'),
    ];
    final parts = [participant('c1', 'yi')];

    final all = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'}, participants: parts);
    expect(all.availableYears, [2025, 2023, 2019]);
    expect(all.tripCount, 4);
    expect(all.togetherCount, 1);

    // 只看 2023：y1（乙·成都）+ c1（甲+乙·乐山）；2 次 2 城；都去过=乐山（甲只在乐山，乙成都/乐山都有）；一起去过=1。
    final y2023 = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'}, participants: parts, year: 2023);
    expect(y2023.trips.map((t) => t['id']).toSet(), {'y1', 'c1'});
    expect(y2023.tripCount, 2);
    expect(y2023.cityCount, 2);
    expect(y2023.sharedCityNames, ['乐山']);
    expect(y2023.togetherCount, 1);
    expect(y2023.availableYears, [2025, 2023, 2019], reason: '年份选项不随年份筛选收窄');

    // 2019：只有甲的 j1 → 乙不在任何 2019 行程 → 交集空、一起 0。
    final y2019 = derive(trips: trips, view: kTripScopeMembers, picked: {'jia', 'yi'}, participants: parts, year: 2019);
    expect(y2019.trips.map((t) => t['id']), ['j1']);
    expect(y2019.tripCount, 1);
    expect(y2019.sharedCityNames, isEmpty);
    expect(y2019.togetherCount, 0);

    // 2020：没有行程 → 空。
    final y2020 = derive(trips: trips, year: 2020, participants: parts);
    expect(y2020.trips, isEmpty);
    expect(y2020.cityCount, 0);
    expect(y2020.tripCount, 0);

    // 我（甲）2025：只有拉萨；一起去过 0。
    final mine = derive(trips: trips, view: kTripScopeMine, me: 'jia', year: 2025, participants: parts);
    expect(mine.trips.map((t) => t['id']), ['j2']);
    expect(mine.cityCount, 1);
    expect(mine.togetherCount, 0);
  });

  test('边界：legacy 家庭历史 / 计划中行程 / 空成员 / 同城归一 / 回忆排序', () {
    final trips = [
      trip('old', owner: null, city: '北京', province: '北京', start: '2015-07-01', end: '2015-07-03',
          companionIdsJson: '["jia","yi"]'),
      trip('old2', owner: '', city: '北京', province: '北京', start: '2016-07-01', end: '2016-07-03'),
      trip('j1', owner: 'jia', start: '2019-05-01', end: '2019-05-03'),
      trip('plan', owner: 'jia', city: '大理', province: '云南', start: '2027-03-01', end: '2027-03-05'),
    ];
    // legacy 带 companion JSON 也不参与成员统计。
    final parts = [participant('old', 'jia'), participant('old', 'yi')];

    final all = derive(trips: trips, participants: parts);
    expect(all.trips.map((t) => t['id']).toSet(), {'old', 'old2', 'j1', 'plan'});
    expect(all.isLegacy('old'), isTrue);
    expect(all.isLegacy('old2'), isTrue);
    expect(all.isLegacy('j1'), isFalse);
    expect(all.isLegacy('plan'), isFalse);
    expect(all.occurredTrips.map((t) => t['id']).toSet(), {'old', 'old2', 'j1'});
    expect(all.plannedTrips.map((t) => t['id']), ['plan']);
    expect(all.isPlannedTrip('plan'), isTrue);
    expect(all.isPlannedTrip('j1'), isFalse);
    expect(all.availableYears, [2027, 2019, 2016, 2015], reason: '计划中的年份也列出来');
    // 计划中不计入城市数 / 次数；legacy 的北京算在全家城市里（2015、2016 同城归一为 1 城）。
    expect(all.cityCount, 2, reason: '北京 + 成都；大理是计划中不计');
    expect(all.tripCount, 3);
    expect(all.cityKeys.contains('云南|大理'), isFalse);
    // 全家视图：统计成员甲乙丙；legacy 不参与；j1 仅甲；plan 不计 → 都去过/一起去过为空。
    expect(all.sharedCityNames, isEmpty);
    expect(all.togetherCount, 0);

    // 我（甲）：legacy 不属于我；j1 已发生 + plan 计划中（展示但统计不计）。
    final mineJia = derive(trips: trips, me: 'jia', view: kTripScopeMine, participants: parts);
    expect(mineJia.trips.map((t) => t['id']).toSet(), {'j1', 'plan'});
    expect(mineJia.isPlannedTrip('plan'), isTrue);
    expect(mineJia.occurredTrips.map((t) => t['id']), ['j1']);
    expect(mineJia.cityCount, 1);
    expect(mineJia.tripCount, 1);
    expect(mineJia.sharedCityNames, ['成都'], reason: '计划中的大理不算都去过');
    expect(mineJia.togetherCount, 0);
    // 只有计划行程的年份：统计为 0。
    final plannedOnly = derive(trips: trips, me: 'jia', view: kTripScopeMine, participants: parts, year: 2027);
    expect(plannedOnly.trips.length, 1);
    expect(plannedOnly.tripCount, 0);
    expect(plannedOnly.cityCount, 0);

    // 选成员 甲乙：legacy 的北京不算都去过；甲的 j1（已发生）+ plan（计划中仍展示）；乙无行程 → 交集空。
    final both = derive(trips: trips, me: 'jia', view: kTripScopeMembers, picked: {'jia', 'yi'}, participants: parts);
    expect(both.trips.map((t) => t['id']), ['j1', 'plan']);
    expect(both.isPlannedTrip('plan'), isTrue);
    expect(both.occurredTrips.map((t) => t['id']), ['j1']);
    expect(both.sharedCityNames, isEmpty);
    expect(both.legacyTrips, isEmpty);

    // 没选成员（members 视图空集合）→ 空结果，不报错。
    final none = derive(trips: trips, view: kTripScopeMembers, picked: const {});
    expect(none.trips, isEmpty);
    expect(none.tripCount, 0);
    expect(none.sharedCityNames, isEmpty);
    expect(none.togetherCount, 0);

    // 同城归一：省全称/简称、城市带「市」都归到同一个 key。
    expect(tripCityKey(trip('a', city: '成都市', province: '四川省')), '四川|成都');
    expect(tripCityKey(trip('b', city: '成都', province: '四川')), '四川|成都');
    expect(tripCityKey(trip('c', city: '', province: '四川')), '四川|四川');
    expect(tripCityKey(trip('d', city: '', province: '')), isNull);
    expect(tripCityKey(trip('e', city: '北京市', province: '北京市')), '北京|北京');

    // 家庭成员显示名：name → nickname → id。
    expect(memberDisplayName({'id': 'x', 'name': '甲'}), '甲');
    expect(memberDisplayName({'id': 'x', 'name': '', 'nickname': '阿甲'}), '阿甲');
    expect(memberDisplayName({'id': 'x'}), 'x');
    expect(memberDisplayName(null, fallback: '家人'), '家人');

    // 回忆：仅本行程 + 未软删，created_at 倒序。
    final memories = [
      {'id': 'm1', 'trip_id': 'j1', 'content': '旧', 'created_at': '2024-01-01 10:00:00'},
      {'id': 'm2', 'trip_id': 'j1', 'content': '新', 'created_at': '2024-03-01 10:00:00'},
      {'id': 'm3', 'trip_id': 'j1', 'content': '删', 'created_at': '2024-04-01 10:00:00', 'deleted_at': '2024-04-02 10:00:00'},
      {'id': 'm4', 'trip_id': 'other', 'content': '别处', 'created_at': '2024-05-01 10:00:00'},
      {'id': 'm5', 'trip_id': 'j1', 'content': '中', 'created_at': '2024-02-01 10:00:00'},
    ];
    expect(visibleTripMemories(memories, tripId: 'j1').map((m) => m['id']), ['m2', 'm5', 'm1']);
    expect(visibleTripMemories(memories, tripId: 'none'), isEmpty);
  });
}
