/// F4「照上次买」写入家庭共享购物清单的最小数据结构与纯函数。
///
/// 只承载商品、规格（保留在标题文本里）和数量；不包含金额、价格、付款凭证、
/// 负责人、claimed_by 或完成状态。UI 只能通过 `AppState.applyShoppingReuseWrites`
/// 走现有乐观更新 + outbox 写入路径，不直接拼 HTTP。
library;

import 'dart:convert';

enum ShoppingReuseWriteKind { add, update }

/// 一条待写入的购物项。
///
/// [id] 对 update 是现有家庭购物项 id；对 add 是调用方首次预览时生成并固定下来的
/// 客户端 id（重试复用同一个 id，服务端按 id upsert，不会重复新增）。
class ShoppingReuseWrite {
  const ShoppingReuseWrite({
    required this.kind,
    required this.id,
    required this.title,
    required this.qty,
  });

  final ShoppingReuseWriteKind kind;
  final String id;
  final String title;
  final String qty;

  bool get isUpdate => kind == ShoppingReuseWriteKind.update;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'kind': kind.name,
        'id': id,
        'title': title,
        'qty': qty,
      };
}

/// 一次确认提交的写入批次。[baseFingerprint] 是预览时所依据的家庭购物清单快照指纹。
class ShoppingReuseBatch {
  const ShoppingReuseBatch({
    required this.baseFingerprint,
    required this.writes,
  });

  final String baseFingerprint;
  final List<ShoppingReuseWrite> writes;
}

enum ShoppingReuseWriteStatus { done, stale, failed, nothing }

class ShoppingReuseWriteResult {
  const ShoppingReuseWriteResult({
    required this.status,
    this.written = 0,
    this.remaining = 0,
    this.message,
  });

  final ShoppingReuseWriteStatus status;

  /// 已成功写入的条数（仅 done 时可靠）。
  final int written;

  /// 失败后仍未保存的条数（草稿保留，可重试）。
  final int remaining;
  final String? message;

  bool get isDone => status == ShoppingReuseWriteStatus.done;

  @override
  String toString() =>
      'ShoppingReuseWriteResult(${status.name}, written=$written, remaining=$remaining, message=$message)';
}

/// 家庭购物清单快照指纹：只关心影响「照上次买」正确性的字段。
///
/// 变化即要求重新预览，避免家人中途新增/修改/认领/完成购物项后被静默覆盖。
String shoppingListFingerprint(List<Map<String, dynamic>> rows) {
  final parts = <String>[];
  for (final row in rows) {
    final isDone = row['is_done'] == true ||
        row['is_done'] == 1 ||
        row['is_done'] == '1';
    parts.add(jsonEncode(<String>[
      (row['id'] ?? '').toString(),
      (row['title'] ?? '').toString().trim(),
      (row['qty'] ?? '').toString().trim(),
      isDone ? '1' : '0',
      (row['claimed_by'] ?? '').toString(),
      (row['deleted_at'] ?? '').toString(),
    ]));
  }
  parts.sort();
  return '${rows.length}|${parts.join('\n')}';
}
