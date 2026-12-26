import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/ai_boundary_guard.dart';
import '../services/api_client.dart';
import '../services/vision_preprocess_service.dart';
import '../utils/recognize_fields.dart';

/// 图片原始字节上限，与服务端保持一致（2MB）。
const int kRecognizeMaxImageBytes = 2 * 1024 * 1024;

/// 识别请求实现；默认走 [LifeOsApiClient.recognizeFormImage]，测试可注入替身。
typedef RecognizeInvoker =
    Future<Map<String, dynamic>> Function(
      String kind,
      String base64Data,
      String mime,
    );

/// 选图实现；默认使用 ImagePicker，测试可注入替身。
typedef RecognizeImagePicker = Future<XFile?> Function(ImageSource source);

/// 仅当识别值非空时覆盖输入框，避免清空用户已填内容或默认值。
bool fillTextIfPresent(TextEditingController ctrl, String value) {
  final v = value.trim();
  if (v.isEmpty) return false;
  ctrl.text = v;
  return true;
}

/// 通用「AI 识图」按钮：拍照/选图 → 服务端只提取字段 → 回调调用方填入表单。
/// 绝不自动保存/提交；保存动作始终由用户在弹窗里自行点击。
class RecognizeFillButton extends StatefulWidget {
  const RecognizeFillButton({
    super.key,
    required this.kind,
    required this.client,
    required this.onFilled,
    this.label = 'AI 识图',
    this.recognizer,
    this.picker,
    this.preprocessService,
  });

  /// 服务端识别类型：package / wishlist / shopping / medication / certificate / event / exam / grade。
  final String kind;
  final LifeOsApiClient client;

  /// 识别成功后回调（异步等待期间弹窗可能已关闭，调用方需自行判断 mounted 再 setState）。
  final Future<void> Function(RecognizeOutcome outcome) onFilled;

  final String label;

  /// 可选注入：测试替身；为空时调用 [LifeOsApiClient.recognizeFormImage]。
  final RecognizeInvoker? recognizer;

  /// 可选注入：测试替身；为空时用 ImagePicker 压缩选图（1600px / 质量 80）。
  final RecognizeImagePicker? picker;

  /// 可选注入：测试替身；为空时使用本机 [VisionPreprocessService] 做 OCR 预检。
  final VisionPreprocessService? preprocessService;

  @override
  State<RecognizeFillButton> createState() => _RecognizeFillButtonState();
}

class _RecognizeFillButtonState extends State<RecognizeFillButton> {
  final ImagePicker _imagePicker = ImagePicker();
  late final VisionPreprocessService _preprocess =
      widget.preprocessService ?? VisionPreprocessService();
  ScaffoldMessengerState? _messenger;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 组件位于弹窗内，提前记住根 ScaffoldMessenger，等待识别后弹窗未关也能提示
    _messenger = ScaffoldMessenger.maybeOf(context);
  }

  void _toast(String msg) {
    final messenger = _messenger ?? ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<ImageSource?> _askSource() {
    final scheme = Theme.of(context).colorScheme;
    return showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'AI 识图填表',
                style: Theme.of(
                  ctx,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              const Text(
                '图片只用于本次识别，不会保存到相册或历史',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 8),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.camera_alt_outlined, color: scheme.primary),
                title: const Text('拍照'),
                subtitle: const Text('现场拍下单号、药盒或证件'),
                onTap: () => Navigator.pop(ctx, ImageSource.camera),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.photo_library_outlined,
                  color: scheme.primary,
                ),
                title: const Text('从相册选择'),
                subtitle: const Text('选一张已拍好的截图或照片'),
                onTap: () => Navigator.pop(ctx, ImageSource.gallery),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<XFile?> _pickImage(ImageSource source) {
    final picker = widget.picker;
    if (picker != null) return picker(source);
    return _imagePicker.pickImage(
      source: source,
      maxWidth: 1600,
      maxHeight: 1600,
      imageQuality: 80,
    );
  }

  Future<Map<String, dynamic>> _recognize(String b64, String mime) {
    final recognizer = widget.recognizer;
    if (recognizer != null) return recognizer(widget.kind, b64, mime);
    return widget.client.recognizeFormImage(widget.kind, b64, mime: mime);
  }

  Future<void> _onPressed() async {
    if (_busy) return;
    final source = await _askSource();
    if (source == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final XFile? file;
      try {
        file = await _pickImage(source);
      } catch (_) {
        // 用户拒绝相机/相册权限或系统相册不可用
        if (mounted) _toast('无法打开相机或相册，请检查权限后手动填写');
        return;
      }
      // 用户取消选图：静默返回，不清空任何已填内容
      if (file == null) return;

      final Uint8List bytes;
      try {
        bytes = await file.readAsBytes();
      } catch (_) {
        if (mounted) _toast('读取图片失败，请重试或手动填写');
        return;
      }
      if (bytes.isEmpty) {
        if (mounted) _toast('未读取到图片内容，请换一张图片重试');
        return;
      }
      if (bytes.length > kRecognizeMaxImageBytes) {
        if (mounted) _toast('图片超过 2MB，请裁剪或换一张更清晰的图片后重试');
        return;
      }

      // 先在本机 OCR 判定内容；失败/无法判定/命中敏感内容都不上传云端。
      final precheck = await precheckClientImageForCloud(
        _preprocess,
        bytes,
        kind: widget.kind,
        name: file.name,
        mimeType: mimeForImagePath(file.path),
        filePath: file.path,
      );
      if (!mounted) return;
      if (!precheck.allowed) {
        _toast('${precheck.reason ?? '图片未通过本机安全预检，不会上传云端。'}也可直接手动填写表单。');
        return;
      }
      final upload = precheck.preprocess!;

      final RecognizeOutcome outcome;
      try {
        final res = await _recognize(
          base64Encode(upload.bytes),
          upload.mimeType,
        );
        outcome = RecognizeOutcome.fromResponse(res);
      } on ApiException catch (e) {
        final msg = e.message.trim();
        if (mounted) {
          _toast('识别失败：${msg.isEmpty ? '请稍后重试或手动填写' : msg}');
        }
        return;
      } catch (_) {
        // 超时 / 断网 / 返回非 JSON 等统一提示，不向用户暴露底层异常
        if (mounted) _toast('识别失败：请稍后重试或手动填写');
        return;
      }
      if (!mounted) return;
      await widget.onFilled(outcome);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final button = OutlinedButton.icon(
      onPressed: _busy ? null : _onPressed,
      icon: _busy
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.auto_awesome, size: 18),
      label: Text(_busy ? '识别中…' : widget.label),
      style: OutlinedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    );
    return Tooltip(
      message: '拍或选一张图片，AI 自动填写，保存前请核对',
      child: button,
    );
  }
}

/// 表单弹窗顶部的 AI 识图区：按钮 + 核对提示 + 橙色警告（逐条）+ 可选说明文字。
/// [warnings] 由调用方弹窗的 StatefulBuilder 状态传入，识别后更新、关闭弹窗即消失。
class RecognizeFillHeader extends StatelessWidget {
  const RecognizeFillHeader({
    super.key,
    required this.button,
    this.hint = '请核对识别结果后保存',
    this.warnings = const [],
    this.note = '',
  });

  final Widget button;
  final String hint;
  final List<String> warnings;
  final String note;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final warnColor = Colors.orange.shade800;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            button,
            Text(hint, style: const TextStyle(fontSize: 11, color: Colors.grey)),
          ],
        ),
        if (warnings.isNotEmpty) ...[
          const SizedBox(height: 6),
          for (final w in warnings)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.warning_amber_rounded,
                      size: 14,
                      color: warnColor,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      w,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: warnColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
        if (note.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            note,
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: scheme.primary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ],
    );
  }
}
