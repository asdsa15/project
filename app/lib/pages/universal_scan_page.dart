// v1.8 识图 2.0：「万能拍一拍」页（方案 §3.3 / T18）
//
// 流程：拍照/相册选图（最多 3 张）→ 端侧预处理（压缩 ≤400KB + 可选 ML Kit OCR）
//   → POST /api/recognize-image（kind=auto|receipt, images_base64, ocr_hint）
//   → auto：按 detected_kind 展示字段与去向动作；若为小票则自动进入「小票核对」视图
//   → receipt：可编辑商品行/合计自动校验/低置信高亮/命中提示 → POST /api/receipts/commit
//
// 所有外部能力（选图、预处理、识别、入账）均可通过构造参数注入，widget 测试不触达真实平台通道。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'tools/image_extract_page.dart';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';

import '../services/ai_boundary_guard.dart';
import '../services/app_state.dart';
import '../services/vision_preprocess_service.dart';
import '../widgets/vision/scan_receipt_models.dart';
import '../features/purchase_flow/purchase_flow_page.dart';
import '../features/purchase_flow/purchase_flow_repository.dart';
import '../features/purchase_flow/purchase_scan_draft.dart';
import 'family_hub_page.dart';
import 'kitchen_page.dart';
import 'personal_extras_page.dart';
import 'schedule_page.dart';

const Color _kScanOrangeFg = Color(0xFF9A4A00);
const Color _kScanOrangeBg = Color(0xFFFFF1DC);
const Color _kScanOrangeBorder = Color(0xFFF0A23A);
const Color _kScanGreenFg = Color(0xFF166534);
const Color _kScanGreenBg = Color(0xFFE9F7EF);
const Color _kScanGreenBorder = Color(0xFF7CC79A);
const Color _kScanBlueFg = Color(0xFF1D4ED8);
const Color _kScanBlueBg = Color(0xFFE8F1FF);

/// 选图函数：返回本次选中的图片（可能为空）。默认用 image_picker。
typedef ScanImagePicker = Future<List<XFile>> Function(ImageSource source);

/// 识别请求（`POST /api/recognize-image` 的客户端视图）。
class ScanRecognizeRequest {
  final String kind;
  final List<String> imagesBase64;
  final String mime;
  final String? ocrHint;

  const ScanRecognizeRequest({
    required this.kind,
    required this.imagesBase64,
    this.mime = 'image/jpeg',
    this.ocrHint,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': kind,
    'images_base64': imagesBase64,
    'mime': mime,
    if (ocrHint != null && ocrHint!.isNotEmpty) 'ocr_hint': ocrHint,
  };

  @override
  String toString() =>
      'ScanRecognizeRequest(kind: $kind, images: ${imagesBase64.length}, hasOcrHint: ${ocrHint != null})';
}

/// 识别函数：返回 `/api/recognize-image` 的 JSON。
typedef ScanRecognizer = Future<Map<String, dynamic>> Function(
  ScanRecognizeRequest request,
);

/// 入账函数：提交给 `/api/receipts/commit`，返回分步回执 JSON。
typedef ScanReceiptCommitter = Future<Map<String, dynamic>> Function(
  Map<String, dynamic> payload,
);

/// 识别失败（服务端返回非 2xx 或响应非法）。
class ScanRecognizeException implements Exception {
  final String message;
  final int? statusCode;
  const ScanRecognizeException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

/// 入账失败；[notSupported] 表示服务端尚未提供该路由（404/405/501）。
class ScanCommitException implements Exception {
  final String message;
  final int? statusCode;
  final bool notSupported;
  const ScanCommitException(
    this.message, {
    this.statusCode,
    this.notSupported = false,
  });

  @override
  String toString() => message;
}

String _scanErrText(Object e, {String fallback = '操作失败'}) {
  if (e is ScanRecognizeException) return e.message;
  if (e is ScanCommitException) return e.message;
  if (e is VisionPreprocessException) return e.message;
  var s = e
      .toString()
      .replaceFirst(RegExp(r'^Exception:\s*'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (s.isEmpty) s = fallback;
  if (s.length > 160) s = '${s.substring(0, 160)}…';
  return s;
}

String? _bodyMessage(dynamic decoded, String rawBody) {
  if (decoded is Map) {
    final m = decoded['message'] ?? decoded['error'];
    if (m is String && m.trim().isNotEmpty) return m.trim();
    if (m is Map) {
      final mm = m['message'];
      if (mm is String && mm.trim().isNotEmpty) return mm.trim();
    }
  }
  final text = rawBody.trim();
  if (text.isNotEmpty && !text.startsWith('<')) {
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }
  return null;
}

String _normalizeBase(String baseUrl) =>
    baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

/// 读取图片字节失败以外的选图异常（如相机权限被拒）也一并抛出，由页面提示。
Future<List<XFile>> _systemPicker(
  ImagePicker picker,
  ImageSource source,
) async {
  if (source == ImageSource.camera) {
    final x = await picker.pickImage(
      source: ImageSource.camera,
      maxWidth: 2400,
      maxHeight: 2400,
      imageQuality: 92,
    );
    return x == null ? const <XFile>[] : <XFile>[x];
  }
  return picker.pickMultiImage(
    maxWidth: 2400,
    maxHeight: 2400,
    imageQuality: 92,
  );
}

class _ScannedImage {
  final XFile file;
  final VisionPreprocessResult result;

  /// 本机 OCR 文本的隐私边界判定；blocked 时该图片仅在本机保留、不得上传云端。
  final AiBoundaryCheckResult boundary;
  const _ScannedImage({
    required this.file,
    required this.result,
    required this.boundary,
  });

  String get displayName {
    final n = file.name.trim();
    if (n.isNotEmpty) return n;
    final p = file.path.trim();
    if (p.isNotEmpty) return p.split(RegExp(r'[\\/]')).last;
    return '图片';
  }
}

class _ReceiptLineEditor {
  final TextEditingController name;
  final TextEditingController qty;
  final TextEditingController unit;
  final TextEditingController line;
  bool isFood;
  int? estShelfDays;

  _ReceiptLineEditor(ReceiptLine source)
    : name = TextEditingController(text: source.name),
      qty = TextEditingController(text: source.qty),
      unit = TextEditingController(text: moneyInputText(source.unitPrice)),
      line = TextEditingController(text: moneyInputText(source.lineTotal)),
      isFood = source.isFood,
      estShelfDays = source.estShelfDays;

  double get qtyValue =>
      double.tryParse(qty.text.trim().replaceAll(RegExp(r'[xX×*]'), '')) ?? 0;
  double? get unitValue => parseMoney(unit.text);
  double? get lineValue => parseMoney(line.text);

  void dispose() {
    name.dispose();
    qty.dispose();
    unit.dispose();
    line.dispose();
  }
}

/// 「万能拍一拍」页。由全局侧栏 / 首页入口 `Navigator.push` 打开。
class UniversalScanPage extends StatefulWidget {
  /// 应用状态（服务端地址与 API Key 来源）。
  final AppState state;

  /// 端侧预处理服务；为空时使用默认 [VisionPreprocessService]。
  final VisionPreprocessService? preprocessService;

  /// 选图器；默认使用 image_picker。测试注入假选择器。
  final ScanImagePicker? picker;

  /// 识别调用；默认 `POST /api/recognize-image`。测试注入假识别器。
  final ScanRecognizer? recognizer;

  /// 小票入账调用；默认 `POST /api/receipts/commit`。测试注入假入账器。
  final ScanReceiptCommitter? receiptCommitter;

  /// 单次最多上传图片数（默认且最多 3，受服务端上限约束）。
  final int maxImages;

  /// 初始模式：`auto`（默认）或 `receipt`。
  final String initialMode;

  /// 非空时表示本页是被采购填写区以「拍小票」打开的：小票核对区不再直接
  /// 「确认入账」，而是把可编辑的商品行与实付作为 [ScanReceiptDraft] 返回，
  /// 按钮文案即本参数（例如「带回采购清单」）。
  final String? returnToPurchaseLabel;

  /// 原扫描页「带入已有采购」时可预置的采购清单号；为空则让用户输入。
  final String? initialPurchaseRunId;

  /// 测试/后续接入清单选择器的注入点：返回选中的采购清单号，null 表示取消。
  final Future<String?> Function(BuildContext context, String? initialRunId)?
  purchaseRunPicker;

  const UniversalScanPage({
    super.key,
    required this.state,
    this.preprocessService,
    this.picker,
    this.recognizer,
    this.receiptCommitter,
    this.maxImages = 3,
    this.initialMode = 'auto',
    this.returnToPurchaseLabel,
    this.initialPurchaseRunId,
    this.purchaseRunPicker,
  });

  @override
  State<UniversalScanPage> createState() => _UniversalScanPageState();
}

class _UniversalScanPageState extends State<UniversalScanPage> {
  late String _mode;
  late final int _maxImages;
  late final VisionPreprocessService _preprocess;
  late final ScanImagePicker _picker;
  late final ScanRecognizer _recognizer;
  late final ScanReceiptCommitter _committer;
  final ImagePicker _imagePicker = ImagePicker();

  final List<_ScannedImage> _images = <_ScannedImage>[];
  bool _picking = false;
  bool _preprocessing = false;
  bool _recognizing = false;
  bool _committing = false;

  String? _error;
  Map<String, dynamic>? _result;
  String? _detectedKind;

  // 小票核对状态
  final List<_ReceiptLineEditor> _editors = <_ReceiptLineEditor>[];
  ReceiptDraft? _receipt;
  String? _receiptId;
  Set<String> _selectedShoppingIds = <String>{};
  bool _linkMatchedPayment = true;
  bool _committed = false;
  bool _subtotalTouched = false;
  bool _paidTouched = false;
  String? _commitError;
  Map<String, dynamic>? _commitResult;
  bool _syncing = false;
  String? _purchaseRunId;
  bool _purchaseBusy = false;
  bool _purchaseEntered = false;
  String? _purchaseError;

  final TextEditingController _merchantCtrl = TextEditingController();
  final TextEditingController _occurredCtrl = TextEditingController();
  final TextEditingController _subtotalCtrl = TextEditingController();
  final TextEditingController _discountCtrl = TextEditingController();
  final TextEditingController _paidCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _mode = widget.initialMode == 'receipt' ? 'receipt' : 'auto';
    _maxImages = widget.maxImages.clamp(1, 3);
    _preprocess = widget.preprocessService ?? VisionPreprocessService();
    _picker =
        widget.picker ?? ((source) => _systemPicker(_imagePicker, source));
    _recognizer = widget.recognizer ?? _httpRecognize;
    _committer = widget.receiptCommitter ?? _httpCommit;
    final presetRun = (widget.initialPurchaseRunId ?? '').trim();
    if (presetRun.isNotEmpty) _purchaseRunId = presetRun;
    _merchantCtrl.addListener(_onMetaEdited);
    _occurredCtrl.addListener(_onMetaEdited);
    _subtotalCtrl.addListener(_onSubtotalEdited);
    _discountCtrl.addListener(_onDiscountEdited);
    _paidCtrl.addListener(_onPaidEdited);
  }

  @override
  void dispose() {
    for (final ed in _editors) {
      ed.dispose();
    }
    _editors.clear();
    _merchantCtrl.dispose();
    _occurredCtrl.dispose();
    _subtotalCtrl.dispose();
    _discountCtrl.dispose();
    _paidCtrl.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 网络：默认识别 / 入账实现（使用 state.serverUrl + state.apiKey）
  // ---------------------------------------------------------------------------

  Map<String, String> _headers({required bool stream}) => <String, String>{
    'Content-Type': 'application/json',
    'Accept': stream ? 'application/json' : 'application/json',
    if (widget.state.apiKey.trim().isNotEmpty)
      'X-API-Key': widget.state.apiKey.trim(),
  };

  Future<Map<String, dynamic>> _httpRecognize(ScanRecognizeRequest req) async {
    // §6.2 设备端发送前最后一道检查：OCR 不可用/失败、未识别到文字或含敏感内容时，
    // 在打开任何 HTTP 请求之前直接拒绝；不能依赖服务端收到图片后再拒绝。
    final guard = checkClientImageForCloud(
      ocrText: req.ocrHint,
      kind: req.kind,
    );
    if (guard.blocked) {
      throw ScanRecognizeException(guard.reason ?? '图片未通过本机隐私预检，不会上传云端模型。');
    }
    final base = _normalizeBase(widget.state.serverUrl);
    if (base.isEmpty) {
      throw const ScanRecognizeException('尚未连接服务器，请先在设置中配置服务端地址');
    }
    // §6.2 最终出站载荷：随 ocr_hint 上送的本机 OCR 文本先脱敏取件凭证与手机号；
    // images_base64 属于不透明字段保持原样，小票品名、金额不受影响。
    final outboundBody = scrubClientCloudPayload(req.toJson());
    http.Response resp;
    try {
      resp = await http
          .post(
            Uri.parse('$base/api/recognize-image'),
            headers: _headers(stream: false),
            body: jsonEncode(outboundBody),
          )
          .timeout(const Duration(seconds: 120));
    } on TimeoutException {
      throw const ScanRecognizeException('识别超时（云端模型繁忙），请稍后重试或换一张更清晰的图片');
    } catch (e) {
      throw ScanRecognizeException('无法连接服务器：${_scanErrText(e)}');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {
      decoded = null;
    }
    if (resp.statusCode >= 200 && resp.statusCode < 300 && decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    final msg =
        _bodyMessage(decoded, resp.body) ??
        (resp.statusCode == 404
            ? '服务端暂不支持万能识别（/api/recognize-image），请升级服务端'
            : '识别失败（HTTP ${resp.statusCode}）');
    throw ScanRecognizeException(msg, statusCode: resp.statusCode);
  }

  Future<Map<String, dynamic>> _httpCommit(Map<String, dynamic> payload) async {
    final base = _normalizeBase(widget.state.serverUrl);
    if (base.isEmpty) {
      throw const ScanCommitException(
        '尚未连接服务器，编辑内容已保留，连接后可重试',
        notSupported: true,
      );
    }
    http.Response resp;
    try {
      resp = await http
          .post(
            Uri.parse('$base/api/receipts/commit'),
            headers: _headers(stream: false),
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw const ScanCommitException('入账请求超时，编辑内容已保留，请检查网络后重试');
    } catch (e) {
      throw ScanCommitException('无法连接服务器：${_scanErrText(e)}（编辑内容已保留）');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {
      decoded = null;
    }
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return <String, dynamic>{'ok': true};
    }
    final code = resp.statusCode;
    if (code == 404 || code == 405 || code == 501) {
      throw ScanCommitException(
        '服务端暂未开放小票入账接口（/api/receipts/commit，HTTP $code）。你的编辑结果已完整保留，稍后可重试。',
        statusCode: code,
        notSupported: true,
      );
    }
    final msg = _bodyMessage(decoded, resp.body) ?? '入账失败（HTTP $code）';
    throw ScanCommitException(msg, statusCode: code);
  }

  // ---------------------------------------------------------------------------
  // 选图 / 预处理 / 移除
  // ---------------------------------------------------------------------------

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _pick(ImageSource source) async {
    if (_picking || _preprocessing || _recognizing) return;
    final remaining = _maxImages - _images.length;
    if (remaining <= 0) {
      _showSnack('最多上传 $_maxImages 张图片，可先移除已有图片再选');
      return;
    }
    setState(() {
      _picking = true;
      _error = null;
    });
    List<XFile> picked;
    try {
      picked = await _picker(source);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _picking = false;
        _error = '选择图片失败：${_scanErrText(e)}';
      });
      return;
    }
    if (!mounted) return;
    if (picked.isEmpty) {
      setState(() => _picking = false);
      return;
    }
    final accepted = picked.take(remaining).toList(growable: false);
    final dropped = picked.length - accepted.length;
    setState(() {
      _picking = false;
      _preprocessing = true;
    });
    if (dropped > 0) {
      _showSnack('最多上传 $_maxImages 张，已保留前 ${accepted.length} 张');
    }
    final added = <_ScannedImage>[];
    final failures = <String>[];
    for (final file in accepted) {
      try {
        final result = await _preprocess.process(file);
        // §6.2：按本机 OCR 结果做隐私预检；无法判定（OCR 不可用/失败/无文字）或命中
        // 敏感内容时标记为 blocked，后续提交一律拦截，图片只在本机保留。
        final boundary = checkClientImageForCloud(
          ocrText: result.ocrHint,
          localOcrError: result.ocrError,
        );
        added.add(
          _ScannedImage(file: file, result: result, boundary: boundary),
        );
      } catch (e) {
        failures.add(_scanErrText(e, fallback: '图片处理失败'));
      }
    }
    if (!mounted) return;
    final blocked = added
        .where((e) => e.boundary.blocked)
        .toList(growable: false);
    setState(() {
      _preprocessing = false;
      if (added.isNotEmpty) {
        // 新增图片后旧识别结果失效：清空结果（含未提交的核对编辑），避免张冠李戴。
        _result = null;
        _detectedKind = null;
        _clearReceipt();
        _images.addAll(added);
      }
      final notes = <String>[...failures];
      if (blocked.isNotEmpty) {
        notes.add(
          '有 ${blocked.length} 张图片未通过本机隐私预检，不会上传云端模型。'
          '${blocked.first.boundary.reason ?? ''}',
        );
      }
      _error = notes.isEmpty ? null : notes.join('；');
    });
    if (blocked.isNotEmpty) {
      _showSnack(blocked.first.boundary.reason ?? '图片未通过本机隐私预检，不会上传云端模型。');
    }
  }

  void _removeImage(int index) {
    if (_picking || _preprocessing || _recognizing || _committing) return;
    if (index < 0 || index >= _images.length) return;
    setState(() {
      _images.removeAt(index);
      _result = null;
      _detectedKind = null;
      _error = null;
      _clearReceipt();
    });
  }

  void _setMode(String mode) {
    if (mode == _mode || _picking || _preprocessing || _recognizing) return;
    setState(() => _mode = mode);
  }

  void _resetScan() {
    if (_recognizing || _committing) return;
    setState(() {
      _images.clear();
      _result = null;
      _detectedKind = null;
      _error = null;
      _clearReceipt();
    });
  }

  // ---------------------------------------------------------------------------
  // 识别
  // ---------------------------------------------------------------------------

  Future<void> _submit() async {
    if (_recognizing || _preprocessing || _picking || _images.isEmpty) return;
    final kind = _mode == 'receipt' ? 'receipt' : 'auto';
    final images = List<_ScannedImage>.of(_images);
    // §6.2：真正发出请求前按当前识图类型再判定一次。OCR 不可用/失败、无文字或
    // 命中健康/用药、证件、敏感保单的图片一律不上传（fail-closed），保留本机图片与
    // 本机 OCR 文本，用户可用「图片取字」或手动录入继续。
    AiBoundaryCheckResult? blockedCheck;
    for (final img in images) {
      final r = img.result;
      final check = checkClientImageForCloud(
        ocrText: r.ocrHint,
        kind: kind == 'auto' ? null : kind,
        localOcrError: r.ocrError,
      );
      if (check.blocked) {
        blockedCheck = check;
        break;
      }
    }
    if (blockedCheck != null) {
      final reason = blockedCheck.reason ?? '图片未通过本机隐私预检，不会上传云端模型。';
      setState(() {
        _error = reason;
        _result = null;
        _detectedKind = null;
      });
      _showSnack(reason);
      return;
    }
    final encoded = <String>[];
    final hints = <String>[];
    for (final img in images) {
      final r = img.result;
      final b64 = base64Encode(r.bytes);
      // 压缩结果一律为 JPEG；降级直传的非 JPEG 原图用 data URL 携带自身 MIME（服务端支持 data URL）。
      encoded.add(
        r.mimeType == 'image/jpeg' ? b64 : 'data:${r.mimeType};base64,$b64',
      );
      final hint = r.ocrHint?.trim() ?? '';
      if (hint.isNotEmpty) hints.add(hint);
    }
    var ocrHint = hints.join('\n\n');
    if (ocrHint.length > kVisionOcrHintMaxChars)
      ocrHint = ocrHint.substring(0, kVisionOcrHintMaxChars);
    final request = ScanRecognizeRequest(
      kind: kind,
      imagesBase64: encoded,
      mime: 'image/jpeg',
      ocrHint: ocrHint.isEmpty ? null : ocrHint,
    );
    setState(() {
      _recognizing = true;
      _error = null;
      _result = null;
      _detectedKind = null;
      _clearReceipt();
    });
    try {
      final resp = await _recognizer(request);
      if (!mounted) return;
      setState(() {
        _recognizing = false;
        _applyResult(resp);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _recognizing = false;
        _error = _scanErrText(e, fallback: '识别失败，请稍后重试');
      });
    }
  }

  /// 应用识别结果（必须在 setState 内调用）。
  void _applyResult(Map<String, dynamic> resp) {
    final kind = (resp['kind'] ?? '').toString().trim();
    final detectedRaw = (resp['detected_kind'] ?? '').toString().trim();
    final receiptRaw = resp['receipt'];
    final hasReceiptObj = receiptRaw is Map && receiptRaw.isNotEmpty;
    final isReceipt =
        kind == 'receipt' ||
        detectedRaw == 'receipt' ||
        (kind.isEmpty && hasReceiptObj);
    _result = resp;
    if (isReceipt) {
      _detectedKind = 'receipt';
      _enterReceipt(ReceiptDraft.fromRecognition(resp));
      return;
    }
    if (detectedRaw.isNotEmpty) {
      _detectedKind = detectedRaw;
    } else if (kind.isNotEmpty && kind != 'auto') {
      _detectedKind = kind;
    } else {
      _detectedKind = 'unknown';
    }
  }

  // ---------------------------------------------------------------------------
  // 小票核对：状态同步与合计校验
  // ---------------------------------------------------------------------------

  String _randomSuffix() => math.Random().nextInt(0x7fffffff).toRadixString(36);

  void _clearReceipt() {
    for (final ed in _editors) {
      ed.dispose();
    }
    _editors.clear();
    _receipt = null;
    _receiptId = null;
    _selectedShoppingIds = <String>{};
    _linkMatchedPayment = true;
    _committed = false;
    _commitError = null;
    _commitResult = null;
    _subtotalTouched = false;
    _paidTouched = false;
    _syncing = true;
    _merchantCtrl.clear();
    _occurredCtrl.clear();
    _subtotalCtrl.clear();
    _discountCtrl.clear();
    _paidCtrl.clear();
    _syncing = false;
  }

  void _enterReceipt(ReceiptDraft draft) {
    for (final ed in _editors) {
      ed.dispose();
    }
    _editors.clear();
    _receipt = draft;
    _receiptId =
        draft.receiptId ??
        'rcpt_${DateTime.now().millisecondsSinceEpoch}_${_randomSuffix()}';
    _selectedShoppingIds = draft.matchedShoppingIds.toSet();
    _linkMatchedPayment = true;
    _committed = false;
    _commitError = null;
    _commitResult = null;
    _subtotalTouched = false;
    _paidTouched = false;
    _syncing = true;
    _merchantCtrl.text = draft.merchant;
    _occurredCtrl.text = draft.occurredAt;
    _subtotalCtrl.text = moneyInputText(draft.subtotal);
    _discountCtrl.text = moneyInputText(draft.discount);
    _paidCtrl.text = moneyInputText(draft.paidAmount);
    for (final line in draft.items) {
      _editors.add(_makeEditor(line));
    }
    _syncing = false;
  }

  _ReceiptLineEditor _makeEditor(ReceiptLine line) {
    final ed = _ReceiptLineEditor(line);
    ed.name.addListener(() {
      if (_syncing) return;
      _onLineEdited(ed, recomputeLine: false);
    });
    ed.qty.addListener(() {
      if (_syncing) return;
      _onLineEdited(ed, recomputeLine: true);
    });
    ed.unit.addListener(() {
      if (_syncing) return;
      _onLineEdited(ed, recomputeLine: true);
    });
    ed.line.addListener(() {
      if (_syncing) return;
      _onLineEdited(ed, recomputeLine: false);
    });
    return ed;
  }

  /// 行内任意字段被用户编辑：数量/单价变化时自动重算行小计，再校验整单合计。
  void _onLineEdited(_ReceiptLineEditor ed, {required bool recomputeLine}) {
    if (recomputeLine) {
      final computed = moneyRound(ed.qtyValue * (ed.unitValue ?? 0));
      _syncing = true;
      ed.line.text = moneyInputText(computed);
      _syncing = false;
    }
    _syncDraftFromEditors();
    _recalculate(
      recomputeSubtotal: !_subtotalTouched,
      recomputePaid: !_paidTouched,
    );
    _onUserEdited();
  }

  void _onMetaEdited() {
    if (_syncing) return;
    final draft = _receipt;
    if (draft != null) {
      draft.merchant = _merchantCtrl.text;
      draft.occurredAt = _occurredCtrl.text;
    }
    _onUserEdited();
  }

  void _onSubtotalEdited() {
    if (_syncing) return;
    _subtotalTouched = true;
    _recalculate(recomputeSubtotal: false, recomputePaid: !_paidTouched);
    _onUserEdited();
  }

  void _onDiscountEdited() {
    if (_syncing) return;
    _recalculate(recomputeSubtotal: false, recomputePaid: !_paidTouched);
    _onUserEdited();
  }

  void _onPaidEdited() {
    if (_syncing) return;
    _paidTouched = true;
    _syncDraftTotals();
    _onUserEdited();
  }

  void _onUserEdited() {
    // 用户修改了已入账内容：撤销「已入账」标记，允许修正后以同一 receipt_id 幂等重提。
    _committed = false;
    _commitResult = null;
    _commitError = null;
    if (mounted) setState(() {});
  }

  double get _lineSum {
    var sum = 0.0;
    for (final ed in _editors) {
      sum += parseMoney(ed.line.text) ?? 0;
    }
    return moneyRound(sum);
  }

  double? get _subtotalValue => parseMoney(_subtotalCtrl.text);
  double get _discountValue => parseMoney(_discountCtrl.text) ?? 0;
  double? get _paidValue => parseMoney(_paidCtrl.text);

  void _syncDraftFromEditors() {
    final draft = _receipt;
    if (draft == null) return;
    draft.items = <ReceiptLine>[
      for (final ed in _editors)
        ReceiptLine(
          name: ed.name.text.trim(),
          qty: ed.qty.text.trim(),
          unitPrice: ed.unitValue,
          lineTotal: ed.lineValue,
          isFood: ed.isFood,
          estShelfDays: ed.estShelfDays,
        ),
    ];
  }

  void _syncDraftTotals() {
    final draft = _receipt;
    if (draft == null) return;
    final subtotal = _subtotalValue ?? _lineSum;
    final discount = parseMoney(_discountCtrl.text) ?? 0;
    final paid = _paidValue ?? moneyRound(subtotal - discount);
    draft.subtotal = subtotal;
    draft.discount = discount;
    draft.paidAmount = paid;
  }

  /// 重算合计：subtotal 未手动改过时跟随行合计；实付未手动改过时跟随「小计 − 优惠」。
  void _recalculate({
    required bool recomputeSubtotal,
    required bool recomputePaid,
  }) {
    final sum = _lineSum;
    final subtotal = recomputeSubtotal ? sum : (_subtotalValue ?? sum);
    final discount = _discountValue;
    _syncing = true;
    if (recomputeSubtotal) _subtotalCtrl.text = moneyInputText(subtotal);
    if (recomputePaid)
      _paidCtrl.text = moneyInputText(moneyRound(subtotal - discount));
    _syncing = false;
    _syncDraftTotals();
  }

  /// 阻断入账的校验问题（合计不一致 / 金额非法 / 行不完整）。
  List<String> get _receiptIssues {
    final out = <String>[];
    if (_receipt == null) return out;
    if (_editors.isEmpty) out.add('至少需要一条商品行');
    for (var i = 0; i < _editors.length; i++) {
      final ed = _editors[i];
      if (ed.name.text.trim().isEmpty) out.add('第 ${i + 1} 行商品名称为空');
      if (ed.qtyValue <= 0) out.add('第 ${i + 1} 行数量无效');
      if (ed.lineValue == null) out.add('第 ${i + 1} 行小计格式不正确');
    }
    final sum = _lineSum;
    final sub = _subtotalValue;
    if (sub == null) {
      out.add('小计为空或格式不正确');
    } else if ((sub - sum).abs() > 0.005) {
      out.add(
        '小计 ${formatReceiptMoney(sub)} 与商品行合计 ${formatReceiptMoney(sum)} 不一致（差 ${formatReceiptMoney(moneyRound(sub - sum))}）',
      );
    }
    final discountRaw = _discountCtrl.text.trim();
    final discount = parseMoney(discountRaw);
    if (discountRaw.isNotEmpty && discount == null) out.add('优惠金额格式不正确');
    final discountValue = discount ?? 0;
    final expected = moneyRound((sub ?? sum) - discountValue);
    final paid = _paidValue;
    if (paid == null) {
      out.add('实付金额为空或格式不正确');
    } else if ((paid - expected).abs() > 0.005) {
      out.add(
        '实付 ${formatReceiptMoney(paid)} 与小计 − 优惠 ${formatReceiptMoney(expected)} 不一致',
      );
    }
    return out;
  }

  /// 不阻断入账的提醒（如商户为空）。
  List<String> get _receiptSoftHints {
    final out = <String>[];
    if (_merchantCtrl.text.trim().isEmpty) out.add('未填写商户名称，建议补充后再入账');
    return out;
  }

  void _addItem() {
    if (_committing) return;
    final ed = _makeEditor(
      ReceiptLine(
        name: '',
        qty: '1',
        unitPrice: null,
        lineTotal: null,
        isFood: true,
      ),
    );
    _syncing = true;
    ed.line.text = '';
    _syncing = false;
    _editors.add(ed);
    _syncDraftFromEditors();
    _recalculate(
      recomputeSubtotal: !_subtotalTouched,
      recomputePaid: !_paidTouched,
    );
    _onUserEdited();
  }

  void _removeItem(int index) {
    if (_committing) return;
    if (index < 0 || index >= _editors.length) return;
    _editors.removeAt(index).dispose();
    _syncDraftFromEditors();
    _recalculate(
      recomputeSubtotal: !_subtotalTouched,
      recomputePaid: !_paidTouched,
    );
    _onUserEdited();
  }

  void _toggleFood(int index, bool value) {
    if (_committing) return;
    if (index < 0 || index >= _editors.length) return;
    _editors[index].isFood = value;
    _syncDraftFromEditors();
    _syncDraftTotals();
    _onUserEdited();
  }

  void _toggleShoppingItem(String id, bool selected) {
    if (_committing) return;
    _selectedShoppingIds = Set<String>.of(_selectedShoppingIds);
    if (selected) {
      _selectedShoppingIds.add(id);
    } else {
      _selectedShoppingIds.remove(id);
    }
    _onUserEdited();
  }

  // ---------------------------------------------------------------------------
  // B2：把核对后的可编辑商品行与实付带回采购 / 单独记账（本页不直接入账）
  // ---------------------------------------------------------------------------

  String get _returnToPurchaseLabel =>
      (widget.returnToPurchaseLabel ?? '').trim();

  /// 把当前小票核对区的草稿转成采购草稿；只含商品行、实付、商户、时间文本。
  ScanReceiptDraft? _buildPurchaseDraft(StringBuffer why) {
    if (_receipt == null) {
      why.write('还没有可带回的小票明细');
      return null;
    }
    final issues = _receiptIssues;
    if (issues.isNotEmpty) {
      why.write('请先修正：${issues.join('；')}');
      return null;
    }
    final paid = _paidValue;
    if (paid == null || paid <= 0) {
      why.write('请先填写大于 0 的实付金额');
      return null;
    }
    _syncDraftFromEditors();
    final lines = <ScanReceiptLineDraft>[
      for (final ed in _editors)
        ScanReceiptLineDraft(
          name: ed.name.text.trim(),
          qty: ed.qty.text.trim(),
          lineTotalCents: ed.lineValue == null
              ? null
              : (ed.lineValue! * 100).round(),
        ),
    ];
    final draft = ScanReceiptDraft(
      lines: lines,
      paidCents: (paid * 100).round(),
      merchant: _merchantCtrl.text.trim(),
      occurredAt: _occurredCtrl.text.trim(),
    );
    final problems = draft.validateForPurchase();
    if (problems.isNotEmpty) {
      why.write(problems.join('；'));
      return null;
    }
    return draft;
  }

  Future<String?> _askPurchaseRunId(
    BuildContext context,
    String? initialRunId,
  ) async {
    // 优先列出当前已确认账号本机可继续的采购清单（仅取有 runId 的未完成待确认项）。
    final localRunIds = <String, String>{};
    if ((initialRunId ?? '').trim().isNotEmpty) {
      localRunIds[initialRunId!.trim()] = '当前选中的清单';
    }
    try {
      final pending = await PurchaseFlowRepository(widget.state).listPending();
      for (final p in pending) {
        final rid = (p.runId ?? '').trim();
        if (rid.isEmpty) continue;
        final label = (p.merchantLabels ?? '').trim().isEmpty
            ? '未完成采购（${p.phaseLabel}）'
            : '${p.merchantLabels!.trim()} · ${p.phaseLabel}';
        localRunIds.putIfAbsent(rid, () => label);
      }
    } catch (_) {}
    if (!context.mounted) return null;

    final ctrl = TextEditingController(text: initialRunId ?? '');
    var showManual = localRunIds.isEmpty && (initialRunId ?? '').isNotEmpty;
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          scrollable: true,
          title: const Text('带入本人采购清单'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (localRunIds.isNotEmpty) ...<Widget>[
                const Text('本机可继续的本人采购清单：'),
                const SizedBox(height: 6),
                for (final entry in localRunIds.entries)
                  ListTile(
                    key: ValueKey('scan_purchase_local_run_${entry.key}'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.shopping_bag_outlined, size: 18),
                    title: Text(entry.value),
                    subtitle: Text(entry.key),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(ctx).pop(entry.key),
                  ),
                const SizedBox(height: 6),
              ] else ...<Widget>[
                const Text(
                  '本机暂无可继续的未完成采购清单。你可以直接「单独记账」，或先回家庭购物选商品再拍小票（当前识别内容会保留）。',
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: <Widget>[
                    FilledButton.tonal(
                      key: const ValueKey('scan_purchase_dialog_standalone'),
                      onPressed: () => Navigator.of(ctx).pop('__standalone__'),
                      child: const Text('单独记账'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('scan_purchase_dialog_shopping'),
                      onPressed: () => Navigator.of(ctx).pop('__shopping__'),
                      child: const Text('去家庭购物选商品'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              TextButton.icon(
                key: const ValueKey('scan_purchase_manual_toggle'),
                onPressed: () => setDlg(() => showManual = !showManual),
                icon: Icon(
                  showManual ? Icons.expand_less : Icons.expand_more,
                  size: 18,
                ),
                label: const Text('备用：手动输入本人清单号'),
              ),
              if (showManual) ...<Widget>[
                const SizedBox(height: 6),
                TextField(
                  key: const ValueKey('scan_purchase_run_input'),
                  controller: ctrl,
                  decoration: const InputDecoration(
                    labelText: '本人采购清单号',
                    hintText: '如：pr_…（仅支持本人未完成清单）',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            if (showManual)
              FilledButton(
                key: const ValueKey('scan_purchase_run_confirm'),
                onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
                child: const Text('带入'),
              ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return picked;
  }

  Future<void> _chooseExistingPurchase() async {
    if (_purchaseBusy) return;
    final why = StringBuffer();
    final draft = _buildPurchaseDraft(why);
    if (draft == null) {
      setState(() => _purchaseError = why.toString());
      return;
    }
    final picker = widget.purchaseRunPicker ?? _askPurchaseRunId;
    String? picked;
    try {
      picked = await picker(context, _purchaseRunId);
    } catch (e) {
      if (mounted) setState(() => _purchaseError = '选择采购清单失败：$e');
      return;
    }
    if (!mounted || picked == null) return;
    if (picked == '__standalone__') {
      await _onStandaloneBookkeeping();
      return;
    }
    if (picked == '__shopping__') {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => FamilyHubPage(state: widget.state, initialTab: 0),
        ),
      );
      return;
    }
    final id = picked.trim();
    if (id.isEmpty) {
      setState(() => _purchaseError = '请输入本人采购清单号；或直接点「单独记账」。');
      return;
    }
    await _openPurchaseRun(id, draft);
  }

  Future<void> _openPurchaseRun(String runId, ScanReceiptDraft draft) async {
    setState(() {
      _purchaseRunId = runId;
      _purchaseEntered = true;
      _purchaseBusy = true;
      _purchaseError = null;
    });
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => PurchaseFlowPage(
            state: widget.state,
            initialRunId: runId,
            initialScanDraft: draft,
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _purchaseBusy = false);
    }
  }

  Future<void> _onBringToPurchase() async {
    if (_purchaseBusy) return;
    final why = StringBuffer();
    final draft = _buildPurchaseDraft(why);
    if (draft == null) {
      setState(() => _purchaseError = why.toString());
      return;
    }
    if (_returnToPurchaseLabel.isNotEmpty) {
      setState(() {
        _purchaseError = null;
        _purchaseEntered = true;
      });
      Navigator.of(context).pop(draft);
      return;
    }
    final runId = _purchaseRunId;
    if (runId != null && runId.isNotEmpty) {
      await _openPurchaseRun(runId, draft);
    } else {
      await _chooseExistingPurchase();
    }
  }

  Future<void> _onStandaloneBookkeeping() async {
    if (_purchaseBusy) return;
    final why = StringBuffer();
    final draft = _buildPurchaseDraft(why);
    if (draft == null) {
      setState(() => _purchaseError = why.toString());
      return;
    }
    setState(() {
      _purchaseEntered = true;
      _purchaseBusy = true;
      _purchaseError = null;
    });
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => PurchaseFlowPage(
            state: widget.state,
            initialScanDraft: draft,
            standaloneDraft: true,
            title: '单独记账',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _purchaseBusy = false);
    }
  }

  Widget _purchaseHandoffCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final returnLabel = _returnToPurchaseLabel;
    return Card(
      key: const ValueKey('scan_purchase_handoff_card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.shopping_cart_checkout, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '带回采购',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              returnLabel.isNotEmpty
                  ? '只把可编辑的商品行与实付带回刚才的采购清单填写区；不会在这里直接入账，取消也不会产生任何记录。'
                  : '只把可编辑的商品行与实付带入采购核对页（可选已有采购，或单独记账）；由采购核对页确认后统一提交一次，这里不会直接入账。',
              style: TextStyle(
                fontSize: 12.5,
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            if ((_purchaseError ?? '').trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                _purchaseError!.trim(),
                key: const ValueKey('scan_purchase_error'),
                style: TextStyle(fontSize: 12.5, color: cs.error),
              ),
            ],
            const SizedBox(height: 8),
            if (returnLabel.isNotEmpty)
              FilledButton.icon(
                key: const ValueKey('scan_bring_to_purchase'),
                onPressed: _purchaseBusy ? null : _onBringToPurchase,
                icon: const Icon(Icons.shopping_cart_checkout, size: 18),
                label: Text(returnLabel),
              )
            else ...<Widget>[
              if (_purchaseRunId != null) ...<Widget>[
                FilledButton.icon(
                  key: const ValueKey('scan_bring_to_purchase'),
                  onPressed: _purchaseBusy ? null : _onBringToPurchase,
                  icon: const Icon(Icons.shopping_cart_checkout, size: 18),
                  label: Text('带回已有采购（${_purchaseRunId!}）'),
                ),
                TextButton(
                  key: const ValueKey('scan_change_purchase_run'),
                  onPressed: _purchaseBusy ? null : _chooseExistingPurchase,
                  child: const Text('换一份采购清单'),
                ),
              ] else
                OutlinedButton.icon(
                  key: const ValueKey('scan_choose_purchase_run'),
                  onPressed: _purchaseBusy ? null : _chooseExistingPurchase,
                  icon: const Icon(
                    Icons.playlist_add_check_circle_outlined,
                    size: 18,
                  ),
                  label: const Text('带入已有采购'),
                ),
              const SizedBox(height: 4),
              OutlinedButton.icon(
                key: const ValueKey('scan_standalone_bookkeeping'),
                onPressed: _purchaseBusy ? null : _onStandaloneBookkeeping,
                icon: const Icon(Icons.receipt_long_outlined, size: 18),
                label: const Text('单独记账'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Map<String, dynamic> _buildCommitPayload() {
    final draft = _receipt!;
    _syncDraftFromEditors();
    _syncDraftTotals();
    return draft.toCommitPayload(
      receiptId: _receiptId!,
      selectedShoppingIds: _selectedShoppingIds,
      linkMatchedPayment: _linkMatchedPayment,
    );
  }

  Future<void> _commitReceipt() async {
    final draft = _receipt;
    if (draft == null || _committing || _committed) return;
    final issues = _receiptIssues;
    if (issues.isNotEmpty) {
      setState(() => _commitError = '请先修正：${issues.join('；')}');
      return;
    }
    final payload = _buildCommitPayload();
    setState(() {
      _committing = true;
      _commitError = null;
      _commitResult = null;
    });
    try {
      final result = await _committer(payload);
      if (!mounted) return;
      // 服务端「一拍四联」可能 200 + status='partial'（部分步骤失败、其余已落库）：
      // 此时不能显示「已入账」并锁死按钮——已成功的步骤服务端会缓存，再次提交只重试失败步骤。
      final partial =
          result['ok'] == false ||
          (result['status'] != null && result['status'] != 'completed');
      setState(() {
        _committing = false;
        _committed = !partial;
        _commitResult = result;
        _commitError = partial ? _partialCommitMessage(result) : null;
      });
    } catch (e) {
      if (!mounted) return;
      // 失败时不清空任何编辑状态：用户修改的商户/行/合计全部保留。
      setState(() {
        _committing = false;
        _committed = false;
        _commitError = _scanErrText(e, fallback: '入账失败，请稍后重试');
      });
    }
  }

  /// 把服务端 partial 回执（未完成步骤 + 各步骤 error.message）拼成一段可读说明。
  String _partialCommitMessage(Map<String, dynamic> result) {
    String stepLabel(String step) {
      switch (step) {
        case 'transaction':
          return '记账';
        case 'shopping':
          return '勾选购物清单';
        case 'pantry':
          return '食材入冰箱';
        case 'prices':
          return '记录商品价格';
        default:
          return step;
      }
    }

    final details = <String>[];
    for (final step in const <String>[
      'transaction',
      'shopping',
      'pantry',
      'prices',
    ]) {
      final raw = result[step];
      if (raw is! Map) continue;
      if (raw['ok'] == false) {
        final err = raw['error'];
        String? msg;
        if (err is Map) {
          final m = (err['message'] ?? err['code'] ?? '').toString().trim();
          if (m.isNotEmpty) msg = m;
        } else if (err != null && err.toString().trim().isNotEmpty) {
          msg = err.toString().trim();
        }
        details.add('${stepLabel(step)}失败${msg == null ? '' : '（$msg）'}');
      }
    }
    final pendingRaw = result['pending_steps'];
    final pending = <String>[
      if (pendingRaw is List)
        for (final p in pendingRaw)
          if (p != null && p.toString().trim().isNotEmpty)
            stepLabel(p.toString().trim()),
    ];
    final head = details.isNotEmpty
        ? details.join('；')
        : (pending.isNotEmpty ? '未完成步骤：${pending.join('、')}' : '部分步骤未完成');
    final retry = pending.isNotEmpty ? pending.join('、') : '未完成的步骤';
    return '$head。已成功的步骤不会重复入账，再次点「确认入账」只会重试$retry。';
  }

  // ---------------------------------------------------------------------------
  // 构建：页面骨架
  // ---------------------------------------------------------------------------

  bool get _inputLocked =>
      _picking || _preprocessing || _recognizing || _committing;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('万能拍一拍'),
        actions: [
          IconButton(
            tooltip: '图片取字',
            icon: const Icon(Icons.text_snippet_outlined, size: 21),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => const ImageExtractPage()),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 28),
          children: <Widget>[
            _modeCard(context),
            const SizedBox(height: 10),
            _imagesCard(context),
            const SizedBox(height: 10),
            if (_recognizing) _recognizingCard(context),
            if (_error != null) _errorBanner(context),
            if (_result != null && _detectedKind != null)
              _resultSection(context),
            if (_result == null && !_recognizing) _introCard(context),
          ],
        ),
      ),
    );
  }

  Widget _modeCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.auto_awesome, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '拍什么？',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                ChoiceChip(
                  key: const Key('scan_mode_auto'),
                  avatar: const Icon(Icons.camera_alt_outlined, size: 18),
                  label: const Text('自动识别'),
                  selected: _mode == 'auto',
                  onSelected: (_) => _setMode('auto'),
                ),
                ChoiceChip(
                  key: const Key('scan_mode_receipt'),
                  avatar: const Icon(Icons.receipt_long_outlined, size: 18),
                  label: const Text('小票拆单'),
                  selected: _mode == 'receipt',
                  onSelected: (_) => _setMode('receipt'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _mode == 'auto'
                  ? '自动识别小票、快递、课表、成绩单、证件、用药、食材、购物清单等，并给出下一步动作。'
                  : '按商超/外卖小票逐行核对：可改商品、数量、单价与合计，确认后入账（含防重记账与购物清单联动）。',
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _imagesCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final busy = _inputLocked;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '待识别图片（${_images.length}/$_maxImages）',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                if (_preprocessing)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (_images.isEmpty)
              Container(
                key: const Key('scan_images_empty'),
                padding: const EdgeInsets.symmetric(
                  vertical: 16,
                  horizontal: 10,
                ),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  children: <Widget>[
                    Icon(
                      Icons.add_photo_alternate_outlined,
                      size: 30,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '拍照或从相册选图，最多 $_maxImages 张（长小票/多页课表可连拍）',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '上传前自动压缩到 ≤400KB，弱网更省时',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              )
            else
              for (var i = 0; i < _images.length; i++) _imageTile(context, i),
            if (_preprocessing)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '正在端侧压缩与预检，请稍候…',
                  key: const Key('scan_preprocessing'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const Key('scan_pick_camera'),
                  onPressed: busy ? null : () => _pick(ImageSource.camera),
                  icon: const Icon(Icons.photo_camera_outlined, size: 18),
                  label: const Text('拍照'),
                ),
                OutlinedButton.icon(
                  key: const Key('scan_pick_gallery'),
                  onPressed: busy ? null : () => _pick(ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: const Text('相册'),
                ),
                FilledButton.icon(
                  key: const Key('scan_submit'),
                  onPressed: busy || _images.isEmpty ? null : _submit,
                  icon: _recognizing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.auto_awesome, size: 18),
                  label: Text(_recognizing ? '识别中…' : '开始识别'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _imageTile(BuildContext context, int i) {
    final cs = Theme.of(context).colorScheme;
    final img = _images[i];
    final r = img.result;
    final degraded = r.degraded;
    final guard = checkClientImageForCloud(
      ocrText: r.ocrHint,
      kind: _mode == 'receipt' ? 'receipt' : null,
      localOcrError: r.ocrError,
    );
    final blocked = guard.blocked;
    final ocrText = r.hasOcrHint
        ? '端侧 OCR 已提取 ${r.ocrHint!.length} 字'
        : (r.ocrError != null
              ? '端侧 OCR 不可用，图片仅在本机保留，不会上传云端'
              : '未提取到端侧 OCR 文本，图片仅在本机保留，不会上传云端');
    final blockedHint =
        guard.reasonCode == 'client_boundary_blocked_recognize_kind'
        ? '该类型图片只在本机处理'
        : (guard.reasonCode == 'client_boundary_blocked_image_undecidable'
              ? '未通过本机隐私预检（无法确认图片内容）'
              : '未通过本机隐私预检（含受限内容）');
    return Container(
      key: ValueKey('scan_image_$i'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: (degraded || blocked)
            ? _kScanOrangeBg.withValues(alpha: 0.55)
            : cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: (degraded || blocked)
              ? _kScanOrangeBorder
              : cs.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.memory(
              r.bytes,
              width: 56,
              height: 56,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => Container(
                width: 56,
                height: 56,
                color: cs.surfaceContainerHighest,
                child: Icon(Icons.image_outlined, color: cs.onSurfaceVariant),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  img.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${formatVisionKb(r.originalBytes)} → ${formatVisionKb(r.compressedBytes)} · 质量 ${r.quality}${r.attempts > 0 ? ' · ${r.attempts} 档' : ''}',
                  key: ValueKey('scan_image_meta_$i'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 2),
                Text(
                  blocked
                      ? '仅在本机保留，不会上传云端；可用右上角「图片取字」在本机取字后手动录入'
                      : (r.withinLimit
                            ? '压缩完成，已满足 ≤${formatVisionKb(kVisionMaxBytes)} 上传要求'
                            : '超出 ${formatVisionKb(kVisionMaxBytes)} 仍尝试上传（降级）'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: (blocked || !r.withinLimit)
                        ? _kScanOrangeFg
                        : _kScanGreenFg,
                  ),
                ),
                if (degraded)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '降级：${r.degradedReason ?? '端侧压缩不可用，已使用原图'}',
                      key: ValueKey('scan_image_degraded_$i'),
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: _kScanOrangeFg,
                        height: 1.35,
                      ),
                    ),
                  ),
                const SizedBox(height: 2),
                Text(
                  ocrText,
                  key: ValueKey('scan_image_ocr_$i'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: r.hasOcrHint ? _kScanBlueFg : cs.onSurfaceVariant,
                  ),
                ),
                if (blocked)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      '$blockedHint：图片仅在本机保留，不会上传云端模型。'
                      '可改用右上角「图片取字」在本机查看文字后手动录入。',
                      key: ValueKey('scan_image_blocked_$i'),
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: _kScanOrangeFg,
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                if (blocked && r.hasOcrHint)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      '本机识别文字（仅供本机查看）：${r.ocrHint!.trim()}',
                      key: ValueKey('scan_image_ocr_preview_$i'),
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            key: ValueKey('scan_remove_image_$i'),
            tooltip: '移除这张图片',
            onPressed: _inputLocked ? null : () => _removeImage(i),
            icon: const Icon(Icons.close, size: 18),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  Widget _recognizingCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('scan_recognizing'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const LinearProgressIndicator(minHeight: 3),
            const SizedBox(height: 8),
            Text(
              _mode == 'receipt'
                  ? '正在按小票逐行拆解（云端 VLM 分析中，约 10-30 秒）…'
                  : '正在自动识别（云端 VLM 分析中，约 10-30 秒）…',
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorBanner(BuildContext context) {
    return Container(
      key: const Key('scan_error'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFDECEC),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE48B8B)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(Icons.error_outline, size: 18, color: Color(0xFFB42318)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$_error',
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: Color(0xFF8A1C13),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _introCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('识别小贴士', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          Text(
            '• 保持光线充足、票据/屏幕完整入镜，文字越清晰识别越准。\n'
            '• 长小票可分别拍上半段和下半段，最多 3 张一起上传。\n'
            '• 端侧 OCR 只用于预提取文本，不联网、不上传图片内容；无 GMS 的设备会自动跳过，仍由云端识别。\n'
            '• 识别结果需你核对后再使用，金额与日期以原始票据为准。',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.6,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 构建：识别结果
  // ---------------------------------------------------------------------------

  Widget _detectedBadge(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final kind = _detectedKind ?? 'unknown';
    return Container(
      key: const Key('scan_detected_kind'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: _kScanBlueBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF9CC1FF)),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.auto_awesome, size: 16, color: _kScanBlueFg),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '检测类型：${scanKindLabel(kind)}${_mode == 'auto' ? '（自动识别）' : ''}',
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: _kScanBlueFg,
              ),
            ),
          ),
          if (_result != null &&
              (_result!['model'] ?? '').toString().trim().isNotEmpty)
            Text(
              (_result!['model'] ?? '').toString(),
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
        ],
      ),
    );
  }

  Widget _resultSection(BuildContext context) {
    if (_detectedKind == 'receipt') {
      return Column(
        key: const Key('scan_receipt_view'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _detectedBadge(context),
          ..._receiptSections(context),
        ],
      );
    }
    return _kindResultView(context);
  }

  // ------------------------------- 非小票结果 -------------------------------

  String _formatFieldValue(dynamic v) {
    if (v == null) return '';
    if (v is String) return v.trim();
    if (v is bool) return v ? '是' : '否';
    if (v is num) {
      if (v is double && v == v.roundToDouble()) return v.round().toString();
      return v.toString();
    }
    if (v is List) {
      return v.map(_formatFieldValue).where((s) => s.isNotEmpty).join('、');
    }
    if (v is Map) {
      return v.entries
          .map((e) {
            final s = _formatFieldValue(e.value);
            return s.isEmpty ? '' : '${scanFieldLabel(e.key.toString())}：$s';
          })
          .where((s) => s.isNotEmpty)
          .join(' · ');
    }
    return v.toString().trim();
  }

  bool _isEmptyValue(dynamic v) {
    if (v == null) return true;
    if (v is String) return v.trim().isEmpty;
    if (v is List) return v.isEmpty;
    if (v is Map) return v.isEmpty;
    return false;
  }

  Widget _fieldRow(
    BuildContext context,
    String key,
    String label,
    String value, {
    bool low = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: ValueKey('scan_field_$key'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: low ? const Color(0xFFFFF6E9) : null,
        borderRadius: BorderRadius.circular(8),
        border: low ? Border.all(color: _kScanOrangeBorder) : null,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 86,
            child: Text(
              label,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? '—' : value,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
                height: 1.4,
              ),
            ),
          ),
          if (low)
            const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Text(
                '低置信',
                style: TextStyle(
                  fontSize: 11,
                  color: _kScanOrangeFg,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _warningsBox(BuildContext context, List<String> warnings) {
    if (warnings.isEmpty) return const SizedBox.shrink();
    return Container(
      key: const Key('scan_warnings'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: _kScanOrangeBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _kScanOrangeBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '识别提示',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: _kScanOrangeFg,
            ),
          ),
          const SizedBox(height: 3),
          for (final w in warnings)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(
                '• $w',
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: _kScanOrangeFg,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _kindResultView(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final resp = _result ?? const <String, dynamic>{};
    final kind = _detectedKind ?? 'unknown';
    final fields = asStringKeyedMap(resp['fields']);
    final confidence = asStringKeyedMap(resp['field_confidence']);
    final items = resp['items'] is List
        ? resp['items'] as List
        : const <dynamic>[];
    final warnings = resp['warnings'] is List
        ? resp['warnings'] as List
        : const <dynamic>[];
    final warningTexts = warnings
        .map((e) => e?.toString().trim() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();

    // 字段：跳过 items / field_confidence（单独展示），以及空值。
    final fieldEntries = <MapEntry<String, dynamic>>[];
    fields.forEach((k, v) {
      if (k == 'items' || k == 'field_confidence') return;
      if (_isEmptyValue(v)) return;
      fieldEntries.add(MapEntry(k, v));
    });
    final plainItems = <Map<String, dynamic>>[];
    for (final it in items) {
      if (it is Map) {
        plainItems.add(asStringKeyedMap(it));
      } else if (it != null && it.toString().trim().isNotEmpty) {
        plainItems.add(<String, dynamic>{'name': it.toString().trim()});
      }
    }
    final hasAny = fieldEntries.isNotEmpty || plainItems.isNotEmpty;

    return Column(
      key: const Key('scan_result_view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _detectedBadge(context),
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      Icons.fact_check_outlined,
                      size: 18,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '识别字段',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _warningsBox(context, warningTexts),
                if (!hasAny)
                  Padding(
                    key: const Key('scan_result_empty'),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Text(
                      '没有提取到结构化字段，请换一张更清晰的图片或手动填写。',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ),
                for (final e in fieldEntries)
                  _fieldRow(
                    context,
                    e.key,
                    scanFieldLabel(e.key),
                    _formatFieldValue(e.value),
                    low: confidence[e.key]?.toString() == 'low',
                  ),
                if (plainItems.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  Text(
                    '明细（${plainItems.length}）',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (var i = 0; i < plainItems.length; i++)
                    _itemCard(context, i, plainItems[i], kind),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        _kindActions(context, kind),
        const SizedBox(height: 8),
        Text(
          '识别结果由 AI 生成，请核对后使用；金额与日期以原始凭证为准。',
          key: const Key('scan_result_disclaimer'),
          style: TextStyle(
            fontSize: 11.5,
            color: cs.onSurfaceVariant,
            height: 1.45,
          ),
        ),
      ],
    );
  }

  Widget _itemCard(
    BuildContext context,
    int index,
    Map<String, dynamic> item,
    String kind,
  ) {
    final cs = Theme.of(context).colorScheme;
    final titleKeys = <String>[
      'name',
      'title',
      'course',
      'course_name',
      'item',
      'medicine',
      'product',
      'goods',
    ];
    String? titleKey;
    for (final k in titleKeys) {
      final v = item[k];
      if (v != null && v.toString().trim().isNotEmpty) {
        titleKey = k;
        break;
      }
    }
    final title = titleKey != null
        ? item[titleKey]!.toString().trim()
        : '明细 ${index + 1}';
    final rest = item.entries
        .where((e) => e.key != titleKey && !_isEmptyValue(e.value))
        .toList();
    return Container(
      key: ValueKey('scan_item_$index'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          if (rest.isNotEmpty) const SizedBox(height: 4),
          for (final e in rest)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(
                '${scanFieldLabel(e.key)}：${_formatFieldValue(e.value)}',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.4,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 各识别类型对应的下一步动作（现有页面已有构造参数，无需改动他人文件）。
  ({String label, IconData icon, VoidCallback onTap})? _primaryAction(
    String kind,
  ) {
    final state = widget.state;
    void push(Widget page) {
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    }

    switch (kind) {
      case 'package':
        return (
          label: '查看我的包裹',
          icon: Icons.local_shipping_outlined,
          onTap: () => push(PersonalExtrasPage(state: state, initialTab: 2)),
        );
      case 'exam':
        return (
          label: '查看课程表',
          icon: Icons.calendar_month_outlined,
          onTap: () => push(SchedulePage(state: state)),
        );
      case 'grade':
        return (
          label: '查看成绩与 GPA',
          icon: Icons.school_outlined,
          onTap: () => push(PersonalExtrasPage(state: state, initialTab: 1)),
        );
      case 'medication':
        return (
          label: '查看用药打卡',
          icon: Icons.medication_outlined,
          onTap: () => push(PersonalExtrasPage(state: state, initialTab: 3)),
        );
      case 'wishlist':
        return (
          label: '查看心愿单',
          icon: Icons.favorite_outline,
          onTap: () => push(PersonalExtrasPage(state: state, initialTab: 0)),
        );
      case 'event':
        return (
          label: '查看家庭事件',
          icon: Icons.event_outlined,
          onTap: () => push(FamilyHubPage(state: state, initialTab: 2)),
        );
      case 'shopping':
        return (
          label: '查看购物清单',
          icon: Icons.add_shopping_cart_outlined,
          onTap: () => push(FamilyHubPage(state: state, initialTab: 0)),
        );
      case 'pantry':
        return (
          label: '打开厨房与冰箱',
          icon: Icons.kitchen_outlined,
          onTap: () => push(KitchenPage(state: state)),
        );
    }
    return null;
  }

  Widget _kindActions(BuildContext context, String kind) {
    final action = _primaryAction(kind);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        if (action != null)
          FilledButton.icon(
            key: ValueKey('scan_action_$kind'),
            onPressed: action.onTap,
            icon: Icon(action.icon, size: 18),
            label: Text(action.label),
          ),
        OutlinedButton.icon(
          key: const Key('scan_reset'),
          onPressed: _recognizing ? null : _resetScan,
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('重新拍一张'),
        ),
      ],
    );
  }

  // ------------------------------- 小票核对视图 -------------------------------

  InputDecoration _receiptDeco(
    String label, {
    bool low = false,
    String? hint,
    String? prefix,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixText: prefix,
      isDense: true,
      helperText: low ? '低置信，请重点核对' : null,
      helperStyle: const TextStyle(
        fontSize: 11,
        color: _kScanOrangeFg,
        fontWeight: FontWeight.w600,
      ),
      filled: low,
      fillColor: low ? const Color(0xFFFFF6E9) : null,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      enabledBorder: low
          ? OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(
                color: _kScanOrangeBorder,
                width: 1.6,
              ),
            )
          : OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
      ),
    );
  }

  bool _isLow(String field) => _receipt?.confidenceOf(field) == 'low';

  bool _isItemFieldLow(int index, String sub, bool itemsAllLow) {
    if (itemsAllLow) return true;
    final draft = _receipt;
    if (draft == null) return false;
    for (final key in <String>[
      'items.$index.$sub',
      'items[$index].$sub',
      'item_${index}_$sub',
      'items.$index',
      'item_$index',
    ]) {
      if (draft.confidenceOf(key) == 'low') return true;
    }
    return false;
  }

  List<Widget> _receiptSections(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final draft = _receipt!;
    final lock = _committing;
    final lowLabels = <String>[];
    draft.confidence.forEach((k, v) {
      if (v != 'low') return;
      final label = kReceiptConfidenceLabels[k];
      if (label != null && !lowLabels.contains(label)) lowLabels.add(label);
    });
    final issues = _receiptIssues;
    final hints = _receiptSoftHints;
    final paidOk = issues.isEmpty;
    final itemsAllLow = _isLow('items');

    final children = <Widget>[
      // 入账结果 / 失败提示（编辑内容始终保留）
      if (_committed && _commitResult != null) ...<Widget>[
        _commitSuccessBanner(context, _commitResult!),
        const SizedBox(height: 10),
      ],
      if (_commitError != null) ...<Widget>[
        _commitErrorBanner(context, _commitError!),
        const SizedBox(height: 10),
      ],
      if (lowLabels.isNotEmpty) ...<Widget>[
        Container(
          key: const Key('scan_receipt_low_confidence'),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: _kScanOrangeBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: _kScanOrangeBorder),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Icon(
                Icons.warning_amber_rounded,
                size: 18,
                color: _kScanOrangeFg,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '以下字段置信度较低，请重点核对：${lowLabels.join('、')}',
                  style: const TextStyle(
                    fontSize: 12.5,
                    height: 1.45,
                    color: _kScanOrangeFg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
      // 已有支付事件命中提示（防重记账）
      if (draft.matchedPaymentEventId != null &&
          draft.matchedPaymentEventId!.isNotEmpty) ...<Widget>[
        Container(
          key: const Key('scan_receipt_matched_payment'),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.fromLTRB(6, 8, 12, 8),
          decoration: BoxDecoration(
            color: _kScanBlueBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0xFF9CC1FF)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Checkbox(
                key: const Key('scan_receipt_link_payment'),
                value: _linkMatchedPayment,
                onChanged: lock
                    ? null
                    : (v) => setState(() => _linkMatchedPayment = v == true),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text(
                        '已匹配到一笔现有支付事件',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: _kScanBlueFg,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _linkMatchedPayment
                            ? '确认入账只关联小票与备注，不会重复记一笔支出（匹配事件：${draft.matchedPaymentEventId}）。'
                            : '已取消关联：确认入账将按「新支出」记一笔实付金额流水（匹配事件：${draft.matchedPaymentEventId}）。',
                        style: const TextStyle(
                          fontSize: 12,
                          height: 1.45,
                          color: _kScanBlueFg,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
      // 购物清单命中提示
      if (draft.matchedShoppingIds.isNotEmpty) ...<Widget>[
        Container(
          key: const Key('scan_receipt_matched_shopping'),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
          decoration: BoxDecoration(
            color: _kScanGreenBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: _kScanGreenBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '命中购物清单 ${draft.matchedShoppingIds.length} 项',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: _kScanGreenFg,
                ),
              ),
              const SizedBox(height: 2),
              const Text(
                '确认入账后，已勾选的购物清单项会自动标记为已购买（可在下方取消勾选）。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.45,
                  color: _kScanGreenFg,
                ),
              ),
              const SizedBox(height: 4),
              for (var i = 0; i < draft.matchedShoppingIds.length; i++)
                InkWell(
                  key: ValueKey('scan_receipt_shopping_row_$i'),
                  onTap: lock
                      ? null
                      : () => _toggleShoppingItem(
                          draft.matchedShoppingIds[i],
                          !_selectedShoppingIds.contains(
                            draft.matchedShoppingIds[i],
                          ),
                        ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: <Widget>[
                        Checkbox(
                          key: ValueKey('scan_receipt_shopping_$i'),
                          value: _selectedShoppingIds.contains(
                            draft.matchedShoppingIds[i],
                          ),
                          onChanged: lock
                              ? null
                              : (v) => _toggleShoppingItem(
                                  draft.matchedShoppingIds[i],
                                  v == true,
                                ),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                        Expanded(
                          child: Text(
                            '清单项 ${i + 1} · ${draft.matchedShoppingIds[i]}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: _kScanGreenFg,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
      if (draft.warnings.isNotEmpty) ...<Widget>[
        _warningsBox(context, draft.warnings),
        const SizedBox(height: 2),
      ],
      // 基本信息
      Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.receipt_long_outlined,
                    size: 18,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '小票信息',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('scan_reset'),
                    onPressed: lock || _recognizing ? null : _resetScan,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('重新拍一张'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              TextField(
                key: const Key('scan_receipt_merchant'),
                controller: _merchantCtrl,
                enabled: !lock,
                textInputAction: TextInputAction.next,
                decoration: _receiptDeco(
                  '商户',
                  low: _isLow('merchant'),
                  hint: '如：永辉超市',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('scan_receipt_occurred_at'),
                controller: _occurredCtrl,
                enabled: !lock,
                textInputAction: TextInputAction.next,
                decoration: _receiptDeco(
                  '消费时间',
                  low: _isLow('occurred_at'),
                  hint: '如：2025-11-28 18:30',
                ),
              ),
              if (_receiptId != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '凭证编号 $_receiptId（幂等键，重复提交不会重复记账）',
                    key: const Key('scan_receipt_id'),
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 10),
      // 商品行
      Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '商品明细（${_editors.length}）',
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          TextButton.icon(
            key: const Key('scan_receipt_item_add'),
            onPressed: lock ? null : _addItem,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('添加一行'),
          ),
        ],
      ),
      if (_editors.isEmpty)
        Container(
          key: const Key('scan_receipt_items_empty'),
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
          margin: const EdgeInsets.only(bottom: 8),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '没有识别到商品行',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '可以点右上角「添加一行」手动补录，或重新拍一张更清晰的小票。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ],
          ),
        )
      else
        for (var i = 0; i < _editors.length; i++)
          _receiptItemCard(context, i, itemsAllLow),
      const SizedBox(height: 10),
      _totalsCard(context, issues, hints, paidOk),
      const SizedBox(height: 10),
      _purchaseHandoffCard(context),
      const SizedBox(height: 10),
      if (_returnToPurchaseLabel.isEmpty && !_purchaseEntered) ...<Widget>[
        FilledButton.icon(
          key: const Key('scan_commit_receipt'),
          onPressed: lock || _committed || _receiptIssues.isNotEmpty
              ? null
              : _commitReceipt,
          icon: _committing
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(
                  _committed ? Icons.check_circle_outline : Icons.save_alt,
                  size: 18,
                ),
          label: Text(
            _committing ? '入账中…' : (_committed ? '已入账' : '确认入账'),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '确认入账会把核对后的商品行提交到 /api/receipts/commit：若命中已有支付事件则只关联凭证、不重复记账；食材行可入冰箱，命中购物清单的条目可自动勾选。提交失败或接口未开放时，你的编辑会完整保留。',
          style: TextStyle(
            fontSize: 11.5,
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
      ] else
        Text(
          '已切换为采购核对方式：商品行与实付由采购填写区核对，并只在结果页提交一次；本页不会直接入账。',
          key: const ValueKey('scan_purchase_mode_hint'),
          style: TextStyle(
            fontSize: 11.5,
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
    ];
    return children;
  }

  Widget _receiptItemCard(BuildContext context, int index, bool itemsAllLow) {
    final cs = Theme.of(context).colorScheme;
    final ed = _editors[index];
    final lock = _committing;
    final nameLow =
        _isItemFieldLow(index, 'name', itemsAllLow) ||
        _isLow('items.$index.name');
    final qtyLow = _isItemFieldLow(index, 'qty', itemsAllLow);
    final unitLow =
        _isItemFieldLow(index, 'unit_price', itemsAllLow) ||
        _isItemFieldLow(index, 'price', itemsAllLow);
    final lineLow =
        _isItemFieldLow(index, 'line_total', itemsAllLow) ||
        _isItemFieldLow(index, 'amount', itemsAllLow);
    final anyLow = nameLow || qtyLow || unitLow || lineLow;

    return Card(
      key: ValueKey('scan_receipt_item_$index'),
      margin: const EdgeInsets.only(bottom: 8),
      color: anyLow ? const Color(0xFFFFFBF3) : null,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: anyLow
            ? const BorderSide(color: _kScanOrangeBorder, width: 1.4)
            : BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 6, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Text(
                  '商品 ${index + 1}',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                if (anyLow)
                  const Padding(
                    padding: EdgeInsets.only(left: 6),
                    child: Text(
                      '低置信',
                      style: TextStyle(
                        fontSize: 11,
                        color: _kScanOrangeFg,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                const Spacer(),
                InkWell(
                  key: ValueKey('scan_receipt_item_food_row_$index'),
                  onTap: lock ? null : () => _toggleFood(index, !ed.isFood),
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Checkbox(
                          key: ValueKey('scan_receipt_item_food_$index'),
                          value: ed.isFood,
                          onChanged: lock
                              ? null
                              : (v) => _toggleFood(index, v == true),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                        const Text('食材（可入冰箱）', style: TextStyle(fontSize: 12)),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  key: ValueKey('scan_receipt_item_remove_$index'),
                  tooltip: '删除此行',
                  onPressed: lock ? null : () => _removeItem(index),
                  icon: const Icon(Icons.delete_outline, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 4),
            TextField(
              key: ValueKey('scan_receipt_item_name_$index'),
              controller: ed.name,
              enabled: !lock,
              textInputAction: TextInputAction.next,
              decoration: _receiptDeco(
                '商品名称',
                low: nameLow,
                hint: '如：伊利纯牛奶 1L',
              ),
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  flex: 3,
                  child: TextField(
                    key: ValueKey('scan_receipt_item_qty_$index'),
                    controller: ed.qty,
                    enabled: !lock,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    inputFormatters: <TextInputFormatter>[
                      FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                    ],
                    decoration: _receiptDeco('数量', low: qtyLow),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  flex: 4,
                  child: TextField(
                    key: ValueKey('scan_receipt_item_unit_price_$index'),
                    controller: ed.unit,
                    enabled: !lock,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    inputFormatters: <TextInputFormatter>[
                      FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                    ],
                    decoration: _receiptDeco('单价', low: unitLow, prefix: '¥'),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  flex: 4,
                  child: TextField(
                    key: ValueKey('scan_receipt_item_line_total_$index'),
                    controller: ed.line,
                    enabled: !lock,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    inputFormatters: <TextInputFormatter>[
                      FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                    ],
                    decoration: _receiptDeco('行小计', low: lineLow, prefix: '¥'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _totalsCard(
    BuildContext context,
    List<String> issues,
    List<String> hints,
    bool paidOk,
  ) {
    final cs = Theme.of(context).colorScheme;
    final lock = _committing;
    final moneyKeyboard = const TextInputType.numberWithOptions(decimal: true);
    final formatters = <TextInputFormatter>[
      FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
    ];
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.calculate_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '合计核对',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: TextField(
                    key: const Key('scan_receipt_subtotal'),
                    controller: _subtotalCtrl,
                    enabled: !lock,
                    keyboardType: moneyKeyboard,
                    inputFormatters: formatters,
                    decoration: _receiptDeco(
                      '小计',
                      low:
                          _isLow('subtotal') ||
                          (issues.any((s) => s.startsWith('小计 '))) ||
                          issues.any((s) => s == '小计为空或格式不正确'),
                      prefix: '¥',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const Key('scan_receipt_discount'),
                    controller: _discountCtrl,
                    enabled: !lock,
                    keyboardType: moneyKeyboard,
                    inputFormatters: formatters,
                    decoration: _receiptDeco(
                      '优惠',
                      low:
                          _isLow('discount') ||
                          issues.any((s) => s.startsWith('优惠金额')),
                      prefix: '−¥',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('scan_receipt_paid'),
              controller: _paidCtrl,
              enabled: !lock,
              keyboardType: moneyKeyboard,
              inputFormatters: formatters,
              decoration: _receiptDeco(
                '实付金额',
                low:
                    _isLow('paid_amount') ||
                    issues.any((s) => s.startsWith('实付')),
                prefix: '¥',
                hint: '小票上实际支付的金额',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '商品行合计 ${formatReceiptMoney(_lineSum)} · 行小计由「数量 × 单价」自动计算，改数量或单价后行小计、小计与实付会自动联动。',
              key: const Key('scan_receipt_line_sum'),
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 8),
            if (issues.isEmpty)
              Container(
                key: const Key('scan_receipt_totals_ok'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: _kScanGreenBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: _kScanGreenBorder),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const Icon(
                      Icons.check_circle_outline,
                      size: 16,
                      color: _kScanGreenFg,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '合计校验通过：小计 ${formatReceiptMoney(_subtotalValue)} = 商品行合计，实付 ${formatReceiptMoney(_paidValue)} = 小计 − 优惠 ${formatReceiptMoney(_discountValue)}',
                        style: const TextStyle(
                          fontSize: 12,
                          height: 1.45,
                          color: _kScanGreenFg,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              Container(
                key: const Key('scan_receipt_mismatch'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: _kScanOrangeBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: _kScanOrangeBorder),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const Icon(
                      Icons.error_outline,
                      size: 16,
                      color: _kScanOrangeFg,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '合计校验未通过，请修正后再入账：\n${issues.map((e) => '• $e').join('\n')}',
                        style: const TextStyle(
                          fontSize: 12,
                          height: 1.45,
                          color: _kScanOrangeFg,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (hints.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  hints.map((e) => '提示：$e').join('；'),
                  key: const Key('scan_receipt_hints'),
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: _kScanOrangeFg,
                    height: 1.4,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _commitErrorBanner(BuildContext context, String message) {
    return Container(
      key: const Key('scan_commit_error'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFDECEC),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE48B8B)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(Icons.error_outline, size: 18, color: Color(0xFFB42318)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '未完成入账',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF8A1C13),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  message,
                  style: const TextStyle(
                    fontSize: 12.5,
                    height: 1.45,
                    color: Color(0xFF8A1C13),
                  ),
                ),
                const SizedBox(height: 2),
                const Text(
                  '你的商户、商品行与合计编辑均已保留，可修改后重试。',
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: Color(0xFF8A1C13),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _commitSuccessBanner(
    BuildContext context,
    Map<String, dynamic> result,
  ) {
    final lines = <String>[];
    final tx = result['transaction'];
    if (tx is Map && tx.isNotEmpty) {
      final linked =
          tx['linked'] == true ||
          tx['action'] == 'linked' ||
          tx['created'] == false ||
          tx['duplicate'] == true;
      final amount = tx['amount'] ?? tx['paid_amount'];
      final amountText = amount == null
          ? ''
          : ' ¥${formatReceiptMoney(parseMoney(amount))}';
      lines.add(linked ? '已关联到现有支付事件，未重复记账$amountText' : '已记一笔支出$amountText');
    }
    final shopping = result['shopping'];
    if (shopping is Map && shopping.isNotEmpty) {
      final marked =
          shopping['marked'] ??
          shopping['done'] ??
          shopping['count'] ??
          shopping['updated'];
      if (marked != null) lines.add('购物清单已勾选 $marked 项');
    }
    final pantry = result['pantry'];
    if (pantry is Map && pantry.isNotEmpty) {
      final added = pantry['added'] ?? pantry['count'] ?? pantry['inserted'];
      if (added != null) lines.add('食材入冰箱 $added 项');
    }
    final prices = result['prices'];
    if (prices is Map && prices.isNotEmpty) {
      final recorded =
          prices['recorded'] ?? prices['count'] ?? prices['inserted'];
      if (recorded != null) lines.add('记录商品价格 $recorded 条');
    }
    return Container(
      key: const Key('scan_commit_success'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _kScanGreenBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _kScanGreenBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(
            Icons.check_circle_outline,
            size: 18,
            color: _kScanGreenFg,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '已确认入账',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: _kScanGreenFg,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  lines.isEmpty
                      ? '小票已入账（按凭证 $_receiptId 幂等处理），重复提交不会重复记账。'
                      : '${lines.join('；')}。凭证 $_receiptId 幂等，重复提交不会重复记账。',
                  style: const TextStyle(
                    fontSize: 12.5,
                    height: 1.45,
                    color: _kScanGreenFg,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
