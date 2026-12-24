// v2.0 账单导入向导（方案 §4.3 A① / P3-1）。
//
// 识别微信/支付宝/银行/通用 CSV → 本地解析预览（有效行/异常行/支出收入合计/前 10 条/
// 异常清单/去重说明）→ 从剪贴板粘贴 → 确认后调用现有 state.importTransactionsCsv(csv)
// 展示 imported/skipped/errors/payment_events 结果，并按需 state.syncAll()。

import 'dart:convert';
import 'dart:io';

import 'package:charset/charset.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_state.dart';
import '../../utils/bill_import_preview.dart';
import '../../utils/bill_pdf_parser.dart';
import '../../utils/bill_xlsx_parser.dart';
import 'planner_common.dart';

/// v2.2 P1：导入查重/冲突口径（与 server `import-csv.ts` 一致，仅展示解释，不改服务端）。
const String kBillImportDedupExplain =
    '重复判定：① 相同交易单号/外部单号；② 相同「时间+金额+收支+分类+备注」。与服务端已有账单冲突时跳过该行，不覆盖已有账目。';
const String kBillImportConflictExplain = '重复项不会再次入账，可在账单列表核对。';

/// v2.2 P1：服务端导入结果视图（imported / skipped / errors / payment_events 容错解析）。
class BillImportResultView {
  const BillImportResultView({
    required this.imported,
    required this.skipped,
    required this.errorCount,
    required this.eventCreated,
    required this.eventSkipped,
    required this.hasPaymentEvents,
  });

  final int imported;
  final int skipped;
  final int errorCount;
  final int eventCreated;
  final int eventSkipped;
  final bool hasPaymentEvents;

  bool get hasSkipped => skipped > 0;
  bool get hasErrors => errorCount > 0;
  bool get hasEventSkipped => hasPaymentEvents && eventSkipped > 0;

  String get skippedHint =>
      '跳过 $skipped 条：判定为重复/已存在（同单号，或同「时间+金额+收支+分类+备注」），$kBillImportConflictExplain';
  String get errorHint => '服务端未导入 $errorCount 行，以下为行级原因；修正后可重新导入。';
  String get eventSkippedHint => '已有相同支付事件，跳过 $eventSkipped 条，不会重复进入支付收件箱。';
}

int _resultInt(dynamic v) =>
    v is num ? v.toInt() : (v is String ? int.tryParse(v.trim()) ?? 0 : 0);

BillImportResultView parseBillImportResultView(Map<String, dynamic>? result) {
  final errors = result?['errors'];
  final errorCount = errors is List ? errors.length : 0;
  final rawPe = result?['payment_events'];
  final pe = rawPe is Map ? rawPe : null;
  return BillImportResultView(
    imported: _resultInt(result?['imported']),
    skipped: _resultInt(result?['skipped']),
    errorCount: errorCount,
    eventCreated: _resultInt(pe?['created']),
    eventSkipped: _resultInt(pe?['skipped']),
    hasPaymentEvents: pe != null,
  );
}

class BillImportPage extends StatefulWidget {
  const BillImportPage({super.key, required this.state});

  final AppState state;

  @override
  State<BillImportPage> createState() => _BillImportPageState();
}

class _BillImportPageState extends State<BillImportPage> {
  static const int _largeTextThresholdBytes = 32 * 1024;
  static const int _importBatchSize = 800;

  final TextEditingController _ctrl = TextEditingController();
  String _text = '';
  BillImportPreview? _preview;
  bool _largeFileLoaded = false;
  bool _importing = false;
  String? _importProgressText;
  bool _pickingFile = false;
  String? _pickedFileName;
  Map<String, dynamic>? _result;
  String? _importError;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _applyLoadedCsv(
    String csvText, {
    String? fileName,
    bool syncController = true,
  }) {
    final isLarge = csvText.length > _largeTextThresholdBytes;
    final preview =
        csvText.trim().isEmpty ? null : buildBillImportPreview(csvText);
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
    });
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
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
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
    if (_importing || !preview.canImport) return;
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
    });
    try {
      var totalImported = 0;
      var totalSkipped = 0;
      var totalPeCreated = 0;
      var totalPeSkipped = 0;
      var hasPaymentEvents = false;
      final mergedErrors = <Map<String, dynamic>>[];

      for (var i = 0; i < batches.length; i++) {
        if (batches.length > 1 && mounted) {
          setState(() {
            _importProgressText =
                '正在导入第 ${i + 1}/${batches.length} 批（已导入 $totalImported 条）…';
          });
        }
        final batch = batches[i];
        final res = await widget.state.importTransactionsCsv(batch.csv);
        totalImported += _resultInt(res['imported']);
        totalSkipped += _resultInt(res['skipped']);
        final rawPe = res['payment_events'];
        if (rawPe is Map) {
          hasPaymentEvents = true;
          totalPeCreated += _resultInt(rawPe['created']);
          totalPeSkipped += _resultInt(rawPe['skipped']);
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
        };
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _importing = false;
        _importProgressText = null;
        _importError = plannerErrorText(e);
      });
    }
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
            '支持直接选择微信/支付宝导出的 Excel（.xlsx）、加密压缩包（.zip）、PDF（含 6 位密码解密）、CSV/TXT（自动兼容 GBK/UTF-8）；大账单（全年数千至数万条）自动分批提交，全部在本机解析预览，确认后才导入。',
            icon: Icons.receipt_long_outlined,
          ),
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
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                          ),
                        ),
                        Container(
                          key: const ValueKey('bill-import-source'),
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: (preview.canImport ? cs.primary : cs.error).withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            preview.canImport ? '可导入' : '不可导入',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: preview.canImport ? cs.primary : cs.error,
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
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.error),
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
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      preview.duplicateNote,
                      key: const ValueKey('bill-import-dedup-note'),
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      kBillImportDedupExplain,
                      key: const ValueKey('bill-import-dedup-rules'),
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      kBillImportConflictExplain,
                      key: const ValueKey('bill-import-conflict-explain'),
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    if (preview.hasDuplicateSerial) ...[
                      const SizedBox(height: 2),
                      Text(
                        '本文件内存在重复单号：导入时只保留第一条，其余自动跳过。',
                        key: const ValueKey('bill-import-duplicate-warning'),
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.error),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (preview.previewRows.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '预览（前 ${preview.previewRows.length} 条有效行${preview.validRows > preview.previewRows.length ? '，共 ${preview.validRows} 条' : ''}）',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Card(
                key: const ValueKey('bill-import-preview-list'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.error),
              ),
              const SizedBox(height: 2),
              Text(
                '以下行未通过本地校验，不会提交导入；修正后可重新粘贴。',
                key: const ValueKey('bill-import-errors-hint'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Card(
                key: const ValueKey('bill-import-errors'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            FilledButton.icon(
              key: const ValueKey('bill-import-confirm'),
              onPressed: (_importing || !preview.canImport) ? null : () => _confirmImport(preview),
              icon: _importing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_upload_outlined, size: 18),
              label: Text(
                _importing
                    ? (_importProgressText ?? '正在导入…')
                    : '确认导入（${preview.validRows} 条）',
              ),
            ),
          ],
          if (_importError != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: PlannerNote('导入失败：$_importError', icon: Icons.error_outline_rounded),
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
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.primary),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '导入 ${view.imported} 条 · 跳过 ${view.skipped} 条',
                          key: const ValueKey('bill-import-result-summary'),
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: cs.onSurface),
                        ),
                        if (view.hasSkipped)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              view.skippedHint,
                              key: const ValueKey('bill-import-result-skipped-hint'),
                              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                            ),
                          ),
                        if (view.hasErrors)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              view.errorHint,
                              key: const ValueKey('bill-import-result-error-hint'),
                              style: TextStyle(fontSize: 12.5, color: cs.error),
                            ),
                          ),
                        if (view.hasPaymentEvents)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '支付事件：新建 ${view.eventCreated} 条 · 跳过 ${view.eventSkipped} 条',
                              key: const ValueKey('bill-import-result-events'),
                              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                            ),
                          ),
                        if (view.hasEventSkipped)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              view.eventSkippedHint,
                              key: const ValueKey('bill-import-result-events-hint'),
                              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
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

  Widget _previewRow(ColorScheme cs, BillPreviewRow r) {
    final note = [r.category, r.note].where((e) => e.trim().isNotEmpty).join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Row(
        children: [
          SizedBox(
            width: 78,
            child: Text(r.date, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
          ),
          SizedBox(
            width: 44,
            child: Text(
              r.typeLabel,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: r.neutral ? cs.onSurfaceVariant : (r.type == 'income' ? cs.primary : cs.error),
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
      Text('服务端未导入行：', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
    ];
    for (final e in raw.take(5)) {
      final Map<dynamic, dynamic> m = e is Map ? e : const <dynamic, dynamic>{};
      final row = m['row']?.toString() ?? '?';
      final message = (m['message'] ?? m['reason'] ?? '格式不正确').toString();
      lines.add(
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('第 $row 行：$message', style: TextStyle(fontSize: 12, color: cs.error)),
        ),
      );
    }
    if (raw.length > 5) {
      lines.add(
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('另有 ${raw.length - 5} 条错误未显示', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ),
      );
    }
    return lines;
  }
}
