// v2.0 账单导入向导（方案 §4.3 A① / P3-1）。
//
// 识别微信/支付宝/银行/通用 CSV → 本地解析预览（有效行/异常行/支出收入合计/前 10 条/
// 异常清单/去重说明）→ 从剪贴板粘贴 → 确认后调用现有 state.importTransactionsCsv(csv)
// 展示 imported/skipped/errors/payment_events 结果，并按需 state.syncAll()。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:charset/charset.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/admin_ops_service.dart';
import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../../utils/bill_import_preview.dart';
import '../../utils/bill_import_server_preview.dart';
import '../../utils/bill_pdf_parser.dart';
import '../../utils/bill_xlsx_parser.dart';
import 'planner_common.dart';

/// v2.2 P1：导入查重/冲突口径（与 server `import-csv.ts` 一致，仅展示解释，不改服务端）。
const String kBillImportDedupExplain =
    '重复判定：① 相同交易单号/外部单号；② 相同「时间+金额+收支+分类+备注」。与服务端已有账单冲突时跳过该行，不覆盖已有账目。';
const String kBillImportConflictExplain = '重复项不会再次入账，可在账单列表核对。';

/// B1：导入结果里逐行的关联结果（`associations[]`），用于告诉用户哪些行
/// 复用了既有流水、哪些按选择新建、哪些仍待确认或冲突未入账。
class BillImportResultAssociation {
  const BillImportResultAssociation({
    required this.row,
    required this.action,
    this.transactionId = '',
    this.matchedBy = '',
    this.message = '',
    this.differences = const <BillImportAssociationDifference>[],
    this.conflicts = const <BillImportAssociationConflict>[],
  });

  factory BillImportResultAssociation.fromMap(Map m) {
    String str(Object? v) => (v ?? '').toString().trim();
    final rawDiff = m['differences'];
    final rawConf = m['conflicts'];
    return BillImportResultAssociation(
      row: _resultInt(m['row']),
      action: str(m['action']),
      transactionId: str(m['transaction_id']),
      matchedBy: str(m['matched_by']),
      message: str(m['message']),
      differences: rawDiff is List
          ? rawDiff
                .whereType<Map>()
                .map(BillImportAssociationDifference.fromMap)
                .toList(growable: false)
          : const <BillImportAssociationDifference>[],
      conflicts: rawConf is List
          ? rawConf
                .whereType<Map>()
                .map(BillImportAssociationConflict.fromMap)
                .toList(growable: false)
          : const <BillImportAssociationConflict>[],
    );
  }

  final int row;
  final String action;
  final String transactionId;
  final String matchedBy;
  final String message;
  final List<BillImportAssociationDifference> differences;
  final List<BillImportAssociationConflict> conflicts;

  bool get isLinked => action == 'linked';

  String get label {
    switch (action) {
      case 'linked':
        if (matchedBy == 'explicit_new')
          return message.isEmpty ? '按你的选择新建' : message;
        final by = matchedBy.isEmpty ? '' : '（$matchedBy）';
        return '已关联既有流水${transactionId.isEmpty ? '' : ' ${transactionId.substring(transactionId.length > 8 ? transactionId.length - 8 : 0)}$by'}';
      case 'skipped':
        return message.isEmpty ? '已跳过此行' : message;
      case 'needs_confirmation':
        return message.isEmpty ? '待确认候选，未入账' : message;
      case 'conflict':
        final detail = conflicts.map((c) => c.describe).join('；');
        return '冲突未入账：${detail.isEmpty ? message : detail}';
      default:
        return message.isEmpty ? action : message;
    }
  }
}

/// v2.2 P1：服务端导入结果视图（imported / skipped / errors / payment_events 容错解析）。
class BillImportResultView {
  const BillImportResultView({
    required this.imported,
    required this.skipped,
    required this.errorCount,
    required this.eventCreated,
    required this.eventSkipped,
    required this.hasPaymentEvents,
    this.pendingReviewCount = 0,
    this.pendingNeedsAmount = 0,
    this.pendingUnknownDirection = 0,
    this.recordedInternal = 0,
    this.reused = 0,
    this.pendingConfirmation = 0,
    this.conflictCount = 0,
    this.associations = const <BillImportResultAssociation>[],
  });

  final int imported;
  final int skipped;
  final int errorCount;
  final int eventCreated;
  final int eventSkipped;
  final bool hasPaymentEvents;
  final int pendingReviewCount;
  final int pendingNeedsAmount;
  final int pendingUnknownDirection;
  final int recordedInternal;
  final int reused;
  final int pendingConfirmation;
  final int conflictCount;
  final List<BillImportResultAssociation> associations;

  bool get hasSkipped => skipped > 0;
  bool get hasErrors => errorCount > 0;
  bool get hasEventSkipped => hasPaymentEvents && eventSkipped > 0;
  bool get hasPendingReview => pendingReviewCount > 0;
  bool get hasRecordedInternal => recordedInternal > 0;
  bool get hasReused => reused > 0;
  bool get hasPendingConfirmation => pendingConfirmation > 0;
  bool get hasConflictCount => conflictCount > 0;

  String get skippedHint =>
      '跳过 $skipped 条：判定为重复/已存在（同单号，或同「时间+金额+收支+分类+备注」），$kBillImportConflictExplain';
  String get errorHint => '服务端未导入 $errorCount 行，以下为行级原因；修正后可重新导入。';
  String get eventSkippedHint => '已有相同支付事件，跳过 $eventSkipped 条，不会重复进入支付收件箱。';
  String get pendingReviewHint {
    final reasons = <String>[];
    if (pendingNeedsAmount > 0) reasons.add('缺金额 $pendingNeedsAmount 条');
    if (pendingUnknownDirection > 0)
      reasons.add('方向不明 $pendingUnknownDirection 条');
    final detail = reasons.isEmpty ? '' : '（${reasons.join('、')}）';
    return '进入待核对 $pendingReviewCount 条$detail，其余金额与方向明确的记录均已直接入账。';
  }
}

int _resultInt(dynamic v) =>
    v is num ? v.toInt() : (v is String ? int.tryParse(v.trim()) ?? 0 : 0);

BillImportResultView parseBillImportResultView(Map<String, dynamic>? result) {
  final errors = result?['errors'];
  final errorCount = errors is List ? errors.length : 0;
  final rawPe = result?['payment_events'];
  final pe = rawPe is Map ? rawPe : null;
  final rawPr = result?['pending_review'];
  final pr = rawPr is Map ? rawPr : null;
  return BillImportResultView(
    imported: _resultInt(result?['imported']),
    skipped: _resultInt(result?['skipped']),
    errorCount: errorCount,
    eventCreated: _resultInt(pe?['created']),
    eventSkipped: _resultInt(pe?['skipped']),
    hasPaymentEvents: pe != null,
    pendingReviewCount: _resultInt(pr?['count']),
    pendingNeedsAmount: _resultInt(pr?['needs_amount']),
    pendingUnknownDirection: _resultInt(pr?['unknown_direction']),
    recordedInternal: _resultInt(result?['recorded_internal']),
    reused: _resultInt(result?['reused']),
    pendingConfirmation: _resultInt(result?['pending_confirmation']),
    conflictCount: _resultInt(result?['conflict_count']),
    associations: result?['associations'] is List
        ? (result!['associations'] as List)
              .whereType<Map>()
              .map(BillImportResultAssociation.fromMap)
              .toList(growable: false)
        : const <BillImportResultAssociation>[],
  );
}

class BillImportPage extends StatefulWidget {
  const BillImportPage({super.key, required this.state});

  final AppState state;

  @override
  State<BillImportPage> createState() => _BillImportPageState();
}

/// 用户对服务端预检 `needs_confirmation` / `conflict` 行的显式选择。
class _BillImportRowChoice {
  const _BillImportRowChoice(this.action, [this.transactionId = '']);

  /// 'link'（关联候选流水） / 'new'（按选择新建） / 'skip'（跳过此行）。
  final String action;
  final String transactionId;

  Map<String, dynamic> toJson(int rowNumber) => <String, dynamic>{
    'row': rowNumber,
    'action': action,
    if (action == 'link') 'transaction_id': transactionId,
  };
}

class _BillImportPageState extends State<BillImportPage> {
  static const int _largeTextThresholdBytes = 32 * 1024;
  static const int _importBatchSize = 800;

  final TextEditingController _ctrl = TextEditingController();
  String _text = '';
  BillImportPreview? _preview;
  bool _largeFileLoaded = false;
  bool _importing = false;
  bool _uploadingOffline = false;
  String? _importProgressText;
  String? _offlineSavedNotice;
  bool _pickingFile = false;
  String? _pickedFileName;
  Map<String, dynamic>? _result;
  String? _importError;

  // B1：服务端补导预检（只读）与事件操作防重复。
  BillImportServerPreview? _serverPreview;
  bool _serverPreviewLoading = false;
  String? _serverPreviewError;
  int _serverPreviewSeq = 0;
  Timer? _serverPreviewTimer;
  String _serverPreviewCsv = '';
  final Set<String> _eventActionBusy = <String>{};
  final Map<int, _BillImportRowChoice> _serverChoices =
      <int, _BillImportRowChoice>{};

  @override
  void initState() {
    super.initState();
    widget.state.loadOfflineBillImportCount().then((_) {
      if (mounted) setState(() {});
    });
  }

  bool _isNetworkUnavailableError(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('socketexception') ||
        s.contains('clientexception') ||
        s.contains('connection timed out') ||
        s.contains('connection refused') ||
        s.contains('failed host lookup') ||
        s.contains('network is unreachable') ||
        s.contains('timeoutexception') ||
        s.contains('errno = 110') ||
        s.contains('errno = 111') ||
        s.contains('errno = 101');
  }

  Future<void> _uploadOfflineQueue() async {
    if (_uploadingOffline || _importing) return;
    setState(() {
      _uploadingOffline = true;
      _importProgressText = '正在上传本机暂存账单…';
      _importError = null;
      _offlineSavedNotice = null;
    });
    try {
      final res = await widget.state.uploadPendingOfflineBillImports(
        onProgress: (done, total) {
          if (mounted && total > 1) {
            setState(() {
              _importProgressText = '正在上传本机暂存账单（第 $done/$total 批）…';
            });
          }
        },
      );
      if (!mounted) return;
      setState(() {
        _uploadingOffline = false;
        _importProgressText = null;
        _result = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploadingOffline = false;
        _importProgressText = null;
        _importError = '服务器仍不可达，本机暂存账单已完整保留：${plannerErrorText(e)}';
      });
    }
  }

  @override
  void dispose() {
    _serverPreviewTimer?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  void _applyLoadedCsv(
    String csvText, {
    String? fileName,
    bool syncController = true,
  }) {
    final isLarge = csvText.length > _largeTextThresholdBytes;
    final preview = csvText.trim().isEmpty
        ? null
        : buildBillImportPreview(csvText);
    if (syncController) {
      if (isLarge) {
        _ctrl.clear();
      } else {
        _ctrl.text = csvText;
      }
    }
    setState(() {
      if (fileName != null) _pickedFileName = fileName;
      _text = csvText;
      _preview = preview;
      _largeFileLoaded = isLarge;
      _result = null;
      _importError = null;
      _serverChoices.clear();
    });
    if (preview != null && preview.headerOk && preview.dataRows > 0) {
      // 与确认导入提交的是同一份 CSV（本地规范化后的 importCsv），预检口径一致。
      _scheduleServerPreview(preview.importCsv, immediate: syncController);
    } else {
      _clearServerPreview();
    }
  }

  void _clearServerPreview() {
    _serverPreviewTimer?.cancel();
    _serverPreviewSeq += 1;
    _serverPreviewCsv = '';
    if (!mounted) return;
    setState(() {
      _serverPreview = null;
      _serverPreviewLoading = false;
      _serverPreviewError = null;
      _serverChoices.clear();
    });
  }

  void _scheduleServerPreview(String csv, {bool immediate = false}) {
    _serverPreviewTimer?.cancel();
    final seq = ++_serverPreviewSeq;
    final trimmed = csv.trim();
    if (trimmed.isEmpty) {
      _serverPreviewCsv = '';
      _serverChoices.clear();
      setState(() {
        _serverPreview = null;
        _serverPreviewLoading = false;
        _serverPreviewError = null;
      });
      return;
    }
    _serverPreviewCsv = trimmed;
    _serverChoices.clear();
    setState(() {
      _serverPreview = null;
      _serverPreviewLoading = true;
      _serverPreviewError = null;
    });
    _serverPreviewTimer = Timer(
      Duration(milliseconds: immediate ? 0 : 350),
      () => _fetchServerPreview(trimmed, seq),
    );
  }

  String _formatImportError(Object e, {required bool isPreview}) {
    if (e is ApiException) {
      if (e.statusCode == 403 && e.code == 'feature_disabled') {
        final fid = (e.body?['feature_id'] ?? 'import.commit').toString();
        return formatFeatureDisabledMessage(
          fid,
          isAdmin: widget.state.isAdmin,
          retainedHint: '文件与当前选择已保留',
          fallbackHint: isPreview
              ? '若需继续，可不使用关联选择走旧版普通导入（重复项仍由服务端去重）'
              : '请取消关联选择后另选旧版普通导入，或联系管理员开启',
        );
      }
      if (e.statusCode == 401) {
        return '登录状态已过期，请在设置中重新验证连接（文件与选择已保留）';
      }
      if (e.statusCode == 403) {
        return '无权执行此操作：${e.message}（文件与选择已保留）';
      }
    }
    if (_isNetworkUnavailableError(e)) {
      return isPreview
          ? '网络连接不可用，无法进行服务端预检，文件已保留'
          : '网络连接不可用，文件与当前选择已保留，请恢复连接后重试';
    }
    if (isPreview) {
      return '${plannerErrorText(e)}（仍可继续导入，重复/事件由服务端在入账时裁决）';
    }
    return plannerErrorText(e);
  }

  Future<void> _fetchServerPreview(String csv, int seq) async {
    try {
      final res = await widget.state.previewTransactionsCsv(csv);
      if (!mounted || seq != _serverPreviewSeq) return;
      final parsed = parseBillImportServerPreview(res);
      setState(() {
        _serverPreviewLoading = false;
        _serverPreview = parsed;
        _serverPreviewError = parsed == null ? '预检返回格式无法识别，导入时以服务端结果为准' : null;
        final stillChoose =
            parsed?.choiceRows.map((r) => r.row).toSet() ?? const <int>{};
        _serverChoices.removeWhere((row, _) => !stillChoose.contains(row));
      });
    } catch (e) {
      if (!mounted || seq != _serverPreviewSeq) return;
      setState(() {
        _serverPreviewLoading = false;
        _serverPreview = null;
        _serverPreviewError = _formatImportError(e, isPreview: true);
        _serverChoices.clear();
      });
    }
  }

  /// 记录用户对候选项/冲突行的选择（提交时随 CSV 一起发送 associations）。
  void _chooseServerRow(int rowNumber, _BillImportRowChoice choice) {
    setState(() {
      _serverChoices[rowNumber] = choice;
      _importError = null;
    });
  }

  Future<void> _unlinkServerEvent(BillImportServerRow row) async {
    final eventId = row.eventId;
    if (eventId.isEmpty || _eventActionBusy.contains(eventId)) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('bill-import-unlink-dialog'),
        title: const Text('解除错误关联？'),
        content: const Text(
          '将解除该支付事件与关联流水的绑定。若这条流水是由该事件自动生成的，会一并删除；'
          '如果关联的是已有流水，只解绑、不删除原流水。解除后可回到待核对重新处理。',
        ),
        actions: [
          TextButton(
            key: const ValueKey('bill-import-unlink-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('先不解除'),
          ),
          FilledButton(
            key: const ValueKey('bill-import-unlink-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('解除关联'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _eventActionBusy.add(eventId));
    String msg = '已解除错误关联';
    var success = false;
    try {
      final res = await widget.state.unlinkPaymentEvent(eventId);
      final removedId = (res['removed_transaction_id'] ?? '').toString().trim();
      success = true;
      msg = removedId.isEmpty ? '已解除关联，原流水保留' : '已解除关联，并删除自动生成的错误流水';
    } catch (e) {
      msg = '解除关联失败：${plannerErrorText(e)}';
    }
    if (!mounted) return;
    setState(() => _eventActionBusy.remove(eventId));
    plannerSnack(context, msg, error: !success);
    if (success) {
      _scheduleServerPreview(_serverPreviewCsv, immediate: true);
    }
  }

  Future<void> _restoreServerEvent(BillImportServerRow row) async {
    final eventId = row.eventId;
    if (eventId.isEmpty || _eventActionBusy.contains(eventId)) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('bill-import-restore-dialog'),
        title: const Text('取消忽略这条事件？'),
        content: const Text(
          '取消忽略后，该支付事件会恢复到待核对（缺金额或方向不明的仍会提示补全），'
          '不会自动再次入账。',
        ),
        actions: [
          TextButton(
            key: const ValueKey('bill-import-restore-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('保持忽略'),
          ),
          FilledButton(
            key: const ValueKey('bill-import-restore-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('取消忽略'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _eventActionBusy.add(eventId));
    String msg = '已取消忽略，事件回到待核对';
    var success = false;
    try {
      await widget.state.restorePaymentEvent(eventId);
      success = true;
    } catch (e) {
      msg = '取消忽略失败：${plannerErrorText(e)}';
    }
    if (!mounted) return;
    setState(() => _eventActionBusy.remove(eventId));
    plannerSnack(context, msg, error: !success);
    if (success) {
      _scheduleServerPreview(_serverPreviewCsv, immediate: true);
    }
  }

  Future<String?> _askArchivePassword({
    required String title,
    required String hint,
  }) async {
    final pwdCtrl = TextEditingController();
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: pwdCtrl,
          autofocus: true,
          obscureText: true,
          decoration: InputDecoration(
            labelText: hint,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, pwdCtrl.text.trim()),
            child: const Text('解密解析'),
          ),
        ],
      ),
    );
    pwdCtrl.dispose();
    return res;
  }

  Future<void> _processBillBytes({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.zip')) {
      String? password;
      ExtractedZipBill? extracted;
      for (var attempt = 0; attempt < 4; attempt++) {
        try {
          extracted = extractBillFromZipBytes(bytes, password: password);
          break;
        } on ZipPasswordRequiredException catch (e) {
          if (!mounted) return;
          final nextPwd = await _askArchivePassword(
            title: e.wrongPassword ? '压缩包密码错误，请重试' : '输入微信/支付宝压缩包密码',
            hint: '解压密码（常见为微信发来的 6 位数字）',
          );
          if (nextPwd == null || nextPwd.isEmpty) return;
          password = nextPwd;
        }
      }
      if (extracted == null || !mounted) return;
      await _processBillBytes(
        fileName: extracted.fileName,
        bytes: extracted.bytes,
      );
      return;
    }

    if (lower.endsWith('.xlsx')) {
      final parsed = await compute(parseBillXlsxBytes, bytes);
      if (!mounted) return;
      _applyLoadedCsv(parsed.csv, fileName: fileName);
      plannerSnack(
        context,
        '已解析 Excel（${parsed.sheetName}），共 ${parsed.rowCount} 条记录，请核对后导入',
      );
      return;
    }

    if (lower.endsWith('.pdf')) {
      String? password;
      ParsedPdfBill? parsed;
      for (var attempt = 0; attempt < 4; attempt++) {
        try {
          parsed = parseBillPdfBytes(bytes, password: password);
          break;
        } on PdfPasswordRequiredException catch (e) {
          if (!mounted) return;
          final nextPwd = await _askArchivePassword(
            title: e.wrongPassword ? 'PDF 密码错误，请重试' : '输入微信/支付宝 PDF 密码',
            hint: '打开密码（常见为微信发来的 6 位数字）',
          );
          if (nextPwd == null || nextPwd.isEmpty) return;
          password = nextPwd;
        }
      }
      if (parsed == null || !mounted) return;
      if (parsed.rowCount == 0) {
        plannerSnack(
          context,
          '已打开 PDF 但未识别到标准交易流水行，请确认是否为微信/支付宝交易明细证明',
          error: true,
        );
        return;
      }
      _applyLoadedCsv(parsed.csv, fileName: fileName);
      plannerSnack(
        context,
        '已从 ${parsed.sourceLabel} 解析出 ${parsed.rowCount} 条交易，请核对后导入',
      );
      return;
    }

    // CSV / TXT：优先 UTF-8，非法 UTF-8 自动回退 GBK（解决微信/支付宝导出 CSV 中文乱码）
    String decoded;
    try {
      decoded = utf8.decode(bytes);
    } catch (_) {
      decoded = gbk.decode(bytes);
    }
    if (!mounted) return;
    _applyLoadedCsv(decoded, fileName: fileName);
    plannerSnack(context, '已读取账单文件：$fileName');
  }

  Future<void> _pickBillFile() async {
    if (_pickingFile) return;
    setState(() {
      _pickingFile = true;
      _importError = null;
    });
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['xlsx', 'zip', 'pdf', 'csv', 'txt'],
      );
      if (result.isEmpty) return;
      final file = result.first;
      final filePath = file.path;
      if (filePath == null || filePath.isEmpty) {
        if (mounted) plannerSnack(context, '无法获取所选文件路径', error: true);
        return;
      }
      final bytes = await File(filePath).readAsBytes();
      if (bytes.isEmpty) {
        if (mounted) plannerSnack(context, '所选文件内容为空', error: true);
        return;
      }
      await _processBillBytes(fileName: file.name, bytes: bytes);
    } catch (e) {
      if (mounted) {
        plannerSnack(context, '读取文件失败：${plannerErrorText(e)}', error: true);
      }
    } finally {
      if (mounted) setState(() => _pickingFile = false);
    }
  }

  Future<void> _pasteFromClipboard() async {
    String text = '';
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      text = data?.text ?? '';
    } catch (_) {}
    if (!mounted) return;
    if (text.trim().isEmpty) {
      plannerSnack(context, '剪贴板里没有内容', error: true);
      return;
    }
    _pickedFileName = null;
    _applyLoadedCsv(text);
  }

  Future<void> _confirmImport(BillImportPreview preview) async {
    if (_importing || !_canSubmitPreview(preview)) return;
    final sp = _serverPreview;
    if (sp != null) {
      final unresolved = sp.unresolvedChoiceCount(_serverChoices.keys.toSet());
      if (unresolved > 0) {
        setState(() {
          _importError = '还有 $unresolved 行需要先选择「关联已有流水 / 新建 / 跳过」，再确认导入。';
        });
        return;
      }
    }
    final nonNewChoiceSelected = _serverChoices.values.any(
      (c) => c.action != 'new',
    );
    final submittedChoices = Map<int, _BillImportRowChoice>.from(
      _serverChoices,
    );
    final batches = splitImportCsvBatches(
      preview.importCsv,
      batchSize: _importBatchSize,
    );
    setState(() {
      _importing = true;
      _importProgressText = batches.length > 1
          ? '正在导入第 1/${batches.length} 批…'
          : '正在导入…';
      _result = null;
      _importError = null;
      _offlineSavedNotice = null;
    });
    var completedBatchCount = 0;
    try {
      var totalImported = 0;
      var totalSkipped = 0;
      var totalPeCreated = 0;
      var totalPeSkipped = 0;
      var hasPaymentEvents = false;
      var totalPendingReview = 0;
      var totalPendingNeedsAmount = 0;
      var totalPendingUnknownDir = 0;
      var totalRecordedInternal = 0;
      var totalReused = 0;
      var totalPendingConfirmation = 0;
      var totalConflictCount = 0;
      final mergedErrors = <Map<String, dynamic>>[];
      final mergedAssociations = <Map<String, dynamic>>[];

      for (var i = 0; i < batches.length; i++) {
        if (batches.length > 1 && mounted) {
          setState(() {
            _importProgressText =
                '正在导入第 ${i + 1}/${batches.length} 批（已导入 $totalImported 条）…';
          });
        }
        final batch = batches[i];
        // 显式选择按原始 CSV 数据行号记录；拆批后每批行号从 2 重新开始，
        // 因此把原始行号换算成本批内行号（row - startRowOffset）。
        final batchAssociations = <Map<String, dynamic>>[];
        if (submittedChoices.isNotEmpty) {
          final firstRow = batch.startRowOffset + 2;
          final lastRow = firstRow + batch.dataRowCount - 1;
          final entries =
              submittedChoices.entries
                  .where((e) => e.key >= firstRow && e.key <= lastRow)
                  .toList()
                ..sort((a, b) => a.key.compareTo(b.key));
          for (final e in entries) {
            batchAssociations.add(e.value.toJson(e.key - batch.startRowOffset));
          }
        }
        final res = await widget.state.importTransactionsCsv(
          batch.csv,
          associations: batchAssociations,
        );
        completedBatchCount = i + 1;
        totalImported += _resultInt(res['imported']);
        totalSkipped += _resultInt(res['skipped']);
        final rawPe = res['payment_events'];
        if (rawPe is Map) {
          hasPaymentEvents = true;
          totalPeCreated += _resultInt(rawPe['created']);
          totalPeSkipped += _resultInt(rawPe['skipped']);
        }
        final rawPr = res['pending_review'];
        if (rawPr is Map) {
          totalPendingReview += _resultInt(rawPr['count']);
          totalPendingNeedsAmount += _resultInt(rawPr['needs_amount']);
          totalPendingUnknownDir += _resultInt(rawPr['unknown_direction']);
        }
        totalRecordedInternal += _resultInt(res['recorded_internal']);
        totalReused += _resultInt(res['reused']);
        totalPendingConfirmation += _resultInt(res['pending_confirmation']);
        totalConflictCount += _resultInt(res['conflict_count']);
        final rawAssociations = res['associations'];
        if (rawAssociations is List) {
          for (final item in rawAssociations) {
            if (item is Map) {
              final m = Map<String, dynamic>.from(item);
              final rowNum = _resultInt(m['row']);
              if (rowNum > 1 && batch.startRowOffset > 0) {
                m['row'] = rowNum + batch.startRowOffset;
              }
              mergedAssociations.add(m);
            }
          }
        }
        final rawErrors = res['errors'];
        if (rawErrors is List) {
          for (final item in rawErrors) {
            if (item is Map) {
              final m = Map<String, dynamic>.from(item);
              final rowNum = _resultInt(m['row']);
              if (rowNum > 1 && batch.startRowOffset > 0) {
                m['row'] = rowNum + batch.startRowOffset;
              }
              mergedErrors.add(m);
            }
          }
        }
      }

      if (totalImported > 0 || totalPeCreated > 0) {
        try {
          await widget.state.syncAll();
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _importing = false;
        _importProgressText = null;
        _result = <String, dynamic>{
          'imported': totalImported,
          'skipped': totalSkipped,
          'errors': mergedErrors,
          if (hasPaymentEvents)
            'payment_events': <String, dynamic>{
              'created': totalPeCreated,
              'skipped': totalPeSkipped,
            },
          if (totalPendingReview > 0)
            'pending_review': <String, dynamic>{
              'count': totalPendingReview,
              'needs_amount': totalPendingNeedsAmount,
              'unknown_direction': totalPendingUnknownDir,
            },
          if (totalRecordedInternal > 0)
            'recorded_internal': totalRecordedInternal,
          if (totalReused > 0) 'reused': totalReused,
          if (totalPendingConfirmation > 0)
            'pending_confirmation': totalPendingConfirmation,
          if (totalConflictCount > 0) 'conflict_count': totalConflictCount,
          if (mergedAssociations.isNotEmpty) 'associations': mergedAssociations,
        };
        _serverChoices.clear();
      });
      // 导入完成后重新预检：刚入账的行会显示为重复/已关联事件，可继续解除错误关联或取消忽略。
      _scheduleServerPreview(preview.importCsv, immediate: true);
    } catch (e) {
      if (!mounted) return;
      if (_isNetworkUnavailableError(e) &&
          preview.canImport &&
          !nonNewChoiceSelected &&
          submittedChoices.isEmpty) {
        // 只把尚未确认的剩余批次暂存为离线队列，绝不把前批已确认行重新入队。
        final remainingBatches = batches.sublist(completedBatchCount);
        final remainingCsv = _mergeRemainingBatchCsvs(remainingBatches);
        final remainingPreview = buildBillImportPreview(remainingCsv);
        try {
          final saved = await widget.state.saveOfflineBillImport(
            importCsv: remainingCsv,
            preview: remainingPreview,
          );
          if (!mounted) return;
          setState(() {
            _importing = false;
            _importProgressText = null;
            _importError = null;
            final prefix = completedBatchCount > 0
                ? '前 $completedBatchCount 批已提交；后续批次服务器不可达，已暂存剩余 ${remainingPreview.validRows} 条'
                : '服务器当前不可达，已自动走本机离线兜底';
            _offlineSavedNotice =
                '$prefix：本地入账 ${saved.addedLocal} 条'
                '${saved.skippedLocal > 0 ? '（去重跳过 ${saved.skippedLocal} 条）' : ''}，'
                '恢复连接并同步时会自动上传去重，也可回到本页点击「手动上传到服务器」。';
          });
          return;
        } catch (saveErr) {
          if (!mounted) return;
          setState(() {
            _importing = false;
            _importProgressText = null;
            _importError = '网络不可达且无法保存离线队列（文件已保留）：${plannerErrorText(saveErr)}';
          });
          return;
        }
      }
      setState(() {
        _importing = false;
        _importProgressText = null;
        _importError = _isNetworkUnavailableError(e) && nonNewChoiceSelected
            ? '服务器当前不可达；你选择的「关联已有流水/跳过」需要联网执行，文件与选择已保留，请恢复连接后重试。'
            : _formatImportError(e, isPreview: false);
      });
    }
  }

  static String _mergeRemainingBatchCsvs(List<CsvImportBatch> remaining) {
    if (remaining.isEmpty) return '';
    if (remaining.length == 1) return remaining.first.csv;
    final out = <String>[];
    for (var i = 0; i < remaining.length; i++) {
      final lines = const LineSplitter().convert(remaining[i].csv);
      if (lines.isEmpty) continue;
      if (i == 0) {
        out.addAll(lines);
      } else if (lines.length > 1) {
        out.addAll(lines.sublist(1));
      }
    }
    return out.join('\n');
  }

  Future<void> _confirmStopOfflineUpload() async {
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('bill-import-stop-upload-dialog'),
        title: const Text('停止上传本机离线账单？'),
        content: const Text(
          '停止后将不再自动或手动上传当前账号的待上传/失败离线队列（不影响已确认同步到服务器的账单）。\n\n'
          '请选择本机已写入的离线占位记录去向：',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          OutlinedButton(
            key: const ValueKey('bill-import-stop-keep-local'),
            onPressed: () => Navigator.of(ctx).pop('keep'),
            child: const Text('仅停止上传（保留本机记录）'),
          ),
          FilledButton(
            key: const ValueKey('bill-import-stop-remove-local'),
            onPressed: () => Navigator.of(ctx).pop('remove'),
            child: const Text('停止并移除本机占位'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    await widget.state.clearPendingOfflineBillImports(
      removeLocalPlaceholders: choice == 'remove',
    );
    if (mounted) {
      setState(() {});
      plannerSnack(
        context,
        choice == 'remove'
            ? '已停止上传并移除本机未确认离线占位记录'
            : '已停止上传（本机离线记录已保留）',
      );
    }
  }

  /// 本地校验严格按「能否直接入账」判断；缺金额 / 方向不明的行虽然不能直接计入
  /// 收支，但服务端预检会将其记为待核对事件。只要服务端预检确认有可入账或事件行，
  /// 就允许提交，避免整份只有待补事件的文件被按钮挡在门外。
  bool _canSubmitPreview(BillImportPreview preview) {
    final sp = _serverPreview;
    if (sp != null) {
      if (sp.unresolvedChoiceCount(_serverChoices.keys.toSet()) > 0) {
        return false;
      }
      if (sp.importable > 0 || sp.events > 0 || sp.choiceRows.isNotEmpty) {
        return true;
      }
    } else {
      return preview.canImport;
    }
    return preview.canImport || sp.importable > 0 || sp.events > 0;
  }

  String _confirmButtonLabel(BillImportPreview preview) {
    if (_importing) return _importProgressText ?? '正在导入…';
    final sp = _serverPreview;
    if (sp != null && (sp.confirmationCount > 0 || sp.conflictCount > 0)) {
      final unresolved = sp.unresolvedChoiceCount(_serverChoices.keys.toSet());
      if (unresolved > 0) return '请先为 $unresolved 行选择关联/新建/跳过';
      final parts = <String>[
        if (sp.importable > 0) '入账 ${sp.importable} 条',
        if (sp.events > 0) '事件 ${sp.events} 条',
        if (_serverChoices.values.any((c) => c.action == 'link'))
          '关联 ${_serverChoices.values.where((c) => c.action == 'link').length} 条',
        if (_serverChoices.values.any((c) => c.action == 'new'))
          '新建 ${_serverChoices.values.where((c) => c.action == 'new').length} 条',
        if (_serverChoices.values.any((c) => c.action == 'skip'))
          '跳过 ${_serverChoices.values.where((c) => c.action == 'skip').length} 条',
      ];
      return '确认导入（${parts.join('，')}）';
    }
    if (!preview.canImport &&
        sp != null &&
        (sp.importable > 0 || sp.events > 0)) {
      final parts = <String>[
        if (sp.importable > 0) '入账 ${sp.importable} 条',
        if (sp.events > 0) '事件 ${sp.events} 条',
      ];
      return '确认导入（${parts.join('，')}）';
    }
    return '确认导入（${preview.validRows} 条）';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final preview = _preview;
    return Scaffold(
      key: const ValueKey('bill-import-page'),
      appBar: AppBar(title: const Text('账单导入向导')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 32),
        children: [
          const PlannerNote(
            '支持直接选择微信/支付宝导出的 Excel（.xlsx）、加密压缩包（.zip）、PDF（含 6 位密码解密）、CSV/TXT（自动兼容 GBK/UTF-8）或直接从 Excel 复制粘贴；金额与方向明确的消费/转账/退款/自动扣款均直接入账，离线暂存恢复连接同步时自动上传。',
            icon: Icons.receipt_long_outlined,
          ),
          if (widget.state.offlineBillImportSummary.hasAny ||
              widget.state.pendingOfflineBillImportCount > 0) ...[
            const SizedBox(height: 10),
            Builder(
              builder: (context) {
                final s = widget.state.offlineBillImportSummary;
                final statusParts = <String>[
                  if (s.confirmedCount > 0) '已确认 ${s.confirmedCount} 条',
                  if (s.needsCheckCount > 0) '待核对 ${s.needsCheckCount} 条',
                  if (s.pendingCount > 0) '待上传 ${s.pendingCount} 条',
                  if (s.failedCount > 0) '失败 ${s.failedCount} 条',
                ];
                return Card(
                  key: const ValueKey('bill-import-offline-queue-card'),
                  color: cs.secondaryContainer.withValues(alpha: 0.55),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.cloud_off_rounded,
                              size: 18,
                              color: cs.onSecondaryContainer,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                s.remainingCount > 0
                                    ? '本机暂存 ${s.remainingCount} 条离线导入账单'
                                    : '发现归属待核对的旧离线账单队列',
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSecondaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (statusParts.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            statusParts.join(' · '),
                            key: const ValueKey('bill-import-offline-status-breakdown'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: cs.onSecondaryContainer,
                            ),
                          ),
                        ],
                        const SizedBox(height: 4),
                        Text(
                          s.hasLegacyUnowned && s.remainingCount == 0
                              ? '检测到旧版本未分区的离线账单队列，因归属不明已隔离封存，不会自动上传给当前账号。'
                              : '离线账单按当前账号分区保存；待上传项联网同步时会自动上传去重，待核对与失败项需手动核对或重试。',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSecondaryContainer,
                          ),
                        ),
                        if (s.remainingCount > 0) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            children: [
                              FilledButton.icon(
                                key: const ValueKey('bill-import-offline-upload'),
                                onPressed: _uploadingOffline
                                    ? null
                                    : _uploadOfflineQueue,
                                icon: _uploadingOffline
                                    ? const SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.cloud_upload_rounded,
                                        size: 16,
                                      ),
                                label: Text(
                                  _uploadingOffline
                                      ? (_importProgressText ?? '上传中…')
                                      : '手动上传/核对到服务器',
                                ),
                              ),
                              TextButton(
                                key: const ValueKey('bill-import-offline-stop'),
                                onPressed: _uploadingOffline
                                    ? null
                                    : _confirmStopOfflineUpload,
                                child: const Text('停止上传'),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ],
          if (_offlineSavedNotice != null) ...[
            const SizedBox(height: 10),
            PlannerNote(_offlineSavedNotice!, icon: Icons.offline_pin_outlined),
          ],
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const ValueKey('bill-import-pick-file'),
              onPressed: _pickingFile ? null : _pickBillFile,
              icon: _pickingFile
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.upload_file_rounded, size: 19),
              label: Text(
                _pickedFileName != null
                    ? '已选文件：$_pickedFileName（点此重选）'
                    : '选择账单文件（Excel .xlsx · ZIP · PDF · CSV）',
              ),
            ),
          ),
          const SizedBox(height: 10),
          if (_largeFileLoaded)
            Card(
              key: const ValueKey('bill-import-large-file-card'),
              child: ListTile(
                leading: Icon(Icons.table_chart_outlined, color: cs.primary),
                title: Text(
                  _pickedFileName ?? '已载入大体积账单',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '共 ${preview?.dataRows ?? 0} 行数据（大文件已隐藏原始文本编辑框以保持流畅，导入时将自动分批提交）',
                ),
              ),
            )
          else
            TextField(
              key: const ValueKey('bill-import-input'),
              controller: _ctrl,
              minLines: 5,
              maxLines: 10,
              onChanged: (v) {
                _pickedFileName = null;
                _applyLoadedCsv(v, syncController: false);
              },
              decoration: const InputDecoration(
                labelText: '粘贴 CSV 账单内容',
                hintText: '例：\n交易时间,交易分类,交易对方,商品说明,收/支,金额(元)\n2026-12-01 12:00:00,餐饮,某餐厅,午餐,支出,25.00',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('bill-import-paste'),
                  onPressed: _pasteFromClipboard,
                  icon: const Icon(Icons.content_paste_go_rounded, size: 18),
                  label: const Text('从剪贴板粘贴'),
                ),
              ),
              const SizedBox(width: 8),
              TextButton.icon(
                key: const ValueKey('bill-import-clear'),
                onPressed: _text.isEmpty && _ctrl.text.isEmpty
                    ? null
                    : () {
                        _ctrl.clear();
                        setState(() {
                          _text = '';
                          _preview = null;
                          _largeFileLoaded = false;
                          _pickedFileName = null;
                          _result = null;
                          _importError = null;
                        });
                        _clearServerPreview();
                      },
                icon: const Icon(Icons.clear_all_rounded, size: 18),
                label: const Text('清空'),
              ),
            ],
          ),
          if (preview != null) ...[
            const SizedBox(height: 10),
            Card(
              key: const ValueKey('bill-import-summary'),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '识别来源：${preview.sourceLabel}',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        Container(
                          key: const ValueKey('bill-import-source'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color:
                                (_canSubmitPreview(preview)
                                        ? cs.primary
                                        : cs.error)
                                    .withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            preview.canImport
                                ? '可导入'
                                : (_canSubmitPreview(preview) ? '可提交' : '不可导入'),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: _canSubmitPreview(preview)
                                  ? cs.primary
                                  : cs.error,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (preview.fatal != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          preview.fatal!,
                          key: const ValueKey('bill-import-fatal'),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: cs.error,
                          ),
                        ),
                      ),
                    Text(
                      '数据行 ${preview.dataRows} · 有效 ${preview.validRows} · 异常 ${preview.errorRows}',
                      key: const ValueKey('bill-import-counts'),
                      style: TextStyle(fontSize: 13, color: cs.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '支出合计 ¥${plannerMoney(preview.expenseTotal, digits: 2)} · 收入合计 ¥${plannerMoney(preview.incomeTotal, digits: 2)}',
                      key: const ValueKey('bill-import-totals'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      preview.duplicateNote,
                      key: const ValueKey('bill-import-dedup-note'),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      kBillImportDedupExplain,
                      key: const ValueKey('bill-import-dedup-rules'),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      kBillImportConflictExplain,
                      key: const ValueKey('bill-import-conflict-explain'),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    if (preview.hasDuplicateSerial) ...[
                      const SizedBox(height: 2),
                      Text(
                        '本文件内存在重复单号：导入时只保留第一条，其余自动跳过。',
                        key: const ValueKey('bill-import-duplicate-warning'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: cs.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (_serverPreviewLoading ||
                _serverPreview != null ||
                _serverPreviewError != null) ...[
              const SizedBox(height: 8),
              _buildServerPreviewCard(cs),
            ],
            if (preview.previewRows.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '预览（前 ${preview.previewRows.length} 条有效行${preview.validRows > preview.previewRows.length ? '，共 ${preview.validRows} 条' : ''}）',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Card(
                key: const ValueKey('bill-import-preview-list'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final r in preview.previewRows) _previewRow(cs, r),
                    ],
                  ),
                ),
              ),
            ],
            if (preview.errors.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '异常行（${preview.errors.length}）',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: cs.error,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '以下行未通过本地入账校验，不会直接计入收支；'
                '其中缺金额 / 方向不明的行可能按服务端预检记为待核对事件。',
                key: const ValueKey('bill-import-errors-hint'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Card(
                key: const ValueKey('bill-import-errors'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final e in preview.errors.take(30))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Text(
                            '第 ${e.row} 行：${e.message}',
                            style: TextStyle(fontSize: 12, color: cs.error),
                          ),
                        ),
                      if (preview.errors.length > 30)
                        Text(
                          '另有 ${preview.errors.length - 30} 条异常未显示',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            FilledButton.icon(
              key: const ValueKey('bill-import-confirm'),
              onPressed: (_importing || !_canSubmitPreview(preview))
                  ? null
                  : () => _confirmImport(preview),
              icon: _importing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_upload_outlined, size: 18),
              label: Text(_confirmButtonLabel(preview)),
            ),
          ],
          if (_importError != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: PlannerNote(
                '导入失败：$_importError',
                icon: Icons.error_outline_rounded,
              ),
            ),
          if (_result != null) ...[
            const SizedBox(height: 10),
            Builder(
              builder: (context) {
                final view = parseBillImportResultView(_result);
                return Card(
                  key: const ValueKey('bill-import-result'),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '导入完成',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                            color: cs.primary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '导入 ${view.imported} 条 · 跳过 ${view.skipped} 条',
                          key: const ValueKey('bill-import-result-summary'),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: cs.onSurface,
                          ),
                        ),
                        if (view.hasSkipped)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              view.skippedHint,
                              key: const ValueKey(
                                'bill-import-result-skipped-hint',
                              ),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (view.hasErrors)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              view.errorHint,
                              key: const ValueKey(
                                'bill-import-result-error-hint',
                              ),
                              style: TextStyle(fontSize: 12.5, color: cs.error),
                            ),
                          ),
                        if (view.hasPendingReview)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              view.pendingReviewHint,
                              key: const ValueKey(
                                'bill-import-result-pending-hint',
                              ),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.tertiary,
                              ),
                            ),
                          ),
                        if (view.hasRecordedInternal)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '内部划转已记录 ${view.recordedInternal} 条（不计入收支）',
                              key: const ValueKey(
                                'bill-import-result-internal-hint',
                              ),
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (view.hasReused)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '复用既有流水 ${view.reused} 条（已关联原账，未新建；重复导入不会重复入账）',
                              key: const ValueKey(
                                'bill-import-result-reused-hint',
                              ),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (view.hasPendingConfirmation)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '待确认 ${view.pendingConfirmation} 条（存在同日同额候选，未自动入账；请在上方预检逐行选择「关联已有流水 / 新建 / 跳过」后重新确认导入）',
                              key: const ValueKey(
                                'bill-import-result-pending-confirmation-hint',
                              ),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.tertiary,
                              ),
                            ),
                          ),
                        if (view.hasConflictCount)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '冲突拦截 ${view.conflictCount} 条（编号或原账不匹配，未入账、未覆盖原账；请核对下方差异，必要时跳过该行）',
                              key: const ValueKey(
                                'bill-import-result-conflict-hint',
                              ),
                              style: TextStyle(fontSize: 12.5, color: cs.error),
                            ),
                          ),
                        if (view.associations.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final a in view.associations.take(12))
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      '第 ${a.row} 行：${a.label}'
                                      '${a.differences.isEmpty ? '' : '（差异：${a.differences.map((d) => d.describe).join('；')}）'}',
                                      key: ValueKey(
                                        'bill-import-result-assoc-${a.row}',
                                      ),
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                if (view.associations.length > 12)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      '另有 ${view.associations.length - 12} 条逐行结果未展开',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        if (view.hasPaymentEvents)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '支付事件：新建 ${view.eventCreated} 条 · 跳过 ${view.eventSkipped} 条',
                              key: const ValueKey('bill-import-result-events'),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (view.hasEventSkipped)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              view.eventSkippedHint,
                              key: const ValueKey(
                                'bill-import-result-events-hint',
                              ),
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ..._resultErrorLines(cs),
                      ],
                    ),
                  ),
                );
              },
            ),
          ],
          const SizedBox(height: 8),
          const PlannerNote(
            '导入由服务端按单号或「日期+金额+收支+分类+备注」去重，重复行自动跳过、不覆盖已有账目；'
            '重复项不会再次入账，可在账单列表核对；含支付场景的行会提取为支付事件。',
          ),
        ],
      ),
    );
  }

  Widget _buildServerPreviewCard(ColorScheme cs) {
    final sp = _serverPreview;
    final children = <Widget>[];
    if (sp != null) {
      children.add(
        Text(
          sp.summaryLine,
          key: const ValueKey('bill-import-server-preview-summary'),
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
          ),
        ),
      );
      if (sp.detailLine.isNotEmpty) {
        children.add(const SizedBox(height: 3));
        children.add(
          Text(
            sp.detailLine,
            key: const ValueKey('bill-import-server-preview-detail'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        );
      }
      const SizedBox(height: 4);
      final attention = sp.attentionRows;
      if (attention.isEmpty) {
        children.add(
          Text(
            '没有重复、缺金额、转账或退款事件；全部可入账。',
            key: const ValueKey('bill-import-server-preview-clean'),
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          ),
        );
      } else {
        // 可操作行（取消忽略/解除错误关联/必须选择的行）始终展开，其余重复/事件最多展示 30 条。
        final actionable = attention
            .where((r) => r.canUnlink || r.canRestore || r.requiresChoice)
            .toList(growable: false);
        final others = attention
            .where((r) => !(r.canUnlink || r.canRestore || r.requiresChoice))
            .toList(growable: false);
        final shown = <BillImportServerRow>[...actionable, ...others.take(30)];
        for (final r in shown) {
          children.add(_serverPreviewRow(cs, r));
        }
        final shownOthers = shown.length - actionable.length;
        final hidden = others.length - shownOthers;
        if (hidden > 0) {
          children.add(
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '另有 $hidden 条重复/事件未展开显示（导入时仍按服务端预检规则处理；需确认/冲突行已全部展开）',
                key: const ValueKey('bill-import-server-preview-more'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
          );
        }
        if (attention.any((r) => r.isEvent && !r.hasLinkedTxn)) {
          children.add(
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '缺金额、方向不明或待核对的支付事件导入后不会直接计入收支，'
                '可到「今日待核对」或「支付事件收件箱」补全金额/方向或确认入账。',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ),
          );
        }
      }
    }
    return Card(
      key: const ValueKey('bill-import-server-preview'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.fact_check_outlined, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '服务端预检（只读，不改账）',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                if (_serverPreviewLoading)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            if (_serverPreviewLoading && sp == null)
              Text(
                '正在预检重复、缺金额、方向、转账/退款事件、同日同额候选与冲突…',
                key: const ValueKey('bill-import-server-preview-loading'),
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              )
            else if (_serverPreviewError != null)
              Text(
                '服务端预检不可用：$_serverPreviewError',
                key: const ValueKey('bill-import-server-preview-error'),
                style: TextStyle(fontSize: 12.5, color: cs.error),
              )
            else
              ...children,
          ],
        ),
      ),
    );
  }

  Widget _serverPreviewRow(ColorScheme cs, BillImportServerRow row) {
    final eventId = row.eventId;
    final busy = eventId.isNotEmpty && _eventActionBusy.contains(eventId);
    final meta = <String>[
      if (row.category.isNotEmpty) row.category,
      if (row.counterparty.isNotEmpty) row.counterparty,
      if (row.note.isNotEmpty) row.note,
    ];
    final amountText = row.amount == null
        ? '金额未知'
        : '¥${plannerMoney(row.amount!, digits: 2)}';
    final statusParts = <String>[
      if (row.reasonLabel.isNotEmpty) row.reasonLabel,
      if (row.eventStatusLabel.isNotEmpty) '事件状态：${row.eventStatusLabel}',
      if (row.hasLinkedTxn) '已关联流水 ${row.linkedTxnId}',
      if (row.isDuplicate && row.transactionId.isNotEmpty && !row.hasLinkedTxn)
        '匹配流水 ${row.transactionId}'
            '${row.matchedByLabel.isEmpty ? '' : '（${row.matchedByLabel}）'}',
    ];
    final badgeColor = row.isConflict
        ? cs.error
        : row.isNeedsConfirmation
        ? cs.tertiary
        : row.isDuplicate || row.isIgnored
        ? cs.onSurfaceVariant
        : (row.isMissingAmount || row.isUnknownDirection
              ? cs.error
              : cs.tertiary);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  '第 ${row.row} 行 · ${row.primaryLabel}',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                amountText,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          if (meta.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                meta.join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
          if (statusParts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                statusParts.join(' · '),
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ),
          if (row.isConflict)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '冲突：${row.conflicts.isEmpty ? row.reason : row.conflicts.map((c) => c.describe).join('；')}'
                '${row.differences.isEmpty ? '' : '；差异：${row.differences.map((d) => d.describe).join('；')}'}',
                key: ValueKey('bill-import-conflict-${row.row}'),
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (row.isNeedsConfirmation && row.candidates.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '同日同额候选 ${row.candidates.length} 条；请逐条选择关联、新建或跳过（不会自动关联）。',
                key: ValueKey('bill-import-candidates-${row.row}'),
                style: TextStyle(fontSize: 11.5, color: cs.tertiary),
              ),
            ),
          if (row.requiresChoice) _buildChoiceControls(cs, row),
          if (row.canUnlink || row.canRestore)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (row.canUnlink)
                    OutlinedButton.icon(
                      key: ValueKey('bill-import-unlink-$eventId'),
                      onPressed: busy ? null : () => _unlinkServerEvent(row),
                      icon: busy
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.link_off_rounded, size: 15),
                      label: Text(busy ? '处理中…' : '解除错误关联'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(fontSize: 12),
                      ),
                    ),
                  if (row.canRestore)
                    OutlinedButton.icon(
                      key: ValueKey('bill-import-restore-$eventId'),
                      onPressed: busy ? null : () => _restoreServerEvent(row),
                      icon: busy
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.undo_rounded, size: 15),
                      label: Text(busy ? '处理中…' : '取消忽略'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(fontSize: 12),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  ButtonStyle _choiceButtonStyle() => ButtonStyle(
    visualDensity: VisualDensity.compact,
    textStyle: const WidgetStatePropertyAll<TextStyle>(TextStyle(fontSize: 12)),
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    ),
  );

  /// 预检中 `needs_confirmation` / `conflict` 行的显式选择控件。
  Widget _buildChoiceControls(ColorScheme cs, BillImportServerRow row) {
    final chosen = _serverChoices[row.row];
    final children = <Widget>[];
    final String statusText;
    if (chosen == null) {
      statusText = row.isConflict
          ? '需要你选择：跳过此行（不会入账，也不会覆盖原账）'
          : '需要你选择：关联某笔候选 / 新建一条 / 跳过此行';
    } else if (chosen.action == 'link') {
      statusText = '已选择：关联流水 ${chosen.transactionId}';
    } else if (chosen.action == 'new') {
      statusText = '已选择：新建一条流水';
    } else {
      statusText = '已选择：跳过此行';
    }
    children.add(
      Text(
        statusText,
        key: ValueKey('bill-import-choice-status-${row.row}'),
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: chosen == null
              ? (row.isConflict ? cs.error : cs.tertiary)
              : cs.primary,
        ),
      ),
    );
    if (row.isNeedsConfirmation) {
      for (final c in row.candidates) {
        if (c.transactionId.isEmpty) continue;
        final selected =
            chosen?.action == 'link' &&
            chosen?.transactionId == c.transactionId;
        final labelParts = <String>[
          '关联候选',
          if (c.dateLabel.isNotEmpty) c.dateLabel,
          if (c.amount != null) '¥${c.amount!.toStringAsFixed(2)}',
          if (c.category.isNotEmpty) c.category,
          if (c.note.isNotEmpty) c.note,
        ];
        final label = Text(
          labelParts.join(' · '),
          overflow: TextOverflow.ellipsis,
        );
        void select() => _chooseServerRow(
          row.row,
          _BillImportRowChoice('link', c.transactionId),
        );
        children.add(
          selected
              ? FilledButton.icon(
                  key: ValueKey(
                    'bill-import-link-${row.row}-${c.transactionId}',
                  ),
                  onPressed: select,
                  icon: const Icon(Icons.check, size: 15),
                  label: label,
                  style: _choiceButtonStyle(),
                )
              : OutlinedButton.icon(
                  key: ValueKey(
                    'bill-import-link-${row.row}-${c.transactionId}',
                  ),
                  onPressed: select,
                  icon: const Icon(Icons.link_rounded, size: 15),
                  label: label,
                  style: _choiceButtonStyle(),
                ),
        );
      }
      final newSelected = chosen?.action == 'new';
      void selectNew() =>
          _chooseServerRow(row.row, const _BillImportRowChoice('new'));
      children.add(
        newSelected
            ? FilledButton.icon(
                key: ValueKey('bill-import-new-${row.row}'),
                onPressed: selectNew,
                icon: const Icon(Icons.check, size: 15),
                label: const Text('新建一条流水'),
                style: _choiceButtonStyle(),
              )
            : OutlinedButton.icon(
                key: ValueKey('bill-import-new-${row.row}'),
                onPressed: selectNew,
                icon: const Icon(Icons.add_rounded, size: 15),
                label: const Text('新建一条流水'),
                style: _choiceButtonStyle(),
              ),
      );
    }
    final skipSelected = chosen?.action == 'skip';
    void selectSkip() =>
        _chooseServerRow(row.row, const _BillImportRowChoice('skip'));
    children.add(
      skipSelected
          ? FilledButton.icon(
              key: ValueKey('bill-import-skip-${row.row}'),
              onPressed: selectSkip,
              icon: const Icon(Icons.check, size: 15),
              label: Text(row.isConflict ? '跳过此行（不覆盖原账）' : '跳过此行'),
              style: _choiceButtonStyle(),
            )
          : OutlinedButton.icon(
              key: ValueKey('bill-import-skip-${row.row}'),
              onPressed: selectSkip,
              icon: const Icon(Icons.skip_next_rounded, size: 15),
              label: Text(row.isConflict ? '跳过此行（不覆盖原账）' : '跳过此行'),
              style: _choiceButtonStyle(),
            ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: children,
      ),
    );
  }

  Widget _previewRow(ColorScheme cs, BillPreviewRow r) {
    final note = [
      r.category,
      r.note,
    ].where((e) => e.trim().isNotEmpty).join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Row(
        children: [
          SizedBox(
            width: 88,
            child: Text(
              r.date,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
          ),
          SizedBox(
            width: 44,
            child: Text(
              r.typeLabel,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: r.neutral
                    ? cs.onSurfaceVariant
                    : (r.type == 'income' ? cs.primary : cs.error),
              ),
            ),
          ),
          Expanded(
            child: Text(
              note.isEmpty ? '（无备注）' : note,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '¥${plannerMoney(r.amount, digits: 2)}',
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }

  List<Widget> _resultErrorLines(ColorScheme cs) {
    final raw = _result?['errors'];
    if (raw is! List || raw.isEmpty) return const <Widget>[];
    final lines = <Widget>[
      const SizedBox(height: 6),
      Text(
        '服务端未导入行：',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
    ];
    for (final e in raw.take(5)) {
      final Map<dynamic, dynamic> m = e is Map ? e : const <dynamic, dynamic>{};
      final row = m['row']?.toString() ?? '?';
      final message = (m['message'] ?? m['reason'] ?? '格式不正确').toString();
      lines.add(
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            '第 $row 行：$message',
            style: TextStyle(fontSize: 12, color: cs.error),
          ),
        ),
      );
    }
    if (raw.length > 5) {
      lines.add(
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            '另有 ${raw.length - 5} 条错误未显示',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
      );
    }
    return lines;
  }
}
