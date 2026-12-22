/// 家庭聊天增量合并的纯逻辑（P0-D §6.1）。
///
/// 只处理内存中的行合并与变更判定，不触碰界面、队列或持久化：
/// - 按 ID 与版本合并新增、编辑、置顶、软删除；
/// - 删除优先于旧回包（墓碑版本更新时不复活）；
/// - 本地待发/上传中/结果未知/失败气泡受 [protectedIds] 保护，不被服务端旧行覆盖；
/// - 无变化（空增量或全是过期回包）时 [ChatMessageDeltaOutcome.changed] 为 false，
///   调用方据此跳过重排、写缓存和通知。
class ChatMessageDeltaOutcome {
  const ChatMessageDeltaOutcome({
    required this.rows,
    required this.changed,
    required this.addedIds,
    required this.updatedIds,
    required this.removedIds,
    required this.tombstones,
    required this.maxSeq,
    this.nextTombstones = const <String, Map<String, dynamic>>{},
  });

  /// 合并后的有效消息行（保持原顺序，新行按增量顺序追加）。
  final List<Map<String, dynamic>> rows;

  /// 是否有真实变更。
  final bool changed;

  final Set<String> addedIds;
  final Set<String> updatedIds;
  final Set<String> removedIds;

  /// 本次增量里携带的删除标记行（含已存在的墓碑）。
  final List<Map<String, dynamic>> tombstones;

  /// 本次增量里观察到的最大 change_seq（用于推进水位）；无则 null。
  final int? maxSeq;

  /// 合并后完整的墓碑表（id → 墓碑行）：包含旧墓碑、新删除行，
  /// 以及被更晚活跃行覆盖后已清除的条目。
  final Map<String, Map<String, dynamic>> nextTombstones;
}

/// 行是否带删除标记。
bool isDeletedMessageRow(Map<String, dynamic>? row) {
  if (row == null) return false;
  final raw = row['deleted_at'];
  if (raw == null) return false;
  final s = raw.toString().trim();
  return s.isNotEmpty && s != '0' && s != 'null';
}

/// 读取行的版本序号（优先 `change_seq`，其次 `version`）。
int? messageRowChangeSeq(Map<String, dynamic>? row) {
  if (row == null) return null;
  for (final key in const <String>['change_seq', 'version']) {
    final v = row[key];
    if (v is num && v.isFinite) return v.toInt();
  }
  return null;
}

/// 没有数值序号时退化到时间戳字符串比较（ISO 时间可直接字典序比较）。
String _rowVersionStamp(Map<String, dynamic>? row) {
  if (row == null) return '';
  for (final key in const <String>['updated_at', 'edited_at', 'created_at']) {
    final v = row[key]?.toString().trim() ?? '';
    if (v.isNotEmpty) return v;
  }
  return '';
}

/// 判断 [incoming] 是否不旧于 [existing]（同版本视为可应用，幂等回包不改变内容）。
bool isMessageRowNewerOrEqual(
  Map<String, dynamic> incoming,
  Map<String, dynamic>? existing,
) {
  if (existing == null) return true;
  final a = messageRowChangeSeq(incoming);
  final b = messageRowChangeSeq(existing);
  if (a != null && b != null) return a >= b;
  if (a != null && b == null) return true;
  if (a == null && b != null) return false;
  return _rowVersionStamp(incoming).compareTo(_rowVersionStamp(existing)) >= 0;
}

bool _sameMessageContent(
  Map<String, dynamic> a,
  Map<String, dynamic> b,
) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (entry.value == other) continue;
    if (entry.value is List && other is List) {
      if (entry.value.length != other.length) return false;
      for (var i = 0; i < entry.value.length; i++) {
        if (entry.value[i] != other[i]) return false;
      }
      continue;
    }
    if (entry.value?.toString() != other?.toString()) return false;
  }
  return true;
}

/// 把服务端增量行合并进当前可见消息列表。
///
/// [existingTombstones]：已记录的删除墓碑（id → 墓碑行）。若某个较早的活跃回包
/// 晚到，而墓碑版本不旧于它，则不复活该消息。
ChatMessageDeltaOutcome applyMessageDelta({
  required List<Map<String, dynamic>> current,
  required List<Map<String, dynamic>> deltaRows,
  Set<String> protectedIds = const <String>{},
  Map<String, Map<String, dynamic>> existingTombstones =
      const <String, Map<String, dynamic>>{},
}) {
  final rows = List<Map<String, dynamic>>.of(current);
  final indexById = <String, int>{};
  for (var i = 0; i < rows.length; i++) {
    final id = rows[i]['id']?.toString() ?? '';
    if (id.isNotEmpty && !indexById.containsKey(id)) indexById[id] = i;
  }
  final tombstones = Map<String, Map<String, dynamic>>.of(
    existingTombstones,
  );
  final added = <String>{};
  final updated = <String>{};
  final removed = <String>{};
  final removedIndices = <int>{};
  final appended = <Map<String, dynamic>>[];
  int? maxSeq;

  for (final incoming in deltaRows) {
    final id = incoming['id']?.toString() ?? '';
    if (id.isEmpty) continue;
    final seq = messageRowChangeSeq(incoming);
    if (seq != null && (maxSeq == null || seq > maxSeq)) maxSeq = seq;

    final idx = indexById[id];
    final appendedIdx = idx == null
        ? appended.indexWhere((r) => r['id']?.toString() == id)
        : -1;
    final existing = idx != null
        ? rows[idx]
        : (appendedIdx >= 0 ? appended[appendedIdx] : null);
    final deleted = isDeletedMessageRow(incoming);

    if (deleted) {
      tombstones[id] = Map<String, dynamic>.from(incoming);
      if (protectedIds.contains(id)) continue;
      if (idx != null) {
        if (!isMessageRowNewerOrEqual(incoming, existing)) continue;
        removedIndices.add(idx);
        removed.add(id);
      }
      continue;
    }

    // 已删除的行收到更旧/同版本的活跃回包：不复活。
    final tomb = tombstones[id];
    if (tomb != null) {
      if (!isMessageRowNewerOrEqual(incoming, tomb)) continue;
      // 更新（晚于墓碑）的活跃行才允许恢复。
      tombstones.remove(id);
    }

    if (protectedIds.contains(id)) {
      // 本地待发/上传中/结果未知/失败气泡优先：服务端行不覆盖、不删除；
      // 发送回执确认后由队列逻辑单独出队并再拉一次。
      continue;
    }

    if (idx != null) {
      if (!isMessageRowNewerOrEqual(incoming, existing)) continue;
      final next = Map<String, dynamic>.from(incoming);
      if (_sameMessageContent(next, rows[idx])) continue;
      rows[idx] = next;
      updated.add(id);
    } else {
      if (appendedIdx >= 0) {
        if (!isMessageRowNewerOrEqual(incoming, appended[appendedIdx])) {
          continue;
        }
        if (_sameMessageContent(incoming, appended[appendedIdx])) continue;
        appended[appendedIdx] = Map<String, dynamic>.from(incoming);
        updated.add(id);
      } else {
        appended.add(Map<String, dynamic>.from(incoming));
        added.add(id);
      }
    }
  }

  final nextRows = <Map<String, dynamic>>[];
  for (var i = 0; i < rows.length; i++) {
    if (removedIndices.contains(i)) continue;
    nextRows.add(rows[i]);
  }
  nextRows.addAll(appended);

  return ChatMessageDeltaOutcome(
    rows: nextRows,
    changed:
        added.isNotEmpty ||
        updated.isNotEmpty ||
        removed.isNotEmpty ||
        (deltaRows.isNotEmpty && nextRows.length != current.length),
    addedIds: added,
    updatedIds: updated,
    removedIds: removed,
    tombstones: deltaRows
        .where(isDeletedMessageRow)
        .map((r) => Map<String, dynamic>.from(r))
        .toList(growable: false),
    maxSeq: maxSeq,
    nextTombstones: Map<String, Map<String, dynamic>>.of(tombstones),
  );
}

/// 一批增量行中的最大 change_seq（无则 null）。
int? maxMessageChangeSeq(Iterable<Map<String, dynamic>> rows) {
  int? maxSeq;
  for (final row in rows) {
    final seq = messageRowChangeSeq(row);
    if (seq != null && (maxSeq == null || seq > maxSeq)) maxSeq = seq;
  }
  return maxSeq;
}

/// 家庭聊天页前台校正轮询的间隔（P0-D §6.1）。
///
/// - 失败退避保持原策略：失败 1 次 30s、失败 2 次及以上 60s 封顶；
/// - 无失败且 App 级 SSE 健康（已连接且未在重连）时，随 [healthyStep] 逐步放宽：
///   10s → 20s → 40s → 60s 封顶；
/// - SSE 断开/重连中，或无失败但未命中健康条件时，回到 10s 基线。
Duration chatPollDelay({
  required int failCount,
  required bool sseHealthy,
  required int healthyStep,
}) {
  if (failCount >= 2) return const Duration(seconds: 60);
  if (failCount == 1) return const Duration(seconds: 30);
  if (!sseHealthy) return const Duration(seconds: 10);
  final step = healthyStep < 0 ? 0 : healthyStep;
  if (step >= 3) return const Duration(seconds: 60);
  return Duration(seconds: 10 * (1 << step));
}
