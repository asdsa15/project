// ignore_for_file: deprecated_member_use
// 家庭空闲（E1）客户端支撑：数据模型、API 封装、格式化与通用小组件。
//
// 只使用 /api/family-availability 返回的最小忙闲/邀请数据：
// 不读取、不展示、不缓存班次名称、备注、单位等私密信息，也不展示 shift 指纹。

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../../theme/tokens.dart';

// ---------------------------------------------------------------------------
// JSON 读取工具（全部宽容 null / 类型漂移）
// ---------------------------------------------------------------------------

Map<String, dynamic> _asMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map((key, v) => MapEntry(key.toString(), v));
  }
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _asMapList(Object? value) {
  if (value is List) {
    return value
        .whereType<Map>()
        .map((e) => e.map((key, v) => MapEntry(key.toString(), v)))
        .toList(growable: false);
  }
  return const <Map<String, dynamic>>[];
}

List<String> _asStringList(Object? value) {
  if (value is List) {
    return value
        .where((e) => e != null)
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }
  return const <String>[];
}

String _asString(Object? value, [String fallback = '']) {
  final s = value?.toString().trim() ?? '';
  return s.isEmpty ? fallback : s;
}

String? _asOptionalString(Object? value) {
  final s = value?.toString().trim() ?? '';
  return s.isEmpty ? null : s;
}

int _asInt(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is num) return value.round();
  return int.tryParse(value?.toString() ?? '') ?? fallback;
}

bool _asBool(Object? value) {
  if (value is bool) return value;
  final s = value?.toString().toLowerCase();
  return s == 'true' || s == '1';
}

/// 把接口/网络异常转成可直接展示的中文提示。
String faErrorText(Object error) {
  if (error is ApiException) {
    final msg = error.message.trim();
    if (msg.isNotEmpty) return msg;
    return '请求失败（${error.statusCode}）';
  }
  if (error is TimeoutException) return '请求超时，请稍后重试';
  return '网络异常，请检查连接后重试';
}

// ---------------------------------------------------------------------------
// 格式化
// ---------------------------------------------------------------------------

String _pad2(int n) => n.toString().padLeft(2, '0');

/// `DateTime` → `YYYY-MM-DD`（本地日期）。
String faYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${_pad2(d.month)}-${_pad2(d.day)}';

/// 仅保留日期（本地零点）。
DateTime faDateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// `TimeOfDay` → `HH:mm`（24 小时制）。
String faHm(TimeOfDay t) => '${_pad2(t.hour)}:${_pad2(t.minute)}';

int faMinutesOf(TimeOfDay t) => t.hour * 60 + t.minute;

const List<String> _faWeekdays = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

/// `YYYY-MM-DD` → 周一…周日；无法解析时返回空串。
String faWeekday(String ymd) {
  final d = DateTime.tryParse(ymd);
  if (d == null) return '';
  return _faWeekdays[(d.weekday - 1) % 7];
}

/// `YYYY-MM-DD` → `MM-DD`；无法解析时原样返回（用于紧凑的忙碌时间段标签）。
String faShortDate(String ymd) {
  final d = DateTime.tryParse(ymd);
  if (d == null) return ymd;
  return '${_pad2(d.month)}-${_pad2(d.day)}';
}

/// `2027-01-02 周六`。
String faDateWithWeekday(String ymd) {
  final w = faWeekday(ymd);
  return w.isEmpty ? ymd : '$ymd $w';
}

/// 15 → `15 分钟`；60 → `1 小时`；90 → `1 小时 30 分钟`。
String faDuration(int minutes) {
  if (minutes <= 0) return '0 分钟';
  final h = minutes ~/ 60;
  final m = minutes % 60;
  if (h == 0) return '$m 分钟';
  if (m == 0) return '$h 小时';
  return '$h 小时 $m 分钟';
}

/// 30 → `30 分钟`；60 → `1 小时`；90 → `1.5 小时`（用于紧凑选项/标签）。
String faDurationCompact(int minutes) {
  if (minutes < 60) return '$minutes 分钟';
  final h = minutes / 60;
  return h == h.roundToDouble()
      ? '${h.round()} 小时'
      : '${h.toStringAsFixed(1)} 小时';
}

/// 每日可用时段：两个都缺省时按全天处理。
String faWindowLabel(String? earliest, String? latest) {
  final e = (earliest ?? '').trim();
  final l = (latest ?? '').trim();
  if (e.isEmpty && l.isEmpty) return '全天';
  return '${e.isEmpty ? '00:00' : e}–${l.isEmpty ? '24:00' : l}';
}

String faPollStatusLabel(String status) {
  switch (status) {
    case 'open':
      return '征集中';
    case 'selected':
      return '已定时段';
    case 'cancelled':
      return '已取消';
    default:
      return '进行中';
  }
}

Color faPollStatusColor(String status) {
  switch (status) {
    case 'open':
      return kMist;
    case 'selected':
      return kSuccess;
    case 'cancelled':
      return const Color(0xFF8A8F98);
    default:
      return kMist;
  }
}

String faInvitationStatusLabel(String status, {bool needsReconfirm = false}) {
  if (status == 'accepted' && needsReconfirm) return '需重新确认';
  switch (status) {
    case 'pending':
      return '待确认';
    case 'accepted':
      return '已接受';
    case 'declined':
      return '已拒绝';
    case 'cancelled':
      return '已取消';
    default:
      return '未知状态';
  }
}

Color faInvitationStatusColor(String status, {bool needsReconfirm = false}) {
  if (status == 'accepted' && needsReconfirm) return kWarning;
  switch (status) {
    case 'pending':
      return const Color(0xFFB7791F);
    case 'accepted':
      return kSuccess;
    case 'declined':
      return kDanger;
    case 'cancelled':
      return const Color(0xFF8A8F98);
    default:
      return const Color(0xFF8A8F98);
  }
}

/// 参与同意状态（仅本人确认后才计入共同空闲）。
String faConsentStatusLabel(String status) {
  switch (status) {
    case 'granted':
      return '已同意参与';
    case 'pending':
      return '待本人同意';
    case 'revoked':
      return '已撤回同意';
    case 'inactive':
      return '账号已停用';
    case 'not_participant':
      return '未参与';
    default:
      return '未同意';
  }
}

Color faConsentStatusColor(String status) {
  switch (status) {
    case 'granted':
      return kSuccess;
    case 'pending':
      return const Color(0xFFB7791F);
    case 'revoked':
      return kWarning;
    default:
      return const Color(0xFF8A8F98);
  }
}

// ---------------------------------------------------------------------------
// 数据模型
// ---------------------------------------------------------------------------

/// 服务端返回的 `{date, start, end}` 忙/闲区间（仅时刻，不含任何班次详情）。
class FaTimeRange {
  const FaTimeRange({
    required this.date,
    required this.start,
    required this.end,
  });

  final String date;
  final String start;
  final String end;

  factory FaTimeRange.fromJson(Map<String, dynamic> json) => FaTimeRange(
    date: _asString(json['date']),
    start: _asString(json['start']),
    end: _asString(json['end']),
  );

  String get label => '$start–$end';
}

class FaSlot {
  const FaSlot({
    required this.id,
    required this.date,
    required this.start,
    required this.end,
    required this.startAt,
    required this.endAt,
    required this.startMinutes,
    required this.endMinutes,
    required this.durationMinutes,
    required this.participantCount,
    required this.status,
  });

  final String id;
  final String date;
  final String start;
  final String end;
  final String startAt;
  final String endAt;
  final int startMinutes;
  final int endMinutes;
  final int durationMinutes;
  final int participantCount;
  final String status;

  factory FaSlot.fromJson(Map<String, dynamic> json) {
    final start = _asString(json['start']);
    final end = _asString(json['end']);
    final startMinutes = _asInt(json['start_minutes'], _hmToMinutes(start));
    final endMinutes = _asInt(json['end_minutes'], _hmToMinutes(end));
    var duration = _asInt(json['duration_minutes']);
    if (duration <= 0 && endMinutes > startMinutes) {
      duration = endMinutes - startMinutes;
    }
    return FaSlot(
      id: _asString(json['id']),
      date: _asString(json['date']),
      start: start,
      end: end,
      startAt: _asString(json['start_at']),
      endAt: _asString(json['end_at']),
      startMinutes: startMinutes,
      endMinutes: endMinutes,
      durationMinutes: duration,
      participantCount: _asInt(json['participant_count']),
      status: _asString(json['status'], 'candidate'),
    );
  }

  String get timeLabel => '$start–$end';

  /// `2027-01-02 周六 14:00–15:00`。
  String get dateTimeLabel => '${faDateWithWeekday(date)} $timeLabel';
}

int _hmToMinutes(String hm) {
  final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(hm.trim());
  if (m == null) return 0;
  return int.parse(m.group(1)!) * 60 + int.parse(m.group(2)!);
}

class FaInvitation {
  const FaInvitation({
    required this.id,
    required this.memberId,
    required this.status,
    required this.respondedAt,
    required this.needsReconfirm,
  });

  final String id;
  final String memberId;
  final String status;
  final String? respondedAt;
  final bool needsReconfirm;

  factory FaInvitation.fromJson(Map<String, dynamic> json) => FaInvitation(
    id: _asString(json['id']),
    memberId: _asString(json['member_id']),
    status: _asString(json['status'], 'pending'),
    respondedAt: _asOptionalString(json['responded_at']),
    needsReconfirm: _asBool(json['needs_reconfirm']),
  );

  bool get isAccepted => status == 'accepted';
  bool get isPending => status == 'pending';
  bool get isDeclined => status == 'declined';
  bool get isCancelled => status == 'cancelled';
}

class FaPoll {
  const FaPoll({
    required this.id,
    required this.creatorId,
    required this.title,
    required this.dateFrom,
    required this.dateTo,
    required this.durationMinutes,
    required this.earliestTime,
    required this.latestTime,
    required this.status,
    required this.selectedSlotId,
    required this.memberIds,
    required this.role,
    required this.participantCount,
    required this.selectedSlot,
    required this.myInvitation,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String creatorId;
  final String title;
  final String dateFrom;
  final String dateTo;
  final int durationMinutes;
  final String? earliestTime;
  final String? latestTime;
  final String status;
  final String? selectedSlotId;
  final List<String> memberIds;
  final String role;
  final int participantCount;
  final FaSlot? selectedSlot;
  final FaInvitation? myInvitation;
  final String createdAt;
  final String updatedAt;

  factory FaPoll.fromJson(Map<String, dynamic> json) {
    final rawSlot = json['selected_slot'];
    final rawMine = json['my_invitation'];
    final memberIds = _asStringList(json['member_ids']);
    return FaPoll(
      id: _asString(json['id']),
      creatorId: _asString(json['creator_id']),
      title: _asString(json['title']),
      dateFrom: _asString(json['date_from']),
      dateTo: _asString(json['date_to']),
      durationMinutes: _asInt(json['duration_minutes']),
      earliestTime: _asOptionalString(json['earliest_time']),
      latestTime: _asOptionalString(json['latest_time']),
      status: _asString(json['status'], 'open'),
      selectedSlotId: _asOptionalString(json['selected_slot_id']),
      memberIds: memberIds,
      role: _asString(json['role'], 'participant'),
      participantCount: _asInt(json['participant_count'], memberIds.length),
      selectedSlot: rawSlot is Map ? FaSlot.fromJson(_asMap(rawSlot)) : null,
      myInvitation: rawMine is Map
          ? FaInvitation.fromJson(_asMap(rawMine))
          : null,
      createdAt: _asString(json['created_at']),
      updatedAt: _asString(json['updated_at']),
    );
  }

  bool get isCreator => role == 'creator';
  bool get isCancelled => status == 'cancelled';
  bool get isOpen => status == 'open';
  bool get isSelected => status == 'selected';

  String get displayTitle => title.trim().isEmpty ? '家庭空闲约定' : title.trim();
}

/// 参与成员的时间可见性：`known` 才带 busy/free；`unknown` 不含任何区间。
class FaMemberAvailability {
  const FaMemberAvailability({
    required this.memberId,
    required this.name,
    required this.participant,
    required this.consentStatus,
    required this.availability,
    required this.shareCourses,
    required this.shareEvents,
    required this.busy,
    required this.free,
  });

  final String memberId;
  final String name;
  final bool participant;
  final String consentStatus;
  final String availability;
  final bool shareCourses;
  final bool shareEvents;
  final List<FaTimeRange> busy;
  final List<FaTimeRange> free;

  factory FaMemberAvailability.fromJson(Map<String, dynamic> json) =>
      FaMemberAvailability(
        memberId: _asString(json['member_id']),
        name: _asString(json['name']),
        participant: _asBool(json['participant']),
        consentStatus: _asString(
          json['consent_status'],
          _asBool(json['participant']) ? 'pending' : 'not_participant',
        ),
        availability: _asString(json['availability'], 'unknown'),
        shareCourses: _asBool(json['share_courses']),
        shareEvents: _asBool(json['share_events']),
        busy: _asMapList(json['busy'])
            .map(FaTimeRange.fromJson)
            .toList(growable: false),
        free: _asMapList(json['free'])
            .map(FaTimeRange.fromJson)
            .toList(growable: false),
      );

  bool get isKnown => availability == 'known';
  bool get isGranted => consentStatus == 'granted';
  String get displayName => name.trim().isEmpty ? '家人' : name.trim();
}

/// 共同空闲交集（仅发起人或已同意参与的本人可见）。未知时不带任何区间。
class FaIntersection {
  const FaIntersection({
    required this.availability,
    required this.knownParticipantCount,
    required this.busy,
    required this.free,
  });

  final String availability;
  final int knownParticipantCount;
  final List<FaTimeRange> busy;
  final List<FaTimeRange> free;

  factory FaIntersection.fromJson(Map<String, dynamic> json) => FaIntersection(
    availability: _asString(json['availability'], 'unknown'),
    knownParticipantCount: _asInt(json['known_participant_count']),
    busy: _asMapList(json['busy'])
        .map(FaTimeRange.fromJson)
        .toList(growable: false),
    free: _asMapList(json['free'])
        .map(FaTimeRange.fromJson)
        .toList(growable: false),
  );

  bool get isKnown => availability == 'known';
}

class FaSelected {
  const FaSelected({
    required this.slot,
    required this.invitations,
    required this.myInvitation,
    required this.needsReconfirmCount,
  });

  final FaSlot slot;
  final List<FaInvitation> invitations;
  final FaInvitation? myInvitation;
  final int needsReconfirmCount;

  factory FaSelected.fromJson(Map<String, dynamic> json) {
    final rawMine = json['my_invitation'];
    return FaSelected(
      slot: FaSlot.fromJson(_asMap(json['slot'])),
      invitations: _asMapList(json['invitations'])
          .map(FaInvitation.fromJson)
          .toList(growable: false),
      myInvitation: rawMine is Map
          ? FaInvitation.fromJson(_asMap(rawMine))
          : null,
      needsReconfirmCount: _asInt(json['needs_reconfirm_count']),
    );
  }
}

class FaPollDetail {
  const FaPollDetail({
    required this.poll,
    required this.members,
    required this.intersection,
    required this.candidates,
    required this.selected,
  });

  final FaPoll poll;
  final List<FaMemberAvailability> members;
  final FaIntersection? intersection;
  final List<FaSlot> candidates;
  final FaSelected? selected;

  factory FaPollDetail.fromJson(Map<String, dynamic> json) {
    final rawSelected = json['selected'];
    final rawIntersection = json['intersection'];
    return FaPollDetail(
      poll: FaPoll.fromJson(_asMap(json['poll'])),
      members: _asMapList(json['members'])
          .map(FaMemberAvailability.fromJson)
          .toList(growable: false),
      intersection: rawIntersection is Map
          ? FaIntersection.fromJson(_asMap(rawIntersection))
          : null,
      candidates: _asMapList(json['candidates'])
          .map(FaSlot.fromJson)
          .toList(growable: false),
      selected: rawSelected is Map
          ? FaSelected.fromJson(_asMap(rawSelected))
          : null,
    );
  }

  FaMemberAvailability? memberById(String id) {
    if (id.isEmpty) return null;
    for (final m in members) {
      if (m.memberId == id) return m;
    }
    return null;
  }
}

class FaProposeOutcome {
  const FaProposeOutcome({
    required this.candidateCount,
    required this.knownParticipantCount,
    required this.unknownParticipantCount,
  });

  final int candidateCount;
  final int knownParticipantCount;
  final int unknownParticipantCount;

  factory FaProposeOutcome.fromJson(Map<String, dynamic> json) =>
      FaProposeOutcome(
        candidateCount: _asMapList(json['candidates']).length,
        knownParticipantCount: _asInt(json['known_participant_count']),
        unknownParticipantCount: _asInt(json['unknown_participant_count']),
      );
}

// ---------------------------------------------------------------------------
// API 封装（统一走 AppState.client.requestJson）
// ---------------------------------------------------------------------------

class FamilyAvailabilityApi {
  FamilyAvailabilityApi(this.state);

  final AppState state;

  static const String _base = '/api/family-availability';

  Future<Map<String, dynamic>> _get(String path) =>
      state.client.requestJson('GET', '$_base$path');

  Future<Map<String, dynamic>> _post(
    String path, [
    Map<String, dynamic>? body,
  ]) => state.client.requestJson(
    'POST',
    '$_base$path',
    body: body ?? const <String, dynamic>{},
  );

  String _enc(String segment) => Uri.encodeComponent(segment);

  Future<List<FaPoll>> listPolls() async {
    final res = await _get('/polls');
    return _asMapList(res['polls'])
        .map(FaPoll.fromJson)
        .toList(growable: false);
  }

  Future<FaPollDetail> getPoll(String pollId) async {
    final res = await _get('/polls/${_enc(pollId)}');
    return FaPollDetail.fromJson(res);
  }

  Future<FaPoll> createPoll({
    required String title,
    required List<String> memberIds,
    required String dateFrom,
    required String dateTo,
    required int durationMinutes,
    String? earliestTime,
    String? latestTime,
  }) async {
    final body = <String, dynamic>{
      'title': title,
      'member_ids': memberIds,
      'date_from': dateFrom,
      'date_to': dateTo,
      'duration_minutes': durationMinutes,
      'earliest_time': ?earliestTime,
      'latest_time': ?latestTime,
    };
    final res = await _post('/polls', body);
    return FaPoll.fromJson(_asMap(res['poll']));
  }

  Future<FaProposeOutcome> propose(String pollId) async {
    final res = await _post('/polls/${_enc(pollId)}/propose');
    return FaProposeOutcome.fromJson(res);
  }

  Future<void> chooseSlot(String pollId, String candidateId) async {
    await _post('/polls/${_enc(pollId)}/choose', <String, dynamic>{
      'candidate_id': candidateId,
    });
  }

  Future<void> respond(String invitationId, String action) async {
    await _post('/invitations/${_enc(invitationId)}/respond', <String, dynamic>{
      'action': action,
    });
  }

  /// 仅本人可确认 / 撤回参与；`shareCourses` / `shareEvents` 仅在同意时可选开启。
  Future<void> setConsent(
    String pollId, {
    required bool grant,
    bool? shareCourses,
    bool? shareEvents,
  }) async {
    final body = <String, dynamic>{
      'action': grant ? 'grant' : 'revoke',
      if (grant && shareCourses != null) 'share_courses': shareCourses,
      if (grant && shareEvents != null) 'share_events': shareEvents,
    };
    await _post('/polls/${_enc(pollId)}/consent', body);
  }

  Future<void> cancelSlot(String pollId, String slotId) async {
    await _post('/polls/${_enc(pollId)}/slots/${_enc(slotId)}/cancel');
  }

  Future<void> cancelPoll(String pollId) async {
    await _post('/polls/${_enc(pollId)}/cancel');
  }
}

// ---------------------------------------------------------------------------
// 通用小组件
// ---------------------------------------------------------------------------

/// 统一卡片（Material 3，沿用 LifeOS 大圆角/暖白表面）。
class FaCard extends StatelessWidget {
  const FaCard({
    super.key,
    required this.child,
    this.onTap,
    this.padding = const EdgeInsets.all(16),
    this.color,
    this.borderColor,
  });

  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kRadiusCard),
      side: BorderSide(
        color: borderColor ?? cs.outlineVariant.withValues(alpha: 0.45),
      ),
    );
    final padded = Padding(padding: padding, child: child);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: color ?? cs.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: shape,
      child: onTap == null ? padded : InkWell(onTap: onTap, child: padded),
    );
  }
}

class FaStatusChip extends StatelessWidget {
  const FaStatusChip({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              height: 1.25,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// 提示/警示条：仅展示说明文案，不含任何班次细节。
class FaNotice extends StatelessWidget {
  const FaNotice({
    super.key,
    required this.icon,
    required this.text,
    this.color,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String text;
  final Color? color;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final c = color ?? cs.primary;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.withValues(alpha: 0.20)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(icon, size: 19, color: c),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: cs.onSurface, height: 1.45),
                ),
              ),
            ],
          ),
          if (actionLabel != null && onAction != null)
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: TextButton(
                  onPressed: onAction,
                  style: TextButton.styleFrom(
                    foregroundColor: c,
                    visualDensity: VisualDensity.compact,
                  ),
                  child: Text(actionLabel!),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 加载失败态（整页或内嵌）。
class FaErrorView extends StatelessWidget {
  const FaErrorView({super.key, required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.cloud_off_rounded, size: 46, color: cs.outline),
            const SizedBox(height: 12),
            Text(
              '加载失败',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: cs.onSurfaceVariant, height: 1.45),
            ),
            if (onRetry != null) ...<Widget>[
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('重试'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 参与成员头像（首字圆头像；避免额外网络图片请求）。
class FaInitialAvatar extends StatelessWidget {
  const FaInitialAvatar({super.key, required this.name, this.radius = 18});

  final String name;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final trimmed = name.trim();
    final ch = trimmed.isEmpty ? '家' : String.fromCharCode(trimmed.runes.first);
    return Container(
      width: radius * 2,
      height: radius * 2,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        shape: BoxShape.circle,
      ),
      child: Text(
        ch,
        style: TextStyle(
          fontSize: (radius * 0.82).clamp(11.0, 22.0),
          fontWeight: FontWeight.w700,
          color: cs.onPrimaryContainer,
        ),
      ),
    );
  }
}
