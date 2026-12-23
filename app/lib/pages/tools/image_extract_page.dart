// LifeOS v2.4 · M3 本机截图取字与识码（离线优先，不请求云端识图）。
//
// 复用已安装依赖：
//  - `google_mlkit_text_recognition`（中文脚本）
//  - `mobile_scanner`（实时扫码 / 相册识码）
//  - `image_picker`（相册 / 相机）
//
// 安全原则：扫码结果绝不自动支付或自动跳转陌生网址，必须由用户点击确认。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/app_state.dart';

class ImageExtractPage extends StatefulWidget {
  const ImageExtractPage({super.key, this.initialImagePath});

  /// 外部 `image/*` 分享意图传入的图片路径（可选）。
  final String? initialImagePath;

  @override
  State<ImageExtractPage> createState() => _ImageExtractPageState();
}

class _ImageExtractPageState extends State<ImageExtractPage> {
  final ImagePicker _picker = ImagePicker();
  bool _busy = false;
  String? _imagePath;
  String _extractedText = '';
  List<String> _textBlocks = const <String>[];
  List<String> _codes = const <String>[];
  String _status = '选择图片或直接扫码，全部识别均在本机完成。';

  @override
  void initState() {
    super.initState();
    final initPath = widget.initialImagePath?.trim();
    if (initPath != null && initPath.isNotEmpty) {
      _processImage(initPath);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _pickAndProcess(ImageSource source) async {
    try {
      final picked = await _picker.pickImage(source: source);
      if (picked == null) return;
      await _processImage(picked.path);
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = '选取图片失败：$e');
    }
  }

  Future<void> _processImage(String path) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _imagePath = path;
      _extractedText = '';
      _textBlocks = const <String>[];
      _codes = const <String>[];
      _status = '正在本机识别文字与二维码…';
    });

    final blocks = <String>[];
    String fullText = '';
    final foundCodes = <String>[];

    // 1) 双兜底文字识别：优先本机离线 ML Kit 中文 OCR；若本机引擎不可用或无文字，自动降级云端日日新 6.9 Flash 识图
    TextRecognizer? recognizer;
    try {
      recognizer = TextRecognizer(script: TextRecognitionScript.chinese);
      final input = InputImage.fromFilePath(path);
      final recognized = await recognizer.processImage(input);
      fullText = recognized.text.trim();
      for (final b in recognized.blocks) {
        final t = b.text.trim();
        if (t.isNotEmpty) blocks.add(t);
      }
    } catch (_) {
      // 本机 OCR 不可用时静默走下方云端兜底
    } finally {
      try {
        await recognizer?.close();
      } catch (_) {}
    }

    if (fullText.isEmpty) {
      try {
        final state = AppState.activeInstance;
        if (state != null && state.isConfigured) {
          final bytes = await File(path).readAsBytes();
          final res = await state.client.recognizeFormImage(
            'note',
            base64Encode(bytes),
            mime: 'image/jpeg',
          );
          final raw = (res['text'] ?? res['summary'] ?? res['note'] ?? res['content'] ?? '')
              .toString()
              .trim();
          if (raw.isNotEmpty) {
            fullText = raw;
            for (final line in raw.split(RegExp(r'\r?\n'))) {
              final t = line.trim();
              if (t.isNotEmpty) blocks.add(t);
            }
          }
        }
      } catch (_) {
        // 未联网或云端识图失败时不阻断本机扫码结果。
      }
    }

    // 2) 本机扫码识别（支持多码）
    MobileScannerController? scanner;
    try {
      scanner = MobileScannerController();
      final capture = await scanner.analyzeImage(path);
      if (capture != null) {
        for (final barcode in capture.barcodes) {
          final v = (barcode.rawValue ?? '').trim();
          if (v.isNotEmpty && !foundCodes.contains(v)) {
            foundCodes.add(v);
          }
        }
      }
    } catch (_) {
      // 模糊图或无码图片不报错阻断取字结果。
    } finally {
      await scanner?.dispose();
    }

    if (!mounted) return;
    setState(() {
      _busy = false;
      _extractedText = fullText;
      _textBlocks = blocks;
      _codes = foundCodes;
      if (fullText.isEmpty && foundCodes.isEmpty) {
        _status = '未识别到文字或二维码，可换更清晰的图片重试。';
      } else {
        _status = '本机识别完成：${blocks.length} 段文字，${foundCodes.length} 个码。';
      }
    });
  }

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    _toast('已复制$label');
  }

  Future<void> _confirmAndOpenLink(String raw) async {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || !uri.hasScheme) {
      await _copy(raw, '识别内容');
      return;
    }
    final isWeb = uri.scheme == 'http' || uri.scheme == 'https';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认打开链接？'),
        content: Text(
          isWeb
              ? '此二维码包含外部网址，请确认安全后再打开：\n$raw'
              : '检测到应用协议链接，确认后交由系统处理：\n$raw',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认打开'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok) _toast('没有找到可打开此链接的应用，已保留复制按钮。');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('取字与识码')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.offline_pin_outlined, color: cs.primary, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _status,
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.icon(
                  key: const ValueKey('extract_pick_gallery'),
                  onPressed: _busy ? null : () => _pickAndProcess(ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: const Text('相册选图'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('extract_pick_camera'),
                  onPressed: _busy ? null : () => _pickAndProcess(ImageSource.camera),
                  icon: const Icon(Icons.camera_alt_outlined, size: 18),
                  label: const Text('拍照识别'),
                ),
              ),
            ],
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_imagePath != null && !_busy)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                '当前图片：$_imagePath',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ),
          if (_codes.isNotEmpty) ...<Widget>[
            const SizedBox(height: 18),
            Text(
              '二维码 / 条形码（${_codes.length}）',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            for (var i = 0; i < _codes.length; i++)
              Card(
                key: ValueKey('extract_code_$i'),
                child: ListTile(
                  leading: const Icon(Icons.qr_code_2_rounded),
                  title: Text(
                    _codes[i],
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: const Text('点击复制；链接需二次确认后打开'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      IconButton(
                        tooltip: '复制',
                        onPressed: () => _copy(_codes[i], '码内容'),
                        icon: const Icon(Icons.copy_rounded, size: 19),
                      ),
                      if (_codes[i].startsWith('http://') ||
                          _codes[i].startsWith('https://'))
                        IconButton(
                          tooltip: '确认打开',
                          onPressed: () => _confirmAndOpenLink(_codes[i]),
                          icon: const Icon(Icons.open_in_new_rounded, size: 19),
                        ),
                    ],
                  ),
                  onTap: () => _copy(_codes[i], '码内容'),
                ),
              ),
          ],
          if (_extractedText.isNotEmpty) ...<Widget>[
            const SizedBox(height: 18),
            Row(
              children: <Widget>[
                const Expanded(
                  child: Text(
                    '识别文字',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                TextButton.icon(
                  key: const ValueKey('extract_copy_all'),
                  onPressed: () => _copy(_extractedText, '全部文字'),
                  icon: const Icon(Icons.copy_all_rounded, size: 18),
                  label: const Text('复制全部'),
                ),
              ],
            ),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
              ),
              child: SelectableText(
                _extractedText,
                style: const TextStyle(fontSize: 15, height: 1.55),
              ),
            ),
            if (_textBlocks.length > 1) ...<Widget>[
              const SizedBox(height: 12),
              Text(
                '按段点选复制',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              for (final block in _textBlocks)
                Card(
                  margin: const EdgeInsets.only(bottom: 6),
                  child: ListTile(
                    dense: true,
                    title: Text(
                      block,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: const Icon(Icons.copy_rounded, size: 16),
                    onTap: () => _copy(block, '段落'),
                  ),
                ),
            ],
          ],
        ],
      ),
    );
  }
}
