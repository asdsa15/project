import 'package:flutter/material.dart';

/// A1：输入框已有文字时点击场景/示例模板的冲突确认。
///
/// 返回 `'insert'`（插入光标处）、`'replace'`（替换）或 `'cancel'`（取消）。
/// 取消（含点遮罩关闭）由宿主恢复原文与选区，模板本身只产生草稿。
Future<String?> showChatSceneConflictDialog(
  BuildContext context, {
  required String currentText,
  required String templateText,
  bool hasAttachments = false,
}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final tt = Theme.of(ctx).textTheme;
      String preview(String s) {
        final oneLine = s.replaceAll('\n', ' ');
        return oneLine.length > 60 ? '${oneLine.substring(0, 60)}…' : oneLine;
      }

      return AlertDialog(
        key: const ValueKey('ai-scene-conflict-dialog'),
        title: const Text('输入框里已有内容'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '场景模板只会填入草稿，不会自动发送。请选择如何处理当前文字：',
              style: tt.bodyMedium,
            ),
            const SizedBox(height: 10),
            Text(
              '当前：${preview(currentText)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 4),
            Text(
              '模板：${preview(templateText)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: cs.primary),
            ),
            if (hasAttachments) ...[
              const SizedBox(height: 8),
              Text(
                '待发送的图片/文档保持不变，仅在你点「发送」后才会随消息发出。',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('ai-scene-cancel'),
            onPressed: () => Navigator.of(ctx).pop('cancel'),
            child: const Text('取消'),
          ),
          OutlinedButton(
            key: const ValueKey('ai-scene-replace'),
            onPressed: () => Navigator.of(ctx).pop('replace'),
            child: const Text('替换'),
          ),
          FilledButton(
            key: const ValueKey('ai-scene-insert'),
            onPressed: () => Navigator.of(ctx).pop('insert'),
            child: const Text('插入光标处'),
          ),
        ],
      );
    },
  );
}
