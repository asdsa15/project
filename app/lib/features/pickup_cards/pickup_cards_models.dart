// ignore_for_file: deprecated_member_use
// 家庭代取状态卡 · 纯数据模型与展示投影。
//
// 安全约束：本文件只读取服务端共享卡的安全字段（title / station / pickup_by / note 等），
// 绝不读取或展示 packages 的 pickup_code、tracking_no、phone 等取件凭证字段。
// 这里仍保留一层客户端“防漏”投影：即使服务端字段意外夹带凭证关键词、手机号或长数字，
// 标题/驿站/备注也会被隐藏，绝不进入家庭共享视图。

import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../theme/tokens.dart';

/// 四个角色筛选标签，顺序与页面 TabBar 一致。
enum PickupCardFilter {
  all('全部', 'all'),
  open('待接手', 'open'),
  owner('我家的', 'owner'),
  assignee('我接手的', 'assignee');

  const PickupCardFilter(this.label, this.role);

  final String label;
  final String role;
}

/// 代取卡动作；[segment] 是 `/api/pickup-cards/:id/<segment>` 的路径片段。
enum PickupCardAction {
  accept('accept'),
  feedback('feedback'),
  urge('urge'),
  withdraw('withdraw'),
  selfPickup('self-pickup'),
  confirm('confirm'),
  close('close');

  const PickupCardAction(this.segment);

  final String segment;
}

// ---------------------------------------------------------------------------
// 安全文本投影
// ---------------------------------------------------------------------------

// 与 server/src/lib/pickup-cards.ts 的 containsPickupSecret 对齐：
// 关键词（允许中间有空白）、英文提货词、联系方式、手机号、长数字串、带分隔符的编码、
// 字母数字混合编码、4 位及以上连续数字都视为凭证。宁可多隐藏，不可漏发。
final RegExp _credentialKeyword = RegExp(
  r'取\s*件\s*密\s*码|取\s*货\s*密\s*码|取\s*件\s*口\s*令|取\s*件\s*凭\s*证|'
  r'取\s*件\s*码|取\s*货\s*码|提\s*货\s*码|提\s*货\s*号|开\s*柜\s*码|'
  r'取\s*件\s*号|取\s*货\s*号|验\s*证\s*码|验\s*校\s*码|运\s*单\s*号|'
  r'快\s*递\s*单\s*号|物\s*流\s*单\s*号|凭\s*码|密\s*码|口\s*令|单\s*号|'
  r'pickup\s*(?:code|password)|tracking\s*(?:no\.?|number)?|waybill\s*(?:no\.?|number)?',
  caseSensitive: false,
);
final RegExp _contactClause = RegExp(
  r'(?:手机号码|手机号|联系电话|联系方式)\s*(?:为|是)?\s*[:：]?[^，,。.;；!！?？\n]*',
);
final RegExp _phoneLike = RegExp(r'(?:\+?86[\s-]?)?1[3-9]\d(?:[\s-]?\d){9}');
final RegExp _longDigitSeq = RegExp(r'\d(?:[\s-]?\d){6,}');
final RegExp _structuredCode = RegExp(
  r'\b(?=[A-Za-z0-9\s\-–—]*\d)[A-Za-z0-9]{1,4}(?:\s*[-–—]\s*[A-Za-z0-9]{1,6}){1,3}\b',
);
final RegExp _mixedAlnum = RegExp(
  r'\b(?=[A-Za-z0-9]*[A-Za-z])(?=[A-Za-z0-9]*\d)[A-Za-z0-9]{6,}\b',
);
final RegExp _longDigits = RegExp(r'\d{4,}');

/// NFKC 的轻量等价：全角 ASCII → 半角，去掉零宽字符，全角空格 → 普通空格。
String _normalizePickupScan(String raw) {
  final buffer = StringBuffer();
  for (final rune in raw.runes) {
    if (rune == 0x200B || rune == 0x200C || rune == 0x200D || rune == 0x2060 || rune == 0xFEFF) {
      continue;
    }
    if (rune == 0x3000) {
      buffer.write(' ');
    } else if (rune >= 0xFF01 && rune <= 0xFF5E) {
      buffer.writeCharCode(rune - 0xFEE0);
    } else {
      buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

/// 是否可能包含取件凭证（关键词 / 手机号 / 长串数字）。
bool containsPickupCredential(String? text) {
  final value = _normalizePickupScan((text ?? '').trim());
  if (value.isEmpty) return false;
  return _credentialKeyword.hasMatch(value) ||
      _contactClause.hasMatch(value) ||
      _phoneLike.hasMatch(value) ||
      _longDigitSeq.hasMatch(value) ||
      _structuredCode.hasMatch(value) ||
      _mixedAlnum.hasMatch(value) ||
      _longDigits.hasMatch(value) ||
      // 去掉空白后再扫一遍，覆盖关键词被拆开的写法（如“取 件 码”）。
      _credentialKeyword.hasMatch(value.replaceAll(RegExp(r'\s+'), ''));
}

/// 共享卡标题的安全兜底：空或疑似凭证时使用通用标题。
String safeSharedTitle(String? raw) {
  final value = (raw ?? '').trim();
  if (value.isEmpty || containsPickupCredential(value)) return '代取包裹';
  return value;
}

/// 共享卡驿站简称的安全兜底：空或疑似凭证时不展示。
String? safeSharedStation(String? raw) {
  final value = (raw ?? '').trim();
  if (value.isEmpty || containsPickupCredential(value)) return null;
  return value;
}

/// 共享卡备注的安全兜底：空或疑似凭证时不展示。
String? safeSharedNote(String? raw) {
  final value = (raw ?? '').trim();
  if (value.isEmpty || containsPickupCredential(value)) return null;
  return value;
}

/// 发起代取时的备注校验：不合规就不提交，服务端还会再脱敏一次。
String? pickupNoteProblem(String? raw) {
  final value = (raw ?? '').trim();
  if (value.isEmpty) return null;
  if (containsPickupCredential(value)) {
    return '备注可能包含取件码、手机号或长串数字，请删除后再保存。';
  }
  if (value.length > 120) return '备注最多 120 个字。';
  return null;
}

// ---------------------------------------------------------------------------
// JSON 解析辅助
// ---------------------------------------------------------------------------

Map<String, dynamic> pickupMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _pickupMapList(Object? value) {
  if (value is! List) return const <Map<String, dynamic>>[];
  return value.whereType<Map>().map(pickupMap).toList(growable: false);
}

String _str(Object? value) => value == null ? '' : value.toString();

String? _optStr(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

int _int(Object? value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

bool _bool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  final text = _str(value).toLowerCase();
  return text == 'true' || text == '1';
}

// ---------------------------------------------------------------------------
// 时间与状态文案
// ---------------------------------------------------------------------------

String _two(int value) => value.toString().padLeft(2, '0');

const List<String> _weekdays = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

DateTime? _parseLocal(Object? iso) {
  final text = _optStr(iso);
  if (text == null) return null;
  return DateTime.tryParse(text)?.toLocal();
}

/// 列表用的相对截止时间：今天 / 明天 / 昨天 HH:mm，否则 M月d日 HH:mm。
String formatPickupDeadlineShort(String? iso, {DateTime? now}) {
  final deadline = _parseLocal(iso);
  if (deadline == null) return '截止时间待确认';
  final current = (now ?? DateTime.now()).toLocal();
  final today = DateTime(current.year, current.month, current.day);
  final day = DateTime(deadline.year, deadline.month, deadline.day);
  final diff = day.difference(today).inDays;
  final hm = '${_two(deadline.hour)}:${_two(deadline.minute)}';
  if (diff == 0) return '今天 $hm';
  if (diff == 1) return '明天 $hm';
  if (diff == -1) return '昨天 $hm';
  if (deadline.year == today.year) return '${deadline.month}月${deadline.day}日 $hm';
  return '${deadline.year}年${deadline.month}月${deadline.day}日 $hm';
}

/// 详情/预览用的完整截止时间：M月d日 周X HH:mm（跨年带年份）。
String formatPickupDeadlineLong(DateTime deadline, {DateTime? now}) {
  final local = deadline.toLocal();
  final current = (now ?? DateTime.now()).toLocal();
  final yearPrefix = local.year == current.year ? '' : '${local.year}年';
  final weekday = _weekdays[local.weekday - 1];
  return '$yearPrefix${local.month}月${local.day}日 $weekday '
      '${_two(local.hour)}:${_two(local.minute)}';
}

String formatPickupDeadlineLongFromIso(String? iso, {DateTime? now}) {
  final deadline = _parseLocal(iso);
  if (deadline == null) return '截止时间待确认';
  return formatPickupDeadlineLong(deadline, now: now);
}

String formatPickupDateOnly(DateTime value) =>
    '${value.year}年${value.month}月${value.day}日 ${_weekdays[value.weekday - 1]}';

String formatPickupTimeOnly(DateTime value) =>
    '${_two(value.hour)}:${_two(value.minute)}';

bool isPickupDeadlineOverdue(String? iso, {DateTime? now}) {
  final deadline = _parseLocal(iso);
  if (deadline == null) return false;
  return deadline.isBefore(now ?? DateTime.now());
}

String pickupStatusLabel(PickupCard card) {
  switch (card.status) {
    case 'open':
      return '待接手';
    case 'accepted':
      return '已接手';
    case 'picked_up':
      return card.isOwner ? '待确认取件' : '已取件';
    case 'closed':
      if (card.closeReason == 'owner_confirmed' ||
          card.closeReason == 'logistics_delivered') {
        return '已确认';
      }
      return '已关闭';
    case 'withdrawn':
      return '已撤回';
    case 'expired':
      return '已过期';
    default:
      return '已关闭';
  }
}

Color pickupStatusColor(PickupCard card) {
  switch (card.status) {
    case 'open':
      return kMist;
    case 'accepted':
      return kWarning;
    case 'picked_up':
      return card.isOwner ? kWarning : kSuccess;
    case 'closed':
      if (card.closeReason == 'owner_confirmed' ||
          card.closeReason == 'logistics_delivered') {
        return kSuccess;
      }
      return kMist;
    case 'withdrawn':
      return kMist;
    case 'expired':
      return kDanger;
    default:
      return kMist;
  }
}

String pickupCloseReasonLabel(String? reason) {
  switch (reason) {
    case 'owner_confirmed':
      return '货主已确认收到';
    case 'logistics_delivered':
      return '物流显示已签收';
    case 'self_pickup':
      return '货主改为自取';
    case 'owner_closed':
      return '货主已结束代取';
    case 'expired':
      return '已超过取件截止时间';
    default:
      return '代取卡已结束';
  }
}

String pickupPackageStatusLabel(String? status) {
  switch (status) {
    case 'in_transit':
      return '运输中';
    case 'pickup':
      return '待取件';
    case 'delivered':
      return '已签收';
    default:
      return '状态未知';
  }
}

String pickupStatusHint(PickupCard card) {
  final assignee = card.assigneeName?.trim();
  switch (card.status) {
    case 'open':
      if (card.isOwner) return '等待家人接手。取件凭证仍只保留在本地，不随卡片共享。';
      if (card.canAccept) return '接手后其他家人不能再接手；取到包裹后请回来点“我取到了”。';
      return '正在等待家人接手。';
    case 'accepted':
      if (card.isOwner) {
        return assignee != null && assignee.isNotEmpty
            ? '$assignee 已接手。取件完成后家人会反馈“我已取”，届时请确认。'
            : '家人已接手。取件完成后家人会反馈，届时请确认。';
      }
      if (card.isAssignee) {
        return '你已接手。取到包裹后请点“我取到了”，取件码请查看你的本地私密消息。';
      }
      return '已有家人接手。';
    case 'picked_up':
      if (card.isOwner) {
        return assignee != null && assignee.isNotEmpty
            ? '$assignee 反馈已取到，请核对后确认收到。'
            : '家人反馈已取到，请核对后确认收到。';
      }
      return '已反馈取件，等待货主确认。';
    case 'closed':
      switch (card.closeReason) {
        case 'owner_confirmed':
          return '货主已确认收到，代取完成。';
        case 'logistics_delivered':
          return '物流显示已签收，代取卡自动结束。';
        case 'self_pickup':
          return '货主已改为自取，这张代取卡已关闭。';
        case 'owner_closed':
          return '货主已结束这张代取卡。';
        default:
          return '这张代取卡已结束。';
      }
    case 'withdrawn':
      return '货主已撤回，待发送的提醒已取消。';
    case 'expired':
      return '已超过取件截止时间，代取卡自动过期，提醒已取消。';
    default:
      return '代取卡状态请以最新详情为准。';
  }
}

/// 把接口错误转成面向家庭的提示，尽量保留服务端中文说明。
String describePickupError(
  Object error, {
  String fallback = '操作失败，请稍后重试。',
}) {
  if (error is ApiException) {
    if (error.statusCode == 401) return '成员身份已失效，请重新连接服务器或检查账号。';
    if (error.statusCode == 403) {
      return error.message.isNotEmpty ? error.message : '没有权限执行这个操作。';
    }
    return error.message.isNotEmpty ? error.message : fallback;
  }
  return fallback;
}

// ---------------------------------------------------------------------------
// 数据模型
// ---------------------------------------------------------------------------

class PickupReminder {
  const PickupReminder({
    required this.id,
    required this.stage,
    required this.targetMemberId,
    required this.createdBy,
    required this.reason,
    required this.createdAt,
    required this.seenAt,
    required this.seenBy,
    required this.cancelledAt,
    required this.pending,
  });

  final String id;
  final String stage;
  final String? targetMemberId;
  final String createdBy;
  final String reason;
  final String createdAt;
  final String? seenAt;
  final String? seenBy;
  final String? cancelledAt;
  final bool pending;

  bool get active => cancelledAt == null;

  factory PickupReminder.fromJson(Map<String, dynamic> json) {
    return PickupReminder(
      id: _str(json['id']),
      stage: _str(json['stage']),
      targetMemberId: _optStr(json['target_member_id']),
      createdBy: _str(json['created_by']),
      reason: _str(json['reason']),
      createdAt: _str(json['created_at']),
      seenAt: _optStr(json['seen_at']),
      seenBy: _optStr(json['seen_by']),
      cancelledAt: _optStr(json['cancelled_at']),
      pending: _bool(json['pending']),
    );
  }
}

class PickupOwnerContext {
  const PickupOwnerContext({
    required this.packageId,
    required this.packageStatus,
    required this.packageExists,
    required this.logisticsState,
  });

  final String packageId;
  final String? packageStatus;
  final bool packageExists;
  final String logisticsState;

  factory PickupOwnerContext.fromJson(Map<String, dynamic> json) {
    return PickupOwnerContext(
      packageId: _str(json['package_id']),
      packageStatus: _optStr(json['package_status']),
      packageExists: _bool(json['package_exists']),
      logisticsState: _str(json['logistics_state']),
    );
  }
}

class PickupCard {
  const PickupCard({
    required this.id,
    required this.ownerId,
    required this.ownerName,
    required this.assigneeId,
    required this.assigneeName,
    required this.title,
    required this.station,
    required this.pickupBy,
    required this.note,
    required this.status,
    required this.version,
    required this.closeReason,
    required this.createdAt,
    required this.updatedAt,
    required this.acceptedAt,
    required this.pickedUpAt,
    required this.closedAt,
    required this.withdrawnAt,
    required this.expiredAt,
    required this.isOwner,
    required this.isAssignee,
    required this.canAccept,
    required this.canFeedback,
    required this.canOwnerAct,
    required this.canUrge,
    required this.remindersForMe,
    required this.reminders,
    required this.ownerContext,
    required this.ownerCheckRequired,
    this.familyMessageId,
  });

  final String id;
  final String ownerId;
  final String? ownerName;
  final String? assigneeId;
  final String? assigneeName;
  final String title;
  final String? station;
  final String pickupBy;
  final String? note;
  final String status;
  final int version;
  final String? closeReason;
  final String createdAt;
  final String updatedAt;
  final String? acceptedAt;
  final String? pickedUpAt;
  final String? closedAt;
  final String? withdrawnAt;
  final String? expiredAt;
  final bool isOwner;
  final bool isAssignee;
  final bool canAccept;
  final bool canFeedback;
  final bool canOwnerAct;
  final bool canUrge;
  final List<PickupReminder> remindersForMe;
  final List<PickupReminder> reminders;
  final PickupOwnerContext? ownerContext;
  final bool ownerCheckRequired;

  /// 已发到家庭群时对应那条聊天消息的 id（服务端只存引用匹配，不含正文）。
  final String? familyMessageId;

  bool get isActive => status == 'open' || status == 'accepted' || status == 'picked_up';

  /// 是否已经把这张卡片的引用发到过家庭群（原消息被删后再次分享会重建一条新引用）。
  bool get sharedToFamilyChat => (familyMessageId ?? '').trim().isNotEmpty;

  /// 货主在活动阶段可把卡片引用发到家庭群 / 重发同一引用。
  bool get showOwnerShare => isOwner && isActive;

  String get displayTitle => safeSharedTitle(title);
  String? get displayStation => safeSharedStation(station);
  String? get displayNote => safeSharedNote(note);

  String? get peopleLine {
    final parts = <String>[];
    final owner = ownerName?.trim();
    final assignee = assigneeName?.trim();
    if (owner != null && owner.isNotEmpty) {
      parts.add('货主 $owner');
    } else if (isOwner) {
      parts.add('货主 我');
    }
    if (assignee != null && assignee.isNotEmpty) {
      parts.add('接手人 $assignee');
    } else if (isAssignee) {
      parts.add('接手人 我');
    }
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// 当前阶段是否已有（未取消的）催办提醒；用于详情里说明不会重复打扰。
  PickupReminder? get currentStageUrgeReminder {
    final source = isOwner ? reminders : remindersForMe;
    for (final reminder in source) {
      if (reminder.stage == status && reminder.reason == 'urge' && reminder.active) {
        return reminder;
      }
    }
    return null;
  }

  String? get reminderHint {
    final reminder = currentStageUrgeReminder;
    if (reminder == null) return null;
    if (isOwner) {
      if (reminder.targetMemberId == ownerId) {
        return '本阶段已提醒过一次，不会重复发送。';
      }
      return '你已催办过一次，本阶段不会重复提醒。';
    }
    if (status == 'open') return '货主已发过取件提醒。';
    if (reminder.pending) return '货主在催你取件。';
    return '货主已催过你取件。';
  }

  bool get showAccept => canAccept && !isOwner && status == 'open';
  bool get showFeedback => canFeedback && isAssignee && status == 'accepted';
  bool get showOwnerConfirm => isOwner && status == 'picked_up';
  bool get showOwnerUrge =>
      isOwner &&
      canUrge &&
      (status == 'open' || status == 'accepted' || status == 'picked_up');
  bool get showOwnerWithdraw =>
      isOwner && (status == 'open' || status == 'accepted');
  bool get showOwnerSelfPickup =>
      isOwner && (status == 'open' || status == 'accepted');
  bool get showOwnerClose => isOwner && isActive && canOwnerAct;
  bool get hasAnyAction =>
      showAccept ||
      showFeedback ||
      showOwnerConfirm ||
      showOwnerUrge ||
      showOwnerWithdraw ||
      showOwnerSelfPickup ||
      showOwnerClose;

  factory PickupCard.fromJson(Map<String, dynamic> json) {
    final context = json['owner_context'];
    return PickupCard(
      id: _str(json['id']),
      ownerId: _str(json['owner_id']),
      ownerName: _optStr(json['owner_name']),
      assigneeId: _optStr(json['assignee_id']),
      assigneeName: _optStr(json['assignee_name']),
      title: _str(json['title']),
      station: _optStr(json['station']),
      pickupBy: _str(json['pickup_by']),
      note: _optStr(json['note']),
      status: _str(json['status']),
      version: _int(json['version']),
      closeReason: _optStr(json['close_reason']),
      createdAt: _str(json['created_at']),
      updatedAt: _str(json['updated_at']),
      acceptedAt: _optStr(json['accepted_at']),
      pickedUpAt: _optStr(json['picked_up_at']),
      closedAt: _optStr(json['closed_at']),
      withdrawnAt: _optStr(json['withdrawn_at']),
      expiredAt: _optStr(json['expired_at']),
      isOwner: _bool(json['is_owner']),
      isAssignee: _bool(json['is_assignee']),
      canAccept: _bool(json['can_accept']),
      canFeedback: _bool(json['can_feedback']),
      canOwnerAct: _bool(json['can_owner_act']),
      canUrge: _bool(json['can_urge']),
      remindersForMe: _pickupMapList(json['reminders_for_me'])
          .map(PickupReminder.fromJson)
          .toList(growable: false),
      reminders: _pickupMapList(json['reminders'])
          .map(PickupReminder.fromJson)
          .toList(growable: false),
      ownerContext: context is Map
          ? PickupOwnerContext.fromJson(pickupMap(context))
          : null,
      ownerCheckRequired: _bool(json['owner_check_required']),
      familyMessageId: _optStr(json['family_message_id']),
    );
  }
}

/// POST /api/pickup-cards/:id/share 的返回：只带引用（消息 id）与是否本次新建。
class PickupShareResult {
  const PickupShareResult({
    required this.card,
    required this.messageId,
    required this.created,
  });

  final PickupCard card;
  final String messageId;
  final bool created;

  factory PickupShareResult.fromJson(Map<String, dynamic> json) {
    final msg = pickupMap(json['message']);
    return PickupShareResult(
      card: PickupCard.fromJson(pickupMap(json['card'])),
      messageId: _str(msg['id']),
      created: _bool(json['created']),
    );
  }
}

class PickupPreview {
  const PickupPreview({
    required this.packageId,
    required this.packageStatus,
    required this.title,
    required this.station,
    required this.note,
    required this.pickupBy,
    required this.redactedTitle,
    required this.redactedStation,
    required this.redactedNote,
    required this.suggestedPickupBy,
    required this.canCreate,
    required this.activeCardId,
    required this.activeCardStatus,
  });

  final String packageId;
  final String? packageStatus;
  final String title;
  final String? station;
  final String? note;
  final String pickupBy;
  final bool redactedTitle;
  final bool redactedStation;
  final bool redactedNote;
  final String? suggestedPickupBy;
  final bool canCreate;
  final String? activeCardId;
  final String? activeCardStatus;

  bool get anyRedacted => redactedTitle || redactedStation || redactedNote;

  String get displayTitle => safeSharedTitle(title);
  String? get displayStation => safeSharedStation(station);
  String? get displayNote => safeSharedNote(note);

  factory PickupPreview.fromJson(Map<String, dynamic> json) {
    final redacted = pickupMap(json['redacted']);
    final active = json['active_card'];
    return PickupPreview(
      packageId: _str(json['package_id']),
      packageStatus: _optStr(json['package_status']),
      title: _str(json['title']),
      station: _optStr(json['station']),
      note: _optStr(json['note']),
      pickupBy: _str(json['pickup_by']),
      redactedTitle: _bool(redacted['title']),
      redactedStation: _bool(redacted['station']),
      redactedNote: _bool(redacted['note']),
      suggestedPickupBy: _optStr(json['suggested_pickup_by']),
      canCreate: _bool(json['can_create']),
      activeCardId: active is Map ? _optStr(pickupMap(active)['id']) : null,
      activeCardStatus: active is Map ? _optStr(pickupMap(active)['status']) : null,
    );
  }
}

class PickupCardDetail {
  const PickupCardDetail({required this.card, required this.seenReminderIds});

  final PickupCard card;
  final List<String> seenReminderIds;

  factory PickupCardDetail.fromJson(Map<String, dynamic> json) {
    final card = pickupMap(json['card']);
    final seen = json['seen_reminder_ids'];
    return PickupCardDetail(
      card: PickupCard.fromJson(card),
      seenReminderIds: seen is List
          ? seen.map((item) => item.toString()).toList(growable: false)
          : const <String>[],
    );
  }
}

class PickupCardActionResult {
  const PickupCardActionResult({
    required this.card,
    required this.reminder,
    required this.deduped,
  });

  final PickupCard card;
  final PickupReminder? reminder;
  final bool? deduped;

  factory PickupCardActionResult.fromJson(Map<String, dynamic> json) {
    final reminder = json['reminder'];
    return PickupCardActionResult(
      card: PickupCard.fromJson(pickupMap(json['card'])),
      reminder: reminder is Map ? PickupReminder.fromJson(pickupMap(reminder)) : null,
      deduped: json['deduped'] is bool ? json['deduped'] as bool : null,
    );
  }
}
