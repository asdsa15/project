/// 收集箱三态整理生命周期（待整理 / 处理中 / 已处理）。
///
/// 状态持久化在 inbox 资源的 `organize_status` 字段；老数据没有该字段时，
/// 由 `processed_at` 推导：有处理时间视为已处理，否则视为待整理。
///
/// 写入约定：
/// - 待整理 / 处理中：`processed_at` 必须为空，条目才会被旧版客户端与既有
///   按 `processed_at IS NULL` 计数的逻辑视为未处理。
/// - 已处理：必须写入 `processed_at`；已有值保留，没有则补当前时间。
library;

enum InboxOrganizeStatus { pending, processing, done }

/// 持久化字段名与允许取值（与服务端 inbox 资源白名单一致）。
const String kInboxOrganizeStatusKey = 'organize_status';

const Map<InboxOrganizeStatus, String> kInboxOrganizeStatusValues = {
  InboxOrganizeStatus.pending: 'pending',
  InboxOrganizeStatus.processing: 'processing',
  InboxOrganizeStatus.done: 'done',
};

String inboxOrganizeStatusLabel(InboxOrganizeStatus status) => switch (status) {
  InboxOrganizeStatus.pending => '待整理',
  InboxOrganizeStatus.processing => '处理中',
  InboxOrganizeStatus.done => '已处理',
};

/// 旧版已处理标记是否非空。
bool inboxItemHasProcessedAt(Map<String, dynamic> item) {
  final value = item['processed_at'];
  return value != null && value.toString().trim().isNotEmpty;
}

/// 推导条目所属的唯一整理状态。
///
/// `processed_at` 是旧版和新版共用的“已完成”标记，也是现有「转待办 / 转目标」、
/// 旧客户端与 AI 统计依赖的字段，因此它非空一律归为已处理——即使某条新数据
/// 的 `organize_status` 还停留在旧值（例如新旧客户端混用，旧客户端只写了
/// `processed_at`）。除此之外才看显式的 `organize_status`；缺省或非法值按
/// 待整理处理，保证老数据有确定归属。
InboxOrganizeStatus inboxOrganizeStatusOf(Map<String, dynamic> item) {
  if (inboxItemHasProcessedAt(item)) return InboxOrganizeStatus.done;
  switch ((item[kInboxOrganizeStatusKey] ?? '').toString().trim()) {
    case 'processing':
      return InboxOrganizeStatus.processing;
    case 'done':
      return InboxOrganizeStatus.done;
    case 'pending':
    default:
      return InboxOrganizeStatus.pending;
  }
}

/// 把条目划分到三个互斥且穷尽的桶，保持各自原始顺序。
Map<InboxOrganizeStatus, List<Map<String, dynamic>>> partitionInboxItems(
  Iterable<Map<String, dynamic>> items,
) {
  final buckets = {
    for (final status in InboxOrganizeStatus.values)
      status: <Map<String, dynamic>>[],
  };
  for (final item in items) {
    buckets[inboxOrganizeStatusOf(item)]!.add(item);
  }
  return buckets;
}

/// 默认选中的筛选：有待整理看待整理；否则有处理中看处理中；否则看已处理。
/// 收集箱为空时也返回待整理。
InboxOrganizeStatus defaultInboxOrganizeFilter(
  Iterable<Map<String, dynamic>> items,
) {
  var pending = false;
  var processing = false;
  var done = false;
  for (final item in items) {
    switch (inboxOrganizeStatusOf(item)) {
      case InboxOrganizeStatus.pending:
        pending = true;
      case InboxOrganizeStatus.processing:
        processing = true;
      case InboxOrganizeStatus.done:
        done = true;
    }
  }
  if (pending) return InboxOrganizeStatus.pending;
  if (processing) return InboxOrganizeStatus.processing;
  if (done) return InboxOrganizeStatus.done;
  return InboxOrganizeStatus.pending;
}

/// 生成切换到 [target] 时需要落库的字段补丁（不含 id）。
///
/// 已处理会补 `processed_at`；待整理 / 处理中会清空 `processed_at`，
/// 这样“重新整理 / 放回待整理”不会残留旧的已处理标记。
Map<String, dynamic> inboxOrganizePatch(
  Map<String, dynamic> item,
  InboxOrganizeStatus target, {
  DateTime? now,
}) {
  final patch = <String, dynamic>{
    kInboxOrganizeStatusKey: kInboxOrganizeStatusValues[target],
  };
  switch (target) {
    case InboxOrganizeStatus.pending:
    case InboxOrganizeStatus.processing:
      patch['processed_at'] = null;
    case InboxOrganizeStatus.done:
      patch['processed_at'] = inboxItemHasProcessedAt(item)
          ? item['processed_at']
          : (now ?? DateTime.now()).toUtc().toIso8601String();
  }
  return patch;
}
