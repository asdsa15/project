// 足迹 v1.7 分人 / 家庭共享的纯函数派生模型（方案 §5 / 契约 4.4）。
//
// 输入 TripScopeFilter（视图、成员集合、年份、今天、当前成员、家庭成员、
// participants、trips、memories），输出 TripScopeResult（过滤后的行程、
// 同行人、城市交集「都去过」、同行交集「一起去过」、统计）。
//
// 口径：
// - 可见性：visibility='family' 对所有家庭成员可见；visibility='self' 仅
//   owner 可见（服务端已过滤，这里按 owner_id 再滤一遍防串）；owner_id 为空
//   的旧数据是「家庭历史」，全家可见、标「未标记成员」，不参与我/选成员统计。
// - 同行规则（方案 §5）：companion_ids_json 只是「邀请名单」。被邀请的家人必须
//   自己在 trip_participants 行上确认（status=='confirmed'）后才算参与；status
//   'offered'（待确认）/'declined'（拒绝/退出）与已软删行都不算。若 JSON 里的
//   成员还没有 participant 行（服务端尚未同步/离线排队），只视为「已邀请待确认」，
//   绝不计入确认。历史数据 status 缺失/非法按 'confirmed'（对齐服务端历史默认值）。
//   owner 永远算参与（不计入「同行家人」列表）。
// - 隐藏名字：confirmed 且 hidden=1 的同行人仍计入本人成就（confirmedIds 含他，
//   都去过/一起去过照算），只是对「其他人」的同行名单显示为「一位家人」；本人看
//   自己仍显示真名。hidden 不改变任何人的统计。
// - 视图 all（全家）：家庭可见（非 self）的行程（含未确认/已拒绝同行的行程）；
//   mine（我）：我实际参与（owner 或 confirmed 的同行人，含被隐藏的本人；offered/
//   declined 不算），含我的私人行程；members（选成员）：所选成员中任意一人参与
//   （confirmed）的行程（合体足迹）。
// - 计划：start_date 晚于今天 → 「计划中」；仍出现在列表里（标注计划），但不
//   计入城市数 / 次数 / 都去过 / 一起去过，也不上地图。无法解析日期的旧记录
//   按已发生处理。
// - 都去过：统计成员各自（已发生、可见、非旧数据）行程城市集合的交集，城市按
//   province+city 归一。全家视图的统计成员 = 全部家庭成员（含当前成员）；我 =
//   当前成员；选成员 = 所选成员。
// - 一起去过：同一行程同时包含统计成员全部（已确认、未隐藏，计入 owner），
//   且至少有两位确认参与者（独自出行的行程不算「一起去过」）。
// - 年份筛选作用于以上所有统计（与列表、地图共用同一筛选结果）。
// - 邀请：invitations = 当前成员可见、owner 不是自己、本人行 status=='offered'
//   的行程（与视图/年份筛选无关，保证「我」视图里也能看到并回应邀请）。

import 'dart:convert';

import 'footprint.dart';

const String kTripScopeAll = 'all';
const String kTripScopeMine = 'mine';
const String kTripScopeMembers = 'members';

/// trip_participants.status 取值（与服务端 schema 对齐）。
const String kTripParticipantConfirmed = 'confirmed';
const String kTripParticipantOffered = 'offered';
const String kTripParticipantDeclined = 'declined';

/// 隐藏名字的同行人在别人眼里的代称。
const String kTripHiddenCompanionLabel = '一位家人';

/// 参与者行状态归一：
/// - 'offered' / 'pending' / 'invited' → offered（待本人确认）
/// - 'declined' / 'rejected' / 'refused' → declined（已拒绝/已退出）
/// - 'confirmed' 以及缺失、空、非法的历史值 → confirmed（对齐服务端历史默认值）
String normalizeTripParticipantStatus(dynamic raw) {
  final s = (raw ?? '').toString().trim().toLowerCase();
  if (s == 'offered' || s == 'pending' || s == 'invited') return kTripParticipantOffered;
  if (s == 'declined' || s == 'rejected' || s == 'refused') return kTripParticipantDeclined;
  return kTripParticipantConfirmed;
}

/// 参与者/行程行上的布尔标记（hidden 等）：1/'1'/'true'/true 为真。
bool tripFlagOn(dynamic v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is num) return v != 0;
  final s = v.toString().trim().toLowerCase();
  return s == '1' || s == 'true';
}

/// 单条参与者行的有效状态（供编辑器/详情展示「已邀请待确认/已确认/已拒绝」）。
String tripParticipantRowStatus(Map<String, dynamic>? row) =>
    row == null ? kTripParticipantConfirmed : normalizeTripParticipantStatus(row['status']);

class TripScopeFilter {
  const TripScopeFilter({
    required this.trips,
    this.participants = const [],
    this.memories = const [],
    this.members = const [],
    this.currentMemberId,
    this.view = kTripScopeAll,
    this.memberIds = const <String>{},
    this.year,
    this.today,
  });

  final List<Map<String, dynamic>> trips;
  final List<Map<String, dynamic>> participants;
  final List<Map<String, dynamic>> members;
  final List<Map<String, dynamic>> memories;
  final String? currentMemberId;
  final String view;
  final Set<String> memberIds;
  final int? year;
  final DateTime? today;
}

/// 一条行程的参与情况。
class TripParticipation {
  const TripParticipation({
    required this.ownerId,
    required this.legacy,
    required this.confirmedIds,
    required this.companionIds,
    required this.companionNames,
    this.offeredIds = const <String>{},
    this.declinedIds = const <String>{},
    this.hiddenIds = const <String>{},
    this.invitedIds = const <String>[],
    this.invitedNames = const <String>[],
    this.ownerOptedOut = false,
  });

  /// owner_id（旧数据为空字符串）。
  final String ownerId;

  /// owner_id 为空的家庭历史。
  final bool legacy;

  /// 确认参与者集合（含 owner 与被隐藏的同行人；不含 offered / declined / 已删除）。
  final Set<String> confirmedIds;

  /// 确认同行且未隐藏名字的家人 id（不含 owner），按 companion_ids_json 顺序优先。
  final List<String> companionIds;

  /// 确认同行的家人显示名（不含 owner；隐藏名字者对他人显示为「一位家人」）。
  final List<String> companionNames;

  /// 待确认（offered）的成员：活跃行 status=='offered'，或 companion_ids_json 里
  /// 有但还没有 participant 行的成员。不含 owner。
  final Set<String> offeredIds;

  /// 已拒绝/已退出（declined）的成员。
  final Set<String> declinedIds;

  /// 已确认但隐藏名字（hidden=1）的同行人 id（仍计入 confirmedIds 与统计）。
  final Set<String> hiddenIds;

  /// 已邀请但尚未确认的成员 id（有序，不含已确认/已拒绝/已移出）。
  final List<String> invitedIds;

  /// 已邀请但尚未确认的成员显示名（有序）。
  final List<String> invitedNames;

  /// owner 本人退出了同行（owner 自己的参与者行 status=='declined'）：行程仍是他的、
  /// 仍出现在「我」并计入他的城市；只是不再作为「一起去过」的同行人（别人与他
  /// 同行的行程也因少了 owner 这位同行人而不再算「一起」）。仅非 legacy 行程有效。
  final bool ownerOptedOut;

  bool includes(String memberId) => memberId.isNotEmpty && confirmedIds.contains(memberId);

  bool isOffered(String memberId) => memberId.isNotEmpty && offeredIds.contains(memberId);

  bool isDeclined(String memberId) => memberId.isNotEmpty && declinedIds.contains(memberId);
}

/// 当前成员收到、尚未回应的同行邀请。
class TripInvitation {
  const TripInvitation({
    required this.trip,
    required this.inviterId,
    required this.inviterName,
  });

  final Map<String, dynamic> trip;
  final String inviterId;

  /// 邀请人（行程 owner）显示名；未知时为空字符串，由界面兜底为「家人」。
  final String inviterName;

  String get tripId => tripRowId(trip);
}

/// 行程 id（兜底生成只读 key）。
String tripRowId(Map<String, dynamic> trip) => (trip['id'] ?? '').toString();

/// 行程可见性：'family' | 'self'。缺省 family。
String tripVisibilityOf(Map<String, dynamic> trip) {
  final v = (trip['visibility'] ?? 'family').toString().trim();
  return v == 'self' ? 'self' : 'family';
}

String tripOwnerIdOf(Map<String, dynamic> trip) => (trip['owner_id'] ?? '').toString().trim();

/// owner_id 为空的旧数据 = 家庭历史。
bool isLegacyTrip(Map<String, dynamic> trip) => tripOwnerIdOf(trip).isEmpty;

/// 计划中：start_date 能解析且晚于今天。无日期/非法日期的旧记录不算计划。
bool isTripPlanned(Map<String, dynamic> trip, DateTime today) {
  final start = parseIsoDate((trip['start_date'] ?? '').toString());
  if (start == null) return false;
  return start.isAfter(DateTime(today.year, today.month, today.day));
}

/// 当前成员能否看到该行程（客户端兜底；self 行程仅 owner 可见）。
bool isTripVisibleTo(Map<String, dynamic> trip, String? currentMemberId) {
  if (tripVisibilityOf(trip) != 'self') return true;
  final me = (currentMemberId ?? '').trim();
  return me.isNotEmpty && tripOwnerIdOf(trip) == me;
}

/// 解析 companion_ids_json（可能是 JSON 字符串或已经是 List）；坏数据返回空。
List<String> parseCompanionIds(dynamic raw) {
  dynamic v = raw;
  if (v is String) {
    final s = v.trim();
    if (s.isEmpty) return const [];
    try {
      v = jsonDecode(s);
    } catch (_) {
      return const [];
    }
  }
  if (v is! List) return const [];
  final out = <String>[];
  for (final e in v) {
    final id = (e ?? '').toString().trim();
    if (id.isNotEmpty && !out.contains(id)) out.add(id);
  }
  return out;
}

/// 成员显示名：name → nickname → id。
String memberDisplayName(Map<String, dynamic>? member, {String fallback = ''}) {
  if (member == null) return fallback;
  for (final k in const ['name', 'nickname', 'display_name']) {
    final v = (member[k] ?? '').toString().trim();
    if (v.isNotEmpty) return v;
  }
  final id = (member['id'] ?? '').toString().trim();
  return id.isEmpty ? fallback : id;
}

String _memberIdOf(Map<String, dynamic> m) => (m['id'] ?? '').toString().trim();

bool _isDeletedRow(Map<String, dynamic> row) {
  final d = row['deleted_at'];
  if (d == null) return false;
  final s = d.toString().trim();
  return s.isNotEmpty && s != '0' && s != 'null';
}

bool _isHiddenFlag(dynamic v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is num) return v != 0;
  final s = v.toString().trim().toLowerCase();
  return s == '1' || s == 'true';
}

/// 计算单条行程的参与情况：[participants] 是全部 trip_participants 行。
/// [viewerId] 当前查看者：隐藏名字的同行人只对本人显示真名，对其他人显示
/// 「一位家人」。统计口径（confirmedIds）与 viewerId 无关。
TripParticipation computeTripParticipation(
  Map<String, dynamic> trip,
  List<Map<String, dynamic>> participants,
  Map<String, String> memberNames, {
  String? viewerId,
}
) {
  final id = tripRowId(trip);
  final ownerId = tripOwnerIdOf(trip);
  final legacy = ownerId.isEmpty;

  // 该行程已有的 participant 行（按 member_id 索引；软删行同样占位，避免被 JSON 回退复活）。
  final rows = <String, Map<String, dynamic>>{};
  for (final p in participants) {
    if ((p['trip_id'] ?? '').toString() != id) continue;
    final mid = (p['member_id'] ?? '').toString().trim();
    if (mid.isEmpty) continue;
    rows[mid] = p;
  }

  final jsonIds = parseCompanionIds(trip['companion_ids_json']);
  final companionIds = <String>[];
  final hiddenConfirmed = <String>{};
  final offered = <String>{};
  final declined = <String>{};

  // 顺序：companion_ids_json 顺序优先，其次是 participants 里额外的成员。
  final orderedIds = <String>[
    ...jsonIds,
    for (final mid in rows.keys)
      if (!jsonIds.contains(mid)) mid,
  ];
  for (final mid in orderedIds) {
    if (mid.isEmpty || mid == ownerId) continue;
    final row = rows[mid];
    if (row == null) {
      // JSON 有而 participants 尚无行：只算「已邀请待确认」，不信任为已确认。
      offered.add(mid);
      continue;
    }
    if (_isDeletedRow(row)) continue; // 已退出/已被移出：不回退到 JSON。
    final status = normalizeTripParticipantStatus(row['status']);
    if (status == kTripParticipantOffered) {
      offered.add(mid);
    } else if (status == kTripParticipantDeclined) {
      declined.add(mid);
    } else if (_isHiddenFlag(row['hidden'])) {
      hiddenConfirmed.add(mid);
    } else if (!companionIds.contains(mid)) {
      companionIds.add(mid);
    }
  }

  final confirmed = <String>{
    if (!legacy) ownerId,
    ...companionIds,
    ...hiddenConfirmed,
  };
  final ownerRow = ownerId.isEmpty ? null : rows[ownerId];
  final ownerOptedOut = ownerRow != null &&
      !_isDeletedRow(ownerRow) &&
      normalizeTripParticipantStatus(ownerRow['status']) == kTripParticipantDeclined;
  final viewer = (viewerId ?? '').trim();
  final names = <String>[];
  // 按 orderedIds 重建显示名（未隐藏在前/隐藏者在原位置显示代称）。
  for (final mid in orderedIds) {
    if (mid.isEmpty || mid == ownerId) continue;
    if (companionIds.contains(mid)) {
      names.add(memberNames[mid] ?? mid);
    } else if (hiddenConfirmed.contains(mid)) {
      if (viewer.isNotEmpty && viewer == mid) {
        // 隐藏了名字的同行人自己看这段行程：不在「同行人」里报自己的名字（仍计入统计）。
        continue;
      } else if (names.isEmpty || names.last != kTripHiddenCompanionLabel) {
        names.add(kTripHiddenCompanionLabel);
      }
    }
  }
  final invitedIds = <String>[
    for (final mid in orderedIds)
      if (mid.isNotEmpty && mid != ownerId && offered.contains(mid)) mid,
  ];
  final invitedNames = <String>[for (final mid in invitedIds) memberNames[mid] ?? mid];
  return TripParticipation(
    ownerId: ownerId,
    legacy: legacy,
    confirmedIds: confirmed,
    companionIds: companionIds,
    companionNames: names,
    offeredIds: offered,
    declinedIds: declined,
    hiddenIds: hiddenConfirmed,
    invitedIds: invitedIds,
    invitedNames: invitedNames,
    ownerOptedOut: ownerOptedOut,
  );
}

/// 城市归一 key：省份简称 + 城市名（去掉末尾「市」）；无法命名返回 null。
String? tripCityKey(Map<String, dynamic> trip) {
  final prov = tripProvinceShort(trip);
  var city = tripCityName(trip).trim();
  if (city.length > 1 && city.endsWith('市')) city = city.substring(0, city.length - 1);
  if (prov.isEmpty && city.isEmpty) return null;
  return '$prov|$city';
}

String _cityDisplayName(String key) {
  final i = key.indexOf('|');
  final city = i < 0 ? key : key.substring(i + 1);
  if (city.isNotEmpty) return city;
  return i < 0 ? key : key.substring(0, i);
}

int? _startYear(Map<String, dynamic> trip) =>
    parseIsoDate((trip['start_date'] ?? '').toString())?.year;

class TripScopeResult {
  const TripScopeResult({
    required this.view,
    required this.year,
    required this.trips,
    required this.occurredTrips,
    required this.plannedTrips,
    required this.availableYears,
    required this.participationByTrip,
    required this.companionsByTrip,
    required this.cityKeys,
    required this.cityCount,
    required this.tripCount,
    required this.sharedCityKeys,
    required this.togetherTripIds,
    required this.togetherCount,
    required this.legacyTrips,
    required this.statMemberIds,
    this.invitations = const <TripInvitation>[],
  });

  final String view;
  final int? year;

  /// 视图 + 年份过滤后的可见行程（含计划中）。
  final List<Map<String, dynamic>> trips;

  /// [trips] 中已发生（非计划）的行程：地图与统计使用。
  final List<Map<String, dynamic>> occurredTrips;

  /// [trips] 中计划中的行程。
  final List<Map<String, dynamic>> plannedTrips;

  /// 当前视图下有行程的年份（不受年份筛选影响，倒序）。
  final List<int> availableYears;

  final Map<String, TripParticipation> participationByTrip;

  /// tripId → 已确认且未隐藏的同行家人显示名（不含 owner）。
  final Map<String, List<String>> companionsByTrip;

  /// 已发生行程的城市归一 key 集合（并集）。
  final Set<String> cityKeys;
  final int cityCount;

  /// 次数：已发生行程条数。
  final int tripCount;

  /// 都去过：统计成员各自行程城市交集（key）。
  final Set<String> sharedCityKeys;
  int get sharedCityCount => sharedCityKeys.length;

  /// 都去过城市显示名（保持稳定顺序）。
  List<String> get sharedCityNames => [for (final k in sharedCityKeys) _cityDisplayName(k)];

  /// 一起去过：同一行程同时包含全部统计成员的行程 id。
  final Set<String> togetherTripIds;
  final int togetherCount;

  /// 过滤结果里的旧数据行程（owner_id 为空，标「未标记成员」）。
  final Set<String> legacyTrips;

  /// 用于「都去过 / 一起去过」的统计成员 id。
  final Set<String> statMemberIds;

  /// 当前成员收到、尚未回应的同行邀请（不受当前视图/年份筛选影响）。
  final List<TripInvitation> invitations;

  /// 邀请别人加入后、对方还没回应的成员 id（用于编辑器的「已邀请，待对方确认」）。
  List<String> invitedIdsOf(String tripId) =>
      participationByTrip[tripId]?.invitedIds ?? const <String>[];

  List<String> invitedNamesOf(String tripId) =>
      participationByTrip[tripId]?.invitedNames ?? const <String>[];

  /// 该行程上 [memberId] 的参与状态（'confirmed' / 'offered' / 'declined'；无记录返回
  /// 空字符串）。仅覆盖当前筛选结果内的行程。
  String participantStatusOf(String tripId, String memberId) {
    final part = participationByTrip[tripId];
    if (part == null || memberId.isEmpty) return '';
    // owner 退出同行：行程仍保留、仍计入本人城市，但本人的参与状态是 declined
    //（confirmedIds 里始终含 owner，用于「我」视图与统计归属），可据此提示「重新加入同行」。
    if (part.ownerOptedOut && memberId == part.ownerId) return kTripParticipantDeclined;
    if (part.confirmedIds.contains(memberId)) return kTripParticipantConfirmed;
    if (part.offeredIds.contains(memberId)) return kTripParticipantOffered;
    if (part.declinedIds.contains(memberId)) return kTripParticipantDeclined;
    return '';
  }

  bool isInvited(String tripId, String memberId) =>
      participantStatusOf(tripId, memberId) == kTripParticipantOffered;

  bool isPlannedTrip(String tripId) => plannedTrips.any((t) => tripRowId(t) == tripId);

  bool isLegacy(String tripId) => legacyTrips.contains(tripId);

  List<String> companionsOf(String tripId) => companionsByTrip[tripId] ?? const [];
}

/// 派生入口（纯函数，不修改入参）。
TripScopeResult deriveTripScope(TripScopeFilter filter) {
  final todayRaw = filter.today ?? DateTime.now();
  final today = DateTime(todayRaw.year, todayRaw.month, todayRaw.day);
  final meIdRaw = (filter.currentMemberId ?? '').trim();
  final meId = meIdRaw.isEmpty ? null : meIdRaw;
  final view = filter.view == kTripScopeMine || filter.view == kTripScopeMembers ? filter.view : kTripScopeAll;
  final pickedIds = filter.memberIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();

  final memberNames = <String, String>{};
  for (final m in filter.members) {
    final id = _memberIdOf(m);
    if (id.isNotEmpty) memberNames[id] = memberDisplayName(m);
  }

  final byId = <String, Map<String, dynamic>>{};
  final participation = <String, TripParticipation>{};
  for (final t in filter.trips) {
    final id = tripRowId(t);
    if (id.isEmpty) continue;
    byId[id] = t;
    participation[id] = computeTripParticipation(
      t,
      filter.participants,
      memberNames,
      viewerId: meId,
    );
  }

  // 当前成员收到的待确认邀请：可见、非旧数据、owner 不是我、本人行 status=offered。
  final invitations = <TripInvitation>[];
  if (meId != null) {
    final seenInviteIds = <String>{};
    for (final t in filter.trips) {
      final id = tripRowId(t);
      final part = participation[id];
      if (part == null || !seenInviteIds.add(id)) continue;
      if (part.legacy || part.ownerId == meId) continue;
      if (!isTripVisibleTo(t, meId)) continue;
      if (!part.offeredIds.contains(meId)) continue;
      invitations.add(TripInvitation(
        trip: t,
        inviterId: part.ownerId,
        inviterName: memberNames[part.ownerId] ?? '',
      ));
    }
  }

  bool inView(Map<String, dynamic> t) {
    final id = tripRowId(t);
    final part = participation[id]!;
    if (!isTripVisibleTo(t, meId)) return false;
    switch (view) {
      case kTripScopeMine:
        if (part.legacy || meId == null) return false;
        return part.includes(meId);
      case kTripScopeMembers:
        if (part.legacy || pickedIds.isEmpty) return false;
        return part.confirmedIds.any(pickedIds.contains);
      default:
        // 全家：家庭可见（self 已被 isTripVisibleTo 按 owner 校验，这里还要排除
        // 「我的 self」——它对全家不可见，只在我的视图出现）。
        return tripVisibilityOf(t) != 'self';
    }
  }

  final viewTrips = <Map<String, dynamic>>[
    for (final t in filter.trips) if (byId.containsKey(tripRowId(t)) && inView(t)) t,
  ];
  // 同一 id 重复时只保留第一条。
  final seenIds = <String>{};
  final dedupViewTrips = <Map<String, dynamic>>[];
  for (final t in viewTrips) {
    if (seenIds.add(tripRowId(t))) dedupViewTrips.add(t);
  }

  final yearSet = <int>{};
  for (final t in dedupViewTrips) {
    final y = _startYear(t);
    if (y != null) yearSet.add(y);
  }
  final availableYears = yearSet.toList()..sort((a, b) => b.compareTo(a));

  final year = filter.year;
  final scoped = year == null
      ? dedupViewTrips
      : [for (final t in dedupViewTrips) if (_startYear(t) == year) t];

  final occurred = <Map<String, dynamic>>[];
  final planned = <Map<String, dynamic>>[];
  for (final t in scoped) {
    if (isTripPlanned(t, today)) {
      planned.add(t);
    } else {
      occurred.add(t);
    }
  }

  // 统计成员集合。
  final Set<String> statIds;
  switch (view) {
    case kTripScopeMine:
      statIds = {if (meId != null) meId};
      break;
    case kTripScopeMembers:
      statIds = pickedIds;
      break;
    default:
      statIds = {
        for (final m in filter.members)
          if (_memberIdOf(m).isNotEmpty) _memberIdOf(m),
        if (meId != null) meId,
      };
  }

  // 已发生、可见、非旧数据、年份匹配的行程（统计成员口径）。
  bool occurredInScopeForMembers(Map<String, dynamic> t) {
    final part = participation[tripRowId(t)]!;
    if (part.legacy) return false;
    if (!isTripVisibleTo(t, meId)) return false;
    if (isTripPlanned(t, today)) return false;
    if (year != null && _startYear(t) != year) return false;
    return true;
  }

  final memberCities = <String, Set<String>>{
    for (final m in statIds) m: <String>{},
  };
  final togetherIds = <String>{};
  for (final t in filter.trips) {
    final id = tripRowId(t);
    final part = participation[id];
    if (part == null) continue;
    if (!occurredInScopeForMembers(t)) continue;
    final key = tripCityKey(t);
    for (final m in statIds) {
      if (part.includes(m) && key != null) memberCities[m]!.add(key);
    }
    // 「一起」至少要有两位确认同行人：自己独自的行程不算一起去过（单人视图时即
    // 「有同行人的行程数」；多人视图时仍等价于「同时含所选全部成员」）。
    // owner 退出同行（ownerOptedOut）后不再算作同行人，但其城市/行程仍归本人。
    final companionSet = part.ownerOptedOut
        ? (part.confirmedIds.where((m) => m != part.ownerId).toSet())
        : part.confirmedIds;
    if (statIds.isNotEmpty && companionSet.length >= 2 && statIds.every(companionSet.contains)) {
      togetherIds.add(id);
    }
  }

  Set<String> shared = <String>{};
  if (statIds.isNotEmpty) {
    final first = memberCities[statIds.first]!;
    shared = {
      for (final k in first)
        if (statIds.every((m) => memberCities[m]!.contains(k))) k,
    };
  }

  final cityKeys = <String>{};
  for (final t in occurred) {
    final k = tripCityKey(t);
    if (k != null) cityKeys.add(k);
  }

  final companionsByTrip = <String, List<String>>{
    for (final t in scoped) tripRowId(t): participation[tripRowId(t)]!.companionNames,
  };
  final legacyTrips = <String>{
    for (final t in scoped)
      if (participation[tripRowId(t)]!.legacy) tripRowId(t),
  };

  return TripScopeResult(
    view: view,
    year: year,
    trips: scoped,
    occurredTrips: occurred,
    plannedTrips: planned,
    availableYears: availableYears,
    participationByTrip: {
      for (final t in scoped) tripRowId(t): participation[tripRowId(t)]!,
    },
    companionsByTrip: companionsByTrip,
    cityKeys: cityKeys,
    cityCount: cityKeys.length,
    tripCount: occurred.length,
    sharedCityKeys: shared,
    togetherTripIds: togetherIds,
    togetherCount: togetherIds.length,
    legacyTrips: legacyTrips,
    statMemberIds: statIds,
    invitations: invitations,
  );
}

/// 供页面/回忆弹层复用：某条可见行程的回忆（trip_id 匹配、剔除软删、created_at 倒序）。
List<Map<String, dynamic>> visibleTripMemories(
  List<Map<String, dynamic>> memories, {
  required String tripId,
}) {
  final out = <Map<String, dynamic>>[];
  for (final m in memories) {
    if ((m['trip_id'] ?? '').toString() != tripId) continue;
    final d = m['deleted_at'];
    if (d != null && d.toString().trim().isNotEmpty && d.toString().trim() != '0') continue;
    out.add(m);
  }
  out.sort((a, b) {
    final ca = (a['created_at'] ?? '').toString();
    final cb = (b['created_at'] ?? '').toString();
    final byCreated = cb.compareTo(ca);
    if (byCreated != 0) return byCreated;
    return (b['id'] ?? '').toString().compareTo((a['id'] ?? '').toString());
  });
  return out;
}

/// 首页与行动周视图包含抵达当日和跨日行程的最后一天。
bool homeTripOnDay(Map<String,dynamic> row,DateTime day){
  if(row['deleted_at']!=null||row['is_deleted']==true)return false;
  final start=parseIsoDate((row['start_date']??'').toString());
  if(start==null)return false;
  final end=parseIsoDate((row['end_date']??'').toString())??start;
  final date=DateTime(day.year,day.month,day.day);
  return !date.isBefore(start)&&!date.isAfter(end);
}
