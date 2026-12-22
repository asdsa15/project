// 足迹 F3 家庭统计去重纯函数：同行不重复累计家庭总数。
//
// 口径：
// - 家庭合计（次数 / 停留 / 里程 / 最远 / 交通分布 / 连续出行）一律按「去重后的行程」
//   计一次：同一行程无论 owner 还是同行家人，都只算一段，不按参与人数翻倍。
// - 成员个人视图与「都去过 / 一起去过」仍复用 trip_scope.dart 的派生，不改既有规则。
// - 去重规则：先按 id 去重（同 id 只保留第一条）；无 id 的历史行再按
//   归属人 + 省 + 城市 + 起止日期 + 标题 的内容签名去重。
// - 成员参与次数（成员 -> 唯一行程数）只用于说明与校验，不参与家庭合计求和。

import 'footprint.dart';
import 'travel_stats.dart';
import 'trip_scope.dart';

/// 内容签名：无 id 的历史行用。owner 为空按「家庭历史」。
String _tripDedupeSignature(Map<String, dynamic> trip) {
  final owner = tripOwnerIdOf(trip);
  final prov = tripProvinceShort(trip);
  final city = tripCityName(trip).trim();
  final start = (trip['start_date'] ?? '').toString().trim();
  final end = (trip['end_date'] ?? '').toString().trim();
  final title = travelTripDisplayTitle(trip);
  return '$owner|$prov|$city|$start|$end|$title'.toLowerCase();
}

/// 纯函数：给家庭合计用的行程去重（不修改入参）。
///
/// 同 id 只保留第一条；无 id 的行按内容签名去重。不同 id 但内容完全相同的两条
/// 不会合并（可能是两位家人各自独立记录的同一次同名出行），由视图/参与关系决定。
List<Map<String, dynamic>> dedupeTripsForTotals(List<Map<String, dynamic>> trips) {
  final seenIds = <String>{};
  final seenSignatures = <String>{};
  final out = <Map<String, dynamic>>[];
  for (final t in trips) {
    final id = (t['id'] ?? '').toString().trim();
    if (id.isNotEmpty) {
      if (!seenIds.add(id)) continue;
      out.add(t);
      continue;
    }
    if (!seenSignatures.add(_tripDedupeSignature(t))) continue;
    out.add(t);
  }
  return out;
}

/// 家庭 / 成员视图的统计汇总（去重后的家庭合计 + 各成员参与的唯一行程数）。
class TravelFamilyTotals {
  const TravelFamilyTotals({
    required this.scope,
    required this.stats,
    required this.duplicateRowsRemoved,
    required this.memberTripCounts,
    required this.tripsWithCompanions,
  });

  /// 原始派生结果（列表 / 地图 / 都去过 / 一起去过用）。
  final TripScopeResult scope;

  /// 去重后的家庭合计统计：同行家人不重复累计。
  final TravelStats stats;

  /// 输入里被去掉的重复行数（同 id）。
  final int duplicateRowsRemoved;

  /// 成员 id → 已确认参与的（唯一）已发生行程数；同一行程 owner 与同行各记 1 次。
  final Map<String, int> memberTripCounts;

  /// 含至少一位已确认同行家人的行程数（家庭合计里只算一段）。
  final int tripsWithCompanions;

  /// 家庭合计行程数（去重后）。
  int get familyTripCount => stats.tripCount;

  /// 各成员参与数之和：仅作对照，绝不能当作家庭总数（同行会重复）。
  int get summedMemberTripCount => memberTripCounts.values.fold<int>(0, (a, b) => a + b);

  int memberTripCount(String memberId) => memberTripCounts[memberId] ?? 0;
}

/// 纯函数：派生视图筛选 + 家庭统计去重。
///
/// 与 [deriveTripScope] 相同的筛选参数；家庭合计统计只对去重后的已发生行程计算，
/// 因此同行家人不会让次数 / 停留 / 里程翻倍。
TravelFamilyTotals computeTravelFamilyTotals({
  required List<Map<String, dynamic>> trips,
  List<Map<String, dynamic>> participants = const [],
  List<Map<String, dynamic>> members = const [],
  String? currentMemberId,
  String view = kTripScopeAll,
  Set<String> memberIds = const <String>{},
  int? year,
  DateTime? today,
  List<String> knownProvinceShortNames = const <String>[],
}) {
  final unique = dedupeTripsForTotals(trips);
  final scope = deriveTripScope(TripScopeFilter(
    trips: unique,
    participants: participants,
    members: members,
    currentMemberId: currentMemberId,
    view: view,
    memberIds: memberIds,
    year: year,
    today: today,
  ));
  final occurred = dedupeTripsForTotals(scope.occurredTrips);
  final stats = computeTravelStats(occurred, knownProvinceShortNames: knownProvinceShortNames);
  final counts = <String, int>{};
  var withCompanions = 0;
  for (final trip in occurred) {
    final part = scope.participationByTrip[tripRowId(trip)];
    if (part == null) continue;
    if (!part.legacy) {
      // confirmedIds 是集合：owner 与同行家人在同一行程上各只加 1，不会重复。
      for (final id in part.confirmedIds) {
        counts[id] = (counts[id] ?? 0) + 1;
      }
    }
    if (part.companionIds.isNotEmpty || part.hiddenIds.isNotEmpty) withCompanions++;
  }
  return TravelFamilyTotals(
    scope: scope,
    stats: stats,
    duplicateRowsRemoved: trips.length - unique.length,
    memberTripCounts: Map<String, int>.unmodifiable(counts),
    tripsWithCompanions: withCompanions,
  );
}
