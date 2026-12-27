// ignore_for_file: deprecated_member_use
// LifeOS · F1/T13「改一处先看影响」通用确认弹层。
//
// 交互约定（与售后影响弹层一致）：
//   - 打开只看不写：取消/下滑关闭不调用 onConfirm，零写入。
//   - 确认才调用 onConfirm；成功后关闭并返回结果。
//   - 失败留在弹层内可重试（同一操作，不会去重做别的步骤）。
//   - 409 版本冲突时调用 onReload 取最新影响与新版本，让用户核对后再确认。

import 'package:flutter/material.dart';

import 'change_impact_models.dart';
import 'change_impact_sections.dart';

class ChangeImpactSheet extends StatefulWidget {
  const ChangeImpactSheet({
    super.key,
    required this.preview,
    required this.onConfirm,
    this.onReload,
    this.confirmKey,
    this.cancelKey,
  });

  final ChangeImpactPreview preview;
  final Future<ChangeImpactApplyResult> Function() onConfirm;

  /// 版本冲突（409）后重新读取数据并计算最新预览；返回 null 表示已不能再执行该操作。
  final Future<ChangeImpactPreview?> Function()? onReload;

  final Key? confirmKey;
  final Key? cancelKey;

  @override
  State<ChangeImpactSheet> createState() => _ChangeImpactSheetState();
}

class _ChangeImpactSheetState extends State<ChangeImpactSheet> {
  late ChangeImpactPreview _preview;
  bool _busy = false;
  bool _stale = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _preview = widget.preview;
  }

  Future<void> _confirm() async {
    if (_busy || _stale) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    ChangeImpactApplyResult result;
    try {
      result = await widget.onConfirm();
    } catch (e) {
      result = ChangeImpactApplyFailed('操作没有完成，请稍后重试。');
    }
    if (!mounted) return;
    switch (result) {
      case ChangeImpactApplied(:final value):
        Navigator.of(context).pop<Object?>(value);
      case ChangeImpactApplyFailed(:final message):
        setState(() {
          _busy = false;
          _error = message;
        });
      case ChangeImpactApplyStale(:final message):
        ChangeImpactPreview? fresh;
        if (widget.onReload != null) {
          try {
            fresh = await widget.onReload!();
          } catch (_) {
            fresh = null;
          }
        }
        if (!mounted) return;
        setState(() {
          _busy = false;
          if (fresh != null) {
            _preview = fresh;
            _stale = false;
            _error = '$message\n已载入最新影响，请核对后再次确认。';
          } else {
            _stale = true;
            _error = '$message\n最新状态已无法确认，请关闭后刷新查看。';
          }
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final h = MediaQuery.sizeOf(context).height;
    final canConfirm = !_busy && !_stale;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: h * 0.9),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    _preview.title,
                    key: const ValueKey('change-impact-title'),
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                  if (_preview.summary.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        _preview.summary,
                        key: const ValueKey('change-impact-summary'),
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.4),
                      ),
                    ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (_error != null)
                      Container(
                        key: const ValueKey('change-impact-error'),
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.errorContainer.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(Icons.error_outline_rounded, size: 18, color: cs.onErrorContainer),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _error!,
                                style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onErrorContainer),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ChangeImpactSections(preview: _preview),
                  ],
                ),
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: OutlinedButton(
                        key: widget.cancelKey ?? const ValueKey('change-impact-cancel'),
                        onPressed: _busy ? null : () => Navigator.of(context).pop(),
                        child: Text(_preview.cancelLabel),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        key: widget.confirmKey ?? const ValueKey('change-impact-confirm'),
                        onPressed: canConfirm ? _confirm : null,
                        icon: _busy
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.check_rounded, size: 18),
                        label: Text(_busy ? '提交中…' : _preview.confirmLabel),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 打开通用影响确认弹层。返回 onConfirm 成功时的值；取消/关闭返回 null。
Future<T?> showChangeImpactSheet<T>(
  BuildContext context, {
  required ChangeImpactPreview preview,
  required Future<ChangeImpactApplyResult> Function() onConfirm,
  Future<ChangeImpactPreview?> Function()? onReload,
  Key? confirmKey,
  Key? cancelKey,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) => ChangeImpactSheet(
      preview: preview,
      onConfirm: onConfirm,
      onReload: onReload,
      confirmKey: confirmKey,
      cancelKey: cancelKey,
    ),
  );
}
