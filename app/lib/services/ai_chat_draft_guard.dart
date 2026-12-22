/// A2：聊天草稿附件异步任务（文档解析 / 图片上传）的隔离令牌。
///
/// 令牌绑定四个维度：草稿代际 [epoch]（新建/切换会话/切换成员/退出时递增）、
/// 成员 [memberId]（当前模型 Profile）、会话 [conversationId]（新会话为 null）
/// 与本次任务序号 [taskId]。只有四个维度都与宿主当前状态一致时，
/// 旧回调才允许写入待发送附件或清除忙碌状态。
class AiChatDraftToken {
  const AiChatDraftToken({
    required this.epoch,
    required this.memberId,
    required this.conversationId,
    required this.taskId,
  });

  final int epoch;
  final String memberId;
  final String? conversationId;
  final int taskId;

  /// 成员 / 会话 / 草稿代际是否仍一致。
  bool sameScope(AiChatDraftToken other) =>
      epoch == other.epoch &&
      memberId == other.memberId &&
      conversationId == other.conversationId;

  /// 本任务是否仍是当前活跃任务（被取消、被新任务替换后返回 false）。
  bool isCurrentOf(AiChatDraftToken active) =>
      sameScope(active) && taskId != 0 && taskId == active.taskId;
}
