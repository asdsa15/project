import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/app_state.dart';
import '../services/outbox.dart';
import '../utils/todo_group.dart';
import '../services/native_bridge.dart';
import '../theme/tokens.dart';
import '../utils/ledger_aa.dart' show decodeAaSplit;
import '../utils/ledger_duplicates.dart';
import '../utils/period.dart';
import '../widgets/common/common.dart';
import 'aa_settlement_page.dart';
import 'recurring_page.dart';
import 'family_hub_page.dart';
import 'personal_extras_page.dart';
import 'recycle_bin_page.dart' show recycleResourceLabel;

const List<String> kExpenseCategories = ['餐饮', '交通', '购物', '日用', '娱乐', '医疗', '住房', '工资', '其他'];

/// Tab 2：行动与私人记账（合并待办 / 个人私密记账 / 目标 / 收集箱 + 下拉快捷菜单 + AI 拍图识账）
class ActionPage extends StatefulWidget {
  final AppState state;
  final VoidCallback? onOpenDrawer;
  const ActionPage({super.key, required this.state, this.onOpenDrawer});

  @override
  State<ActionPage> createState() => _ActionPageState();
}

class _ActionPageState extends State<ActionPage> {
  int _tab = 0; // 0=待办, 1=私人记账, 2=目标, 3=收集箱
  final _picker = ImagePicker();
  bool _recognizing = false;
  bool _importing = false;
  final Set<String> _ignoredDuplicateGroups = <String>{};

  Future<void> _addTodoDialog() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增私有待办'),
        content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(hintText: '待办内容')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await widget.state.addTodo(ctrl.text);
    }
  }

  Future<void> _addTransactionDialog({
    double? initialAmount,
    String initialType = 'expense',
    String initialCategory = '餐饮',
    String initialNote = '',
    Map<String, dynamic>? editing,
  }) async {
    final isEdit = editing != null;
    final String myName = (widget.state.currentMember?['name'] ?? '').toString().trim();
    final amountCtrl = TextEditingController(
      text: initialAmount != null && initialAmount > 0
          ? initialAmount.toString()
          : (isEdit ? ((editing['amount'] as num?)?.toString() ?? '') : ''),
    );
    final noteCtrl = TextEditingController(
      text: isEdit ? (editing['note']?.toString() ?? '') : initialNote,
    );
    final String rawType = isEdit ? (editing['type']?.toString() ?? initialType) : initialType;
    String type = rawType == 'income' ? 'income' : 'expense';
    final String rawCategory = isEdit ? (editing['category']?.toString() ?? initialCategory) : initialCategory;
    String category = kExpenseCategories.contains(rawCategory) ? rawCategory : '其他';

    // AA 分摊草稿：第一行固定是「我」（记账人自己的份额），其余是可增删的成员行。
    bool aaEnabled = false;
    final myAmountCtrl = TextEditingController(text: '0');
    final List<_AaDraftRow> aaRows = <_AaDraftRow>[];
    if (isEdit) {
      final split = decodeAaSplit(editing['split_json']);
      if (split != null) {
        aaEnabled = true;
        double myShare = 0;
        for (final entry in split) {
          final name = (entry['name'] ?? '').toString().trim();
          final amount = (entry['amount'] as num).toDouble();
          if (name == '我' || (myName.isNotEmpty && name == myName)) {
            myShare += amount;
          } else {
            aaRows.add(_AaDraftRow(name: name, amount: _plainAmount(amount)));
          }
        }
        myAmountCtrl.text = _plainAmount(myShare);
      }
    }
    String? aaError;

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          final double total = double.tryParse(amountCtrl.text.trim()) ?? 0;
          double aaSum = 0;
          if (aaEnabled) {
            aaSum += double.tryParse(myAmountCtrl.text.trim()) ?? 0;
            for (final r in aaRows) {
              aaSum += double.tryParse(r.amountCtrl.text.trim()) ?? 0;
            }
          }
          final double aaDiff = total - aaSum;
          final bool aaMismatch = aaEnabled && aaDiff.abs() > 0.005;
          return AlertDialog(
            title: Text(isEdit ? '编辑账单' : (initialAmount != null ? 'AI 识图记账确认' : '记一笔（个人私密账本）')),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'expense', label: Text('支出')),
                      ButtonSegment(value: 'income', label: Text('收入')),
                    ],
                    selected: {type},
                    onSelectionChanged: (v) => setD(() => type = v.first),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: amountCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: '金额（元）', border: OutlineInputBorder(), isDense: true),
                    onChanged: (_) => setD(() {}),
                  ),
                  const SizedBox(height: 10),
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text('选择分类', style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: kExpenseCategories
                        .map(
                          (c) => ChoiceChip(
                            label: Text(c),
                            selected: category == c,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setD(() => category = c),
                          ),
                        )
                        .toList(),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: noteCtrl,
                    decoration: const InputDecoration(labelText: '备注（商户/说明）', border: OutlineInputBorder(), isDense: true),
                  ),
                  const Divider(height: 22),
                  SwitchListTile(
                    key: const ValueKey('ledger-aa-toggle'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('AA 分摊'),
                    subtitle: const Text('填每位成员分摊的金额，用于 AA 结算（仅作建议，不自动转账）', style: TextStyle(fontSize: 11)),
                    value: aaEnabled,
                    onChanged: (v) => setD(() {
                      aaEnabled = v;
                      aaError = null;
                    }),
                  ),
                  if (aaEnabled) ...[
                    const SizedBox(height: 4),
                    const Row(
                      children: [
                        Expanded(flex: 4, child: Text('成员', style: TextStyle(fontSize: 12, color: Colors.grey))),
                        SizedBox(width: 8),
                        Expanded(flex: 5, child: Text('分摊金额（元）', style: TextStyle(fontSize: 12, color: Colors.grey))),
                        SizedBox(width: 32),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        const Expanded(flex: 4, child: Text('我', style: TextStyle(fontWeight: FontWeight.w600))),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 5,
                          child: TextField(
                            key: const ValueKey('ledger-aa-my-amount'),
                            controller: myAmountCtrl,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: '0'),
                            onChanged: (_) => setD(() {}),
                          ),
                        ),
                        const SizedBox(width: 32),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ...aaRows.map((row) {
                      final int index = aaRows.indexOf(row);
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(
                          children: [
                            Expanded(
                              flex: 4,
                              child: TextField(
                                key: ValueKey('ledger-aa-name-$index'),
                                controller: row.nameCtrl,
                                decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: '姓名'),
                                onChanged: (_) => setD(() {}),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 5,
                              child: TextField(
                                key: ValueKey('ledger-aa-amount-$index'),
                                controller: row.amountCtrl,
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: '0'),
                                onChanged: (_) => setD(() {}),
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              child: IconButton(
                                key: ValueKey('ledger-aa-remove-$index'),
                                padding: EdgeInsets.zero,
                                icon: const Icon(Icons.remove_circle_outline, size: 20),
                                tooltip: '删除成员',
                                onPressed: () => setD(() => aaRows.removeAt(index)),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const ValueKey('ledger-aa-add'),
                        onPressed: () => setD(() => aaRows.add(_AaDraftRow())),
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('添加成员'),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '分摊合计 ¥${aaSum.toStringAsFixed(2)} / 总额 ¥${total.toStringAsFixed(2)}',
                        key: const ValueKey('ledger-aa-summary'),
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (aaMismatch)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            aaDiff > 0 ? '还差 ¥${aaDiff.toStringAsFixed(2)}' : '超出 ¥${(-aaDiff).toStringAsFixed(2)}',
                            key: const ValueKey('ledger-aa-diff-warning'),
                            style: const TextStyle(fontSize: 12, color: kWarning, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                    if (aaError != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            aaError!,
                            key: const ValueKey('ledger-aa-error'),
                            style: const TextStyle(fontSize: 12, color: kDanger, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
              FilledButton(
                key: const ValueKey('ledger-save'),
                onPressed: () {
                  List<Map<String, dynamic>>? splitEntries;
                  if (aaEnabled) {
                    final double t = double.tryParse(amountCtrl.text.trim()) ?? 0;
                    if (!t.isFinite || t <= 0) {
                      setD(() => aaError = '请先填写大于 0 的总金额');
                      return;
                    }
                    final double? mine = double.tryParse(myAmountCtrl.text.trim());
                    if (mine == null || !mine.isFinite || mine < 0) {
                      setD(() => aaError = '「我」的分摊金额需为不小于 0 的数字');
                      return;
                    }
                    final List<Map<String, dynamic>> entries = <Map<String, dynamic>>[
                      {'name': '我', 'amount': double.parse(mine.toStringAsFixed(2))},
                    ];
                    double sum = mine;
                    for (int i = 0; i < aaRows.length; i++) {
                      final r = aaRows[i];
                      final String name = r.nameCtrl.text.trim();
                      final double? amt = double.tryParse(r.amountCtrl.text.trim());
                      if (name.isEmpty) {
                        setD(() => aaError = '第 ${i + 1} 位成员的姓名不能为空');
                        return;
                      }
                      if (amt == null || !amt.isFinite || amt < 0) {
                        setD(() => aaError = '「$name」的分摊金额需为不小于 0 的数字');
                        return;
                      }
                      sum += amt;
                      entries.add({'name': name, 'amount': double.parse(amt.toStringAsFixed(2))});
                    }
                    if ((t - sum).abs() > 0.005) {
                      final String dir = t - sum > 0 ? '还差' : '超出';
                      setD(() => aaError = '分摊合计与总额不一致：$dir ¥${(t - sum).abs().toStringAsFixed(2)}');
                      return;
                    }
                    splitEntries = entries;
                  }
                  Navigator.pop(ctx, <String, dynamic>{
                    'type': type,
                    'category': category,
                    'note': noteCtrl.text,
                    'split_json': splitEntries == null ? null : jsonEncode(splitEntries),
                  });
                },
                child: Text(isEdit ? '保存修改' : '确认入账'),
              ),
            ],
          );
        },
      ),
    );
    final amt = double.tryParse(amountCtrl.text.trim());
    final String note = result?['note']?.toString() ?? noteCtrl.text;
    final String? splitJson = result?['split_json']?.toString();
    if (result == null) return;
    if (amt == null || !amt.isFinite || amt <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('请输入大于 0 的金额')));
      }
      return;
    }
    final String finalType = result['type']?.toString() ?? type;
    final String finalCategory = result['category']?.toString() ?? category;
    try {
      if (isEdit) {
        // 更新是「最小键合并」：带上完整字段与 id，split_json 即使为 null 也要显式传入才能清空旧分摊。
        await widget.state.saveTransaction(<String, dynamic>{
          ...editing,
          'amount': amt,
          'type': finalType,
          'category': finalCategory,
          'note': note,
          'split_json': splitJson,
        });
      } else {
        await widget.state.saveTransaction(<String, dynamic>{
          'amount': amt,
          'type': finalType,
          'category': finalCategory,
          'note': note,
          'source': 'manual',
          'confirm_status': 'confirmed',
          'split_json': ?splitJson,
        });
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(isEdit ? '账单已更新' : '已入账')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
    }
  }

  /// 导入账单：原生选文件（≤2MB，UTF-8/GBK 自动识别）→ 后端解析 CSV → 展示导入结果。
  Future<void> _importTransactionsCsv() async {
    if (_importing) return;
    Map<String, String>? picked;
    try {
      picked = await NativeBridge.pickTextFile();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
      return;
    }
    if (picked == null) return;
    if (!mounted) return;
    final content = picked['content'] ?? '';
    final fileName = picked['name'] ?? '账单文件';
    setState(() => _importing = true);
    try {
      final result = await widget.state.importTransactionsCsv(content);
      if (!mounted) return;
      await _showImportResult(result, fileName);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _showImportResult(Map<String, dynamic> result, String fileName) async {
    final imported = (result['imported'] as num?)?.toInt() ?? 0;
    final skipped = (result['skipped'] as num?)?.toInt() ?? 0;
    final rawErrors = result['errors'];
    final List<dynamic> errors = rawErrors is List ? rawErrors : const <dynamic>[];
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final shown = errors.take(5).toList();
        final rest = errors.length - shown.length;
        return AlertDialog(
          title: const Text('导入完成'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(fileName, style: const TextStyle(fontSize: 12, color: Colors.grey)),
                const SizedBox(height: 6),
                Text(
                  '导入 $imported 条 · 跳过 $skipped 条',
                  key: const ValueKey('import-result-summary'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (shown.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text('以下行未导入：', style: TextStyle(fontSize: 12, color: Colors.grey)),
                  const SizedBox(height: 4),
                  ...shown.map((e) {
                    final Map<dynamic, dynamic> m = e is Map ? e : const <dynamic, dynamic>{};
                    final row = m['row']?.toString() ?? '?';
                    final message = m['message']?.toString() ?? '格式不正确';
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text('第 $row 行：$message', style: const TextStyle(fontSize: 12)),
                    );
                  }),
                  if (rest > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text('另有 $rest 条错误未显示', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                    ),
                ],
              ],
            ),
          ),
          actions: [
            FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
          ],
        );
      },
    );
  }

  Widget _monthStat(String label, double value, Color color, Key key) {
    final prefix = value < 0 ? '-' : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: 11, color: Colors.grey)),
        const SizedBox(height: 2),
        Text(
          '$prefix¥${value.abs().toStringAsFixed(2)}',
          key: key,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: color),
        ),
      ],
    );
  }

  /// 本月总览：只按 occurred_at 的本地月份归属，收入/支出看 type（沿用 _isPositiveTx，refund 计收入侧）。
  Widget _buildMonthOverview(String monthKey, double income, double expense, double balance) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('ledger-month-overview'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$monthKey 本月总览', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: _monthStat('本月收入', income, const Color(0xFF10B981), const ValueKey('ledger-month-income'))),
                Expanded(child: _monthStat('本月支出', expense, const Color(0xFFE11D48), const ValueKey('ledger-month-expense'))),
                Expanded(child: _monthStat('本月结余', balance, cs.primary, const ValueKey('ledger-month-balance'))),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLedgerShortcuts(AppState s) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              key: const ValueKey('ledger-import'),
              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), visualDensity: VisualDensity.compact),
              onPressed: _importing ? null : _importTransactionsCsv,
              icon: _importing
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.file_upload_outlined, size: 17),
              label: Text(_importing ? '导入中…' : '导入账单', style: const TextStyle(fontSize: 12)),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: OutlinedButton.icon(
              key: const ValueKey('ledger-recurring'),
              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), visualDensity: VisualDensity.compact),
              onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => RecurringPage(state: s))),
              icon: const Icon(Icons.event_repeat, size: 17),
              label: const Text('周期账', style: TextStyle(fontSize: 12)),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: OutlinedButton.icon(
              key: const ValueKey('ledger-aa'),
              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), visualDensity: VisualDensity.compact),
              onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => AaSettlementPage(state: s))),
              icon: const Icon(Icons.group_outlined, size: 17),
              label: const Text('AA 结算', style: TextStyle(fontSize: 12)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDuplicateBanner(List<List<Map<String, dynamic>>> groups) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: kWarning.withValues(alpha: 0.12),
      child: ListTile(
        key: const ValueKey('ledger-duplicate-banner'),
        leading: const Icon(Icons.warning_amber_rounded, color: kWarning),
        title: Text('发现 ${groups.length} 组疑似重复', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
        subtitle: const Text('金额、方向、成员相同且时间相差不超过 5 分钟，点开逐组确认', style: TextStyle(fontSize: 12)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _showDuplicateSheet(groups),
      ),
    );
  }

  Future<void> _showDuplicateSheet(List<List<Map<String, dynamic>>> groups) async {
    final remaining = List<List<Map<String, dynamic>>>.of(groups);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheet) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.of(sheetCtx).size.height * 0.82),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('疑似重复的账目', style: Theme.of(sheetCtx).textTheme.titleMedium),
                  const SizedBox(height: 4),
                  const Text(
                    '金额、方向、成员相同，且时间相差不超过 5 分钟；合并时保留最早的一条。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 8),
                  if (remaining.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: Text('已处理完所有疑似重复')),
                    ),
                  ...remaining.map((group) => _duplicateGroupCard(group, remaining, setSheet)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _duplicateGroupCard(List<Map<String, dynamic>> group, List<List<Map<String, dynamic>>> remaining, StateSetter setSheet) {
    final key = _duplicateGroupKey(group);
    return AppCard(
      key: ValueKey('duplicate-group-$key'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ...group.map((tx) {
            final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
            final isPositive = _isPositiveTx(tx);
            final cat = _isRefundTx(tx) ? '退款' : (tx['category'] ?? '其他').toString();
            final note = (tx['note'] ?? '').toString();
            final occurred = parseLedgerTimestamp(tx['occurred_at']);
            final timeLabel = occurred == null ? (tx['occurred_at'] ?? '').toString() : _formatLocalDateTime(occurred.toLocal());
            final sourceLabel = _ledgerSourceLabel(tx['source']?.toString());
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(note.isNotEmpty ? note : cat, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                        Text('$cat · $timeLabel', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                        Text('来源：$sourceLabel', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                      color: isPositive ? const Color(0xFF10B981) : const Color(0xFFE11D48),
                    ),
                  ),
                ],
              ),
            );
          }),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: ValueKey('duplicate-keep-$key'),
                  style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), visualDensity: VisualDensity.compact),
                  onPressed: () {
                    _ignoredDuplicateGroups.add(key);
                    setState(() {});
                    setSheet(() => remaining.remove(group));
                  },
                  child: const Text('保留两条', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: FilledButton(
                  key: ValueKey('duplicate-merge-$key'),
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), visualDensity: VisualDensity.compact),
                  onPressed: () => _mergeDuplicateGroup(group, remaining, setSheet),
                  child: const Text('合并为一条（保留最早）', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 组内已按时间升序 → 保留第一条，删除其余；group 从底部弹层的待处理列表移除。
  Future<void> _mergeDuplicateGroup(
    List<Map<String, dynamic>> group,
    List<List<Map<String, dynamic>>> remaining,
    StateSetter setSheet,
  ) async {
    final key = _duplicateGroupKey(group);
    try {
      for (final tx in group.skip(1)) {
        final id = tx['id']?.toString() ?? '';
        if (id.isEmpty) continue;
        await widget.state.deleteItem('transactions', id);
      }
      _ignoredDuplicateGroups.add(key);
      remaining.remove(group);
      setSheet(() {});
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已合并 ${group.length} 条为 1 条，保留最早一条')),
        );
      }
    } catch (e) {
      if (mounted) {
        setSheet(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('合并失败：$e')));
      }
    }
  }

  /// 拍照或选支付截图 → 本地压缩(~100KB) → 日日新 6.9 Flash 多模态识图提取记账字段
  Future<void> _recognizeFromImage(ImageSource source) async {
    final file = await _picker.pickImage(
      source: source,
      maxWidth: 1024,
      maxHeight: 1024,
      imageQuality: 72,
    );
    if (file == null) return;
    setState(() => _recognizing = true);
    try {
      final bytes = await file.readAsBytes();
      final b64 = base64Encode(bytes);
      final res = await widget.state.client.recognizeTransactionImage(b64, mime: 'image/jpeg');
      if (!mounted) return;
      await _addTransactionDialog(
        initialAmount: (res['amount'] as num?)?.toDouble(),
        initialType: res['type']?.toString() ?? 'expense',
        initialCategory: res['category']?.toString() ?? '其他',
        initialNote: res['note']?.toString() ?? '',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('AI 识图记账失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  Future<void> _addGoalDialog() async {
    final titleCtrl = TextEditingController();
    final targetCtrl = TextEditingController(text: '10');
    final unitCtrl = TextEditingController(text: '次');
    String type = 'milestone';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('新增个人目标'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: '目标名称', border: OutlineInputBorder(), isDense: true)),
                const SizedBox(height: 10),
                const Text('目标类型', style: TextStyle(fontSize: 12, color: Colors.grey)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: const [
                    ('milestone', '里程碑'),
                    ('finance', '个人财务'),
                    ('sleep', '睡眠达标'),
                    ('screen', '屏幕控制'),
                  ]
                      .map(
                        (pair) => ChoiceChip(
                          label: Text(pair.$2),
                          selected: type == pair.$1,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setD(() => type = pair.$1),
                        ),
                      )
                      .toList(),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: targetCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '目标数值', border: OutlineInputBorder(), isDense: true),
                ),
                const SizedBox(height: 8),
                TextField(controller: unitCtrl, decoration: const InputDecoration(labelText: '单位（如 元/本/天）', border: OutlineInputBorder(), isDense: true)),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
          ],
        ),
      ),
    );
    if (ok == true && titleCtrl.text.trim().isNotEmpty) {
      await widget.state.addGoal(
        title: titleCtrl.text,
        goalType: type,
        targetValue: double.tryParse(targetCtrl.text) ?? 1,
        unit: unitCtrl.text,
      );
    }
  }

  Future<void> _addInboxDialog() async {
    final ctrl = TextEditingController();
    final urlCtrl = TextEditingController();
    String? uploadedImageUrl;
    bool uploading = false;

    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.fromLTRB(18, 4, 18, MediaQuery.of(ctx).viewInsets.bottom + 18),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('记入收集箱（支持文字 / 链接 / 图片）', style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(labelText: '灵感、备忘或待整理内容'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: urlCtrl,
                  decoration: const InputDecoration(
                    labelText: '网页链接（选填，https://...）',
                    prefixIcon: Icon(Icons.link, size: 18),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: uploading
                          ? null
                          : () async {
                              final f = await _picker.pickImage(source: ImageSource.gallery, maxWidth: 1280, maxHeight: 1280, imageQuality: 75);
                              if (f == null) return;
                              setS(() => uploading = true);
                              try {
                                final bytes = await f.readAsBytes();
                                final res = await widget.state.client.uploadImage(base64Encode(bytes));
                                setS(() => uploadedImageUrl = res['url']?.toString());
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('上传图片失败：$e')));
                                }
                              } finally {
                                setS(() => uploading = false);
                              }
                            },
                      icon: uploading
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.image_outlined, size: 18),
                      label: Text(uploadedImageUrl != null ? '已附图片 ✓' : '添加图片'),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: uploading
                          ? null
                          : () async {
                              final f = await _picker.pickImage(source: ImageSource.camera, maxWidth: 1280, maxHeight: 1280, imageQuality: 75);
                              if (f == null) return;
                              setS(() => uploading = true);
                              try {
                                final bytes = await f.readAsBytes();
                                final res = await widget.state.client.uploadImage(base64Encode(bytes));
                                setS(() => uploadedImageUrl = res['url']?.toString());
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('上传图片失败：$e')));
                                }
                              } finally {
                                setS(() => uploading = false);
                              }
                            },
                      icon: const Icon(Icons.camera_alt_outlined, size: 18),
                      label: const Text('拍照'),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: uploading ? null : () => Navigator.pop(ctx, true),
                      child: const Text('存入'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (ok == true && (ctrl.text.trim().isNotEmpty || urlCtrl.text.trim().isNotEmpty || uploadedImageUrl != null)) {
      await widget.state.addInbox(
        ctrl.text,
        imageUrl: uploadedImageUrl,
        url: urlCtrl.text.trim().isEmpty ? null : urlCtrl.text.trim(),
      );
    }
  }

  Future<void> _showQuickAddSheet(BuildContext context) async {
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('快捷新增', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 2.5,
                children: [
                  _sheetAction(ctx, cs, Icons.checklist, '新增待办', () => _addTodoDialog()),
                  _sheetAction(ctx, cs, Icons.edit_note, '手动记一笔', () => _addTransactionDialog()),
                  _sheetAction(ctx, cs, Icons.camera_alt_outlined, '拍照 AI 记账', () => _recognizeFromImage(ImageSource.camera)),
                  _sheetAction(ctx, cs, Icons.photo_library_outlined, '截图 AI 记账', () => _recognizeFromImage(ImageSource.gallery)),
                  _sheetAction(ctx, cs, Icons.flag_outlined, '新增个人目标', () => _addGoalDialog()),
                  _sheetAction(ctx, cs, Icons.inbox_outlined, '记入收集箱', () => _addInboxDialog()),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sheetAction(BuildContext ctx, ColorScheme cs, IconData icon, String label, VoidCallback onTap) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () {
        Navigator.pop(ctx);
        onTap();
      },
      child: Ink(
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(14),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(icon, color: cs.primary, size: 22),
            const SizedBox(width: 10),
            Expanded(child: Text(label, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return Scaffold(
      appBar: AppBar(
        leading: widget.onOpenDrawer != null
            ? IconButton(icon: const Icon(Icons.menu), onPressed: widget.onOpenDrawer)
            : null,
        title: const Text('行动与私人记账'),
        actions: [
          // 1.5.0：outbox 待同步胶囊（为 0 时不占空间）；点开查看队列并重试失败项。
          _OutboxBadge(state: s),
          if (_tab == 1 && s.isConfigured) ...[
            IconButton(
              tooltip: 'AI 识图记账（相册/小票）',
              icon: _recognizing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.document_scanner_outlined),
              onPressed: _recognizing ? null : () => _recognizeFromImage(ImageSource.gallery),
            ),
            IconButton(
              tooltip: '拉取本机支付通知',
              icon: const Icon(Icons.notifications_active_outlined),
              onPressed: () async {
                final count = await s.syncPendingPaymentNotifications();
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(count < 0 ? '部分通知导入失败，已保留，请重试' : count > 0 ? '已导入 $count 条待确认自动记账' : '暂无新的支付通知')),
                  );
                }
              },
            ),
          ],
        ],
      ),
      floatingActionButton: s.isConfigured
          ? FloatingActionButton(
              onPressed: () => _showQuickAddSheet(context),
              child: const Icon(Icons.add),
            )
          : null,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 0, label: Text('待办')),
                ButtonSegment(value: 1, label: Text('记账')),
                ButtonSegment(value: 2, label: Text('目标')),
                ButtonSegment(value: 3, label: Text('收集箱')),
              ],
              selected: {_tab},
              onSelectionChanged: (v) => setState(() => _tab = v.first),
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: s.syncAll,
              child: _tab == 0
                  ? _buildTodos(s)
                  : _tab == 1
                      ? _buildLedger(s)
                      : _tab == 2
                          ? _buildGoals(s)
                          : _buildInbox(s),
            ),
          ),
        ],
      ),
    );
  }

  (IconData, Color) _categoryStyle(String cat, bool isIncome) {
    if (isIncome) return (Icons.savings_outlined, const Color(0xFF10B981));
    switch (cat) {
      case '餐饮':
        return (Icons.restaurant_outlined, const Color(0xFFF97316));
      case '交通':
        return (Icons.directions_subway_outlined, const Color(0xFF3B82F6));
      case '购物':
        return (Icons.shopping_bag_outlined, const Color(0xFFEC4899));
      case '日用':
        return (Icons.local_mall_outlined, const Color(0xFF8B5CF6));
      case '娱乐':
        return (Icons.sports_esports_outlined, const Color(0xFF6366F1));
      case '学习':
        return (Icons.menu_book_outlined, const Color(0xFF0EA5E9));
      case '订阅':
        return (Icons.autorenew, const Color(0xFF14B8A6));
      case '医疗':
        return (Icons.local_hospital_outlined, const Color(0xFFEF4444));
      default:
        return (Icons.receipt_long_outlined, const Color(0xFF64748B));
    }
  }

  Widget _buildTodos(AppState s) {
    final now = DateTime.now();
    final groups = groupTodos(s.todos, now);
    final sections = <(String, IconData, Color, List<Map<String, dynamic>>)>[
      ('已置顶', Icons.push_pin_outlined, const Color(0xFF2563EB), groups.pinned),
      ('逾期', Icons.error_outline, const Color(0xFFDC2626), groups.overdue),
      ('今天', Icons.today_outlined, const Color(0xFFD97706), groups.today),
      ('以后', Icons.event_outlined, Colors.grey, groups.later),
    ];

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 88),
      children: [
        // 个人高频扩展工具条（心愿单 / 成绩 GPA / 快递，不再藏在侧边栏）
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(
            children: [
              ActionChip(
                avatar: const Icon(Icons.favorite_border, size: 16, color: Color(0xFFE11D48)),
                label: Text('心愿单 (${s.wishlist.length})'),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => PersonalExtrasPage(state: s, initialTab: 0)),
                ),
              ),
              const SizedBox(width: 8),
              ActionChip(
                avatar: const Icon(Icons.school_outlined, size: 16, color: Color(0xFF2563EB)),
                label: Text('成绩 GPA (${s.grades.length})'),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => PersonalExtrasPage(state: s, initialTab: 1)),
                ),
              ),
              const SizedBox(width: 8),
              ActionChip(
                avatar: const Icon(Icons.local_shipping_outlined, size: 16, color: Color(0xFFD97706)),
                label: Text('快递 (${s.packages.length})'),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => PersonalExtrasPage(state: s, initialTab: 2)),
                ),
              ),
              const SizedBox(width: 8),
              ActionChip(
                avatar: const Icon(Icons.medication_outlined, size: 16, color: Color(0xFF059669)),
                label: Text('用药 (${s.medications.length})'),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => FamilyHubPage(state: s, initialTab: 3)),
                ),
              ),
            ],
          ),
        ),
        if (s.todos.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 72),
            child: Center(child: Text('还没有待办，点右下角 + 新增', style: TextStyle(color: Colors.grey))),
          )
        else ...[
          for (final section in sections)
            if (section.$4.isNotEmpty) ...[
              _todoSectionHeader(section.$1, section.$2, section.$3, section.$4.length),
              ...section.$4.map((t) => _todoCard(s, t, false, now: now)),
            ],
          if (groups.completed.isNotEmpty) ...[
            _todoSectionHeader('已完成', Icons.check_circle_outline, Colors.grey, groups.completed.length),
            ...groups.completed.map((t) => _todoCard(s, t, true, now: now)),
          ],
        ],
      ],
    );
  }

  Widget _todoSectionHeader(String title, IconData icon, Color color, int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 5),
          Text(
            '$title（$count）',
            style: Theme.of(context).textTheme.labelLarge?.copyWith(color: color, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  Widget _todoChip(String label, Color color, {IconData? icon}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 2),
          ],
          Text(label, style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w500)),
        ],
      ),
    );
  }

  Widget _todoCard(AppState s, Map<String, dynamic> t, bool done, {required DateTime now}) {
    final isShared = t['owner_id'] == null;
    final isFocus = t['is_top_focus'] == 1;
    final cs = Theme.of(context).colorScheme;
    final timing = todoTiming(t, now);
    final isOverdue = !done && timing == TodoTiming.overdue;
    final isToday = !done && timing == TodoTiming.today;
    final dueText = formatTodoDue(t['due_date'], now, markOverdue: !done);
    final dueColor = isOverdue
        ? const Color(0xFFDC2626)
        : (isToday ? const Color(0xFFD97706) : Colors.grey);
    final badgeColor = isShared ? const Color(0xFFF59E0B) : cs.primary;

    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => s.toggleTodo(t),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(
                done ? Icons.check_circle : Icons.radio_button_unchecked,
                color: done
                    ? const Color(0xFF10B981)
                    : (isOverdue ? const Color(0xFFDC2626) : (isFocus ? cs.primary : Colors.grey.shade400)),
                size: 24,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t['title']?.toString() ?? '',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: done ? FontWeight.normal : FontWeight.w500,
                        decoration: done ? TextDecoration.lineThrough : null,
                        color: done ? Colors.grey : null,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _todoChip(isShared ? '家庭共享' : '个人待办', badgeColor),
                        if (isFocus) _todoChip('已置顶', cs.primary, icon: Icons.push_pin),
                        if (isOverdue) _todoChip('已逾期', const Color(0xFFDC2626)),
                        if (dueText != null) ...[
                          Text(
                            dueText,
                            style: TextStyle(
                              fontSize: 11,
                              color: dueColor,
                              fontWeight: (isOverdue || isToday) ? FontWeight.w600 : FontWeight.normal,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: Icon(Icons.delete_outline, size: 20, color: Colors.grey.shade500),
                onPressed: () => s.deleteItem('todos', t['id'].toString()),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLedger(AppState s) {
    final cs = Theme.of(context).colorScheme;
    final myId = s.currentMember?['id']?.toString();
    final pendingMine = s.transactions
        .where((tx) => tx['confirm_status'] == 'pending' && tx['owner_id']?.toString() == myId)
        .toList();
    final confirmed = s.transactions.where((tx) => tx['confirm_status'] != 'pending').toList();

    double totalExpense = 0;
    double totalIncome = 0;
    for (final tx in confirmed) {
      final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
      // 正向入账（收入或退款）计入收入侧；退款本轮映射为 income + 分类「退款」自动命中，
      // 未来后端直接返回 type 'refund' 时也按正数计入收入，不再被误算作支出。
      if (_isPositiveTx(tx)) {
        totalIncome += amt;
      } else {
        totalExpense += amt;
      }
    }
    final balance = totalIncome - totalExpense;

    // 本月总览：按 occurred_at 的本地月份归属，收入/支出看 type（沿用 _isPositiveTx，refund 计收入侧）。
    final monthKey = monthKeyLocal(DateTime.now());
    double monthIncome = 0;
    double monthExpense = 0;
    for (final tx in confirmed) {
      final at = parseLedgerTimestamp(tx['occurred_at']);
      if (at == null || monthKeyLocal(at) != monthKey) continue;
      final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
      if (_isPositiveTx(tx)) {
        monthIncome += amt;
      } else {
        monthExpense += amt;
      }
    }
    final monthBalance = monthIncome - monthExpense;
    final dupGroups = findDuplicateGroups(s.transactions)
        .where((g) => !_ignoredDuplicateGroups.contains(_duplicateGroupKey(g)))
        .toList();

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 88),
      children: [
        // 渐变财务总览看板卡片
        Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [cs.primary, cs.primary.withValues(alpha: 0.78)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('个人私人账本（仅本人可见）', style: TextStyle(color: Colors.white.withValues(alpha: 0.85), fontSize: 12)),
                  const Spacer(),
                  Icon(Icons.lock_outline, size: 15, color: Colors.white.withValues(alpha: 0.85)),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '¥${totalExpense.toStringAsFixed(2)}',
                style: const TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.bold, letterSpacing: -0.5),
              ),
              Text('累计支出', style: TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: 12)),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('累计收入', style: TextStyle(color: Colors.white.withValues(alpha: 0.78), fontSize: 11)),
                        Text('¥${totalIncome.toStringAsFixed(2)}', style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('账面结余', style: TextStyle(color: Colors.white.withValues(alpha: 0.78), fontSize: 11)),
                        Text(
                          '${balance >= 0 ? '+' : ''}¥${balance.toStringAsFixed(2)}',
                          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white.withValues(alpha: 0.2),
                      foregroundColor: Colors.white,
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: s.isConfigured ? () => _recognizeFromImage(ImageSource.gallery) : null,
                    icon: const Icon(Icons.document_scanner_outlined, size: 16),
                    label: const Text('识图记账', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
        ),
        _buildMonthOverview(monthKey, monthIncome, monthExpense, monthBalance),
        _buildLedgerShortcuts(s),
        if (dupGroups.isNotEmpty) _buildDuplicateBanner(dupGroups),
        _buildBudgetCard(s),
        if (s.isAdmin && s.showAdminFamilyLedger && s.adminFamilyTx != null)
          Card(
            color: Theme.of(context).colorScheme.tertiaryContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('管理员 · 家庭整合账单（侧边栏已开启）', style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 6),
                  Text(
                    '全家合计：支出 ¥${((s.adminFamilyTx!['total_expense'] as num?) ?? 0).toStringAsFixed(2)} · 收入 ¥${((s.adminFamilyTx!['total_income'] as num?) ?? 0).toStringAsFixed(2)}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  ...((s.adminFamilyTx!['by_member'] as List<dynamic>? ?? []).map((m) {
                    final mm = m as Map<String, dynamic>;
                    return Text(
                      '· ${mm['member_name']}：支出 ¥${((mm['expense'] as num?) ?? 0).toStringAsFixed(2)} / 收入 ¥${((mm['income'] as num?) ?? 0).toStringAsFixed(2)}（${mm['count']}笔）',
                      style: const TextStyle(fontSize: 12),
                    );
                  })),
                ],
              ),
            ),
          ),
        if (pendingMine.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
            child: Text('待确认自动记账', style: Theme.of(context).textTheme.titleSmall),
          ),
          ...pendingMine.map((tx) {
            final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
            final isRefund = _isRefundTx(tx);
            final isPositive = _isPositiveTx(tx);
            final catLabel = isRefund ? '退款' : '${tx['category'] ?? '自动记账'}';
            return Card(
              color: Theme.of(context).colorScheme.secondaryContainer,
              child: ListTile(
                title: Text(
                  '$catLabel ${isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                  style: isRefund
                      ? const TextStyle(color: Color(0xFF10B981), fontWeight: FontWeight.w600)
                      : null,
                ),
                subtitle: Text('${tx['note'] ?? ''}'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(onPressed: () => s.deleteItem('transactions', tx['id'].toString()), child: const Text('忽略')),
                    FilledButton(onPressed: () => s.confirmTransaction(tx), child: const Text('确认')),
                  ],
                ),
              ),
            );
          }),
        ],
        if (confirmed.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 40),
            child: Center(child: Text('暂无个人账单，点右下角 + 手动记账或拍照 AI 识图记账')),
          )
        else
          ...confirmed.map((tx) {
            final isRefund = _isRefundTx(tx);
            final isPositive = _isPositiveTx(tx);
            final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
            final cat = isRefund ? '退款' : (tx['category'] ?? '其他').toString();
            final note = (tx['note'] ?? '').toString();
            final occurred = (tx['occurred_at'] ?? '').toString();
            final dateLabel = occurred.length >= 10 ? occurred.substring(0, 10) : occurred;
            final style = isRefund
                ? (Icons.assignment_return_outlined, const Color(0xFF10B981))
                : _categoryStyle(cat, isPositive);
            return Card(
              child: ListTile(
                onTap: () => _addTransactionDialog(editing: tx),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                leading: CircleAvatar(
                  backgroundColor: style.$2.withValues(alpha: 0.14),
                  child: Icon(style.$1, color: style.$2, size: 20),
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        note.isNotEmpty ? note : cat,
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      '${isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                        color: isPositive ? const Color(0xFF10B981) : const Color(0xFFE11D48),
                      ),
                    ),
                  ],
                ),
                subtitle: Text('$cat · $dateLabel', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                trailing: IconButton(
                  icon: Icon(Icons.delete_outline, size: 20, color: Colors.grey.shade500),
                  onPressed: () async {
                    try {
                      await s.deleteItem('transactions', tx['id'].toString());
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('账单已删除')));
                      }
                    } catch (e) {
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('删除失败：$e')));
                      }
                    }
                  },
                ),
              ),
            );
          }),
      ],
    );
  }

  Widget _buildGoals(AppState s) {
    if (s.goals.isEmpty) {
      return const Center(child: Text('还没有目标，点右下角 + 新建'));
    }
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: s.goals.length,
      itemBuilder: (_, i) {
        final g = s.goals[i];
        final cur = (g['current_value'] as num?)?.toDouble() ?? 0;
        final target = (g['target_value'] as num?)?.toDouble() ?? 1;
        final progress = target > 0 ? (cur / target).clamp(0.0, 1.0) : 0.0;
        return Card(
          child: ListTile(
            title: Text(g['title']?.toString() ?? ''),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 6),
                LinearProgressIndicator(value: progress),
                const SizedBox(height: 4),
                Text('${cur.toStringAsFixed(0)} / ${target.toStringAsFixed(0)} ${g['unit'] ?? ''} (${g['goal_type']})'),
              ],
            ),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              onPressed: () => s.deleteItem('goals', g['id'].toString()),
            ),
          ),
        );
      },
    );
  }

  Widget _buildBudgetCard(AppState s) {
    final month = s.currentMonthKey;
    final monthBudgets = s.budgets.where((b) => b['month'] == month).toList();
    final expenseMap = s.currentMonthExpenseByCategory;
    final cs = Theme.of(context).colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.pie_chart_outline, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Text('$month 月度预算', style: Theme.of(context).textTheme.titleSmall),
                const Spacer(),
                TextButton.icon(
                  onPressed: s.isConfigured ? _setBudgetDialog : null,
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text('设预算'),
                ),
              ],
            ),
            if (monthBudgets.isEmpty)
              const Text('未设置本月预算，点击右上角「设预算」可开启分类超支预警', style: TextStyle(fontSize: 12, color: Colors.grey))
            else
              ...monthBudgets.map((b) {
                final cat = (b['category'] ?? '总预算').toString();
                final limit = (b['amount'] as num?)?.toDouble() ?? 1;
                final spent = expenseMap[cat] ?? 0;
                final ratio = limit > 0 ? (spent / limit).clamp(0.0, 1.0) : 0.0;
                final over = spent > limit;
                final warn = !over && spent >= limit * 0.8;
                final barColor = over ? cs.error : (warn ? Colors.orange : cs.primary);

                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(cat, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
                          const Spacer(),
                          Text(
                            '¥${spent.toStringAsFixed(0)} / ¥${limit.toStringAsFixed(0)}${over ? '（已超支!）' : (warn ? '（将超支）' : '')}',
                            style: TextStyle(fontSize: 12, color: over ? cs.error : (warn ? Colors.orange : null)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(value: ratio, minHeight: 6, color: barColor),
                      ),
                    ],
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }

  Future<void> _setBudgetDialog() async {
    final amtCtrl = TextEditingController(text: '2000');
    String cat = '总预算';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text('设置 ${widget.state.currentMonthKey} 预算'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: ['总预算', '餐饮', '交通', '日用', '娱乐', '购物'].map((c) {
                  return ChoiceChip(
                    label: Text(c),
                    selected: cat == c,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setS(() => cat = c),
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: amtCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: '预算金额', prefixText: '¥ ', border: OutlineInputBorder(), isDense: true),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
          ],
        ),
      ),
    );
    final val = double.tryParse(amtCtrl.text.trim());
    if (ok == true && val != null && val > 0) {
      await widget.state.upsertBudget(month: widget.state.currentMonthKey, category: cat, amount: val);
    }
  }

  Widget _buildInbox(AppState s) {
    if (s.inbox.isEmpty) {
      return const Center(child: Text('收集箱为空，点右下角 + 可存文字、链接或图片'));
    }
    final cs = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 84, top: 4),
      itemCount: s.inbox.length,
      itemBuilder: (_, i) {
        final item = s.inbox[i];
        final processed = item['processed_at'] != null && item['processed_at'].toString().isNotEmpty;
        final imgUrl = (item['image_url'] ?? '').toString();
        final linkUrl = (item['url'] ?? '').toString();
        final content = (item['content'] ?? '').toString();
        return Card(
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        processed
                            ? Icons.check_circle_outline
                            : (imgUrl.isNotEmpty
                                ? Icons.image_outlined
                                : (linkUrl.isNotEmpty ? Icons.link : Icons.notes_outlined)),
                        size: 18,
                        color: processed ? Colors.green : cs.primary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        content,
                        style: TextStyle(
                          fontSize: 14.5,
                          decoration: processed ? TextDecoration.lineThrough : null,
                          color: processed ? Colors.grey : null,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () => s.deleteItem('inbox', item['id'].toString()),
                    ),
                  ],
                ),
                if (linkUrl.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: ActionChip(
                      avatar: Icon(Icons.open_in_new, size: 15, color: cs.primary),
                      label: Text(linkUrl, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: cs.primary)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () async {
                        final u = Uri.tryParse(linkUrl);
                        if (u != null && await canLaunchUrl(u)) {
                          await launchUrl(u, mode: LaunchMode.externalApplication);
                        }
                      },
                    ),
                  ),
                if (imgUrl.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: GestureDetector(
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => Dialog(
                          insetPadding: const EdgeInsets.all(12),
                          child: InteractiveViewer(
                            child: Image.network(s.client.fullUrl(imgUrl), headers: s.client.authHeaders, fit: BoxFit.contain),
                          ),
                        ),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: Image.network(
                          s.client.fullUrl(imgUrl),
                          headers: s.client.authHeaders,
                          height: 150,
                          width: double.infinity,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => const Text('[图片加载失败]'),
                        ),
                      ),
                    ),
                  ),
                Row(
                  children: [
                    Text(
                      '${item['created_at']?.toString().substring(0, 16) ?? ''}${processed ? ' · 已转化' : ''}',
                      style: const TextStyle(fontSize: 11, color: Colors.grey),
                    ),
                    const Spacer(),
                    if (!processed) ...[
                      TextButton(
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () async {
                          await s.convertInboxToTodo(item);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已转为待办')));
                          }
                        },
                        child: const Text('转待办'),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () async {
                          await s.convertInboxToGoal(item);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已转为目标')));
                          }
                        },
                        child: const Text('转目标'),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 退款识别：本轮后端 transactions.type 只允许 expense/income，退款先映射为
/// income + category '退款'；未来后端开放 type 'refund' 时同样识别，统一按退款展示。
bool _isRefundTx(Map<String, dynamic> tx) =>
    tx['type'] == 'refund' ||
    (tx['type'] == 'income' && tx['category']?.toString() == '退款');

/// 正向入账（收入或退款）：金额前显示 '+'，用收入同款绿色；其余按支出展示。
bool _isPositiveTx(Map<String, dynamic> tx) =>
    tx['type'] == 'income' || tx['type'] == 'refund';

// -----------------------------------------------------------------------------
// 1.5.0 outbox：顶部待同步胶囊 + 失败重试 bottom sheet（只读 outbox / 调 flushOutbox）
// -----------------------------------------------------------------------------

const String _kOutboxBadgeKey = 'action-outbox-badge';

String _outboxOpLabel(String op) {
  switch (op) {
    case 'delete':
      return '删除';
    case 'upsert':
      return '保存';
    default:
      return op;
  }
}

String _outboxErrorText(Object e) {
  final s = e.toString().trim();
  if (s.startsWith('Exception: ')) {
    final rest = s.substring('Exception: '.length).trim();
    return rest.isEmpty ? '未知错误' : rest;
  }
  return s.isEmpty ? '未知错误' : s;
}

/// AppBar 里的 outbox 状态胶囊：`pendingCount + failedCount > 0` 才出现，
/// 失败（failedCount > 0）用主题的警示色（errorContainer/onErrorContainer）。
class _OutboxBadge extends StatelessWidget {
  const _OutboxBadge({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state.outbox,
      builder: (context, _) {
        final outbox = state.outbox;
        final pending = outbox.pendingCount;
        final failed = outbox.failedCount;
        final total = pending + failed;
        if (total <= 0) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        final danger = failed > 0;
        final bg = danger ? cs.errorContainer : cs.secondaryContainer;
        final fg = danger ? cs.onErrorContainer : cs.onSecondaryContainer;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          child: Material(
            color: bg,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey(_kOutboxBadgeKey),
              borderRadius: BorderRadius.circular(999),
              onTap: () => _showOutboxSheet(context, state),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      danger ? Icons.sync_problem : Icons.cloud_upload_outlined,
                      size: 14,
                      color: fg,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '待同步 $total',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

Future<void> _showOutboxSheet(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _OutboxSheet(state: state),
  );
}

/// 待同步队列 bottom sheet：逐条显示 resource/op/attempts/lastError，
/// 右上角「重试」统一调用 `state.flushOutbox()`。
class _OutboxSheet extends StatefulWidget {
  const _OutboxSheet({required this.state});

  final AppState state;

  @override
  State<_OutboxSheet> createState() => _OutboxSheetState();
}

class _OutboxSheetState extends State<_OutboxSheet> {
  bool _busy = false;
  String? _hint;

  Future<void> _retry() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _hint = null;
    });
    String? err;
    try {
      // r-cli 契约：Future<void> flushOutbox()（手动重试入口）。
      await widget.state.flushOutbox();
    } catch (e) {
      err = _outboxErrorText(e);
    }
    if (!mounted) return;
    final outbox = widget.state.outbox;
    final left = outbox.pendingCount + outbox.failedCount;
    setState(() {
      _busy = false;
      if (err != null) {
        _hint = '重试失败：$err';
      } else if (left <= 0) {
        _hint = '已全部同步';
      } else {
        _hint = '重试完成：仍有 $left 条待同步（失败 ${outbox.failedCount} 条）';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final cs = Theme.of(context).colorScheme;
    final maxHeight = MediaQuery.of(context).size.height * 0.7;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: ListenableBuilder(
          listenable: s.outbox,
          builder: (context, _) {
            final outbox = s.outbox;
            final entries = outbox.entries;
            final pending = outbox.pendingCount;
            final failed = outbox.failedCount;
            final total = pending + failed;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '待同步 $total',
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '待同步 $pending 条 · 失败 $failed 条',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        key: const ValueKey('outbox-retry'),
                        onPressed: _busy || total <= 0 ? null : _retry,
                        icon: _busy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 18),
                        label: Text(_busy ? '重试中…' : '重试'),
                      ),
                    ],
                  ),
                ),
                if (_hint != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      _hint!,
                      key: const ValueKey('outbox-retry-hint'),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
                    child: Text(
                      '没有待同步的修改',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      key: const ValueKey('outbox-list'),
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                      itemCount: entries.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, index) =>
                          _buildEntryCard(context, entries[index]),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildEntryCard(BuildContext context, OutboxEntry e) {
    final cs = Theme.of(context).colorScheme;
    final failed = e.status == 'failed';
    final isDelete = e.op == 'delete';
    final fg = failed ? cs.error : cs.primary;
    final bg = failed ? cs.errorContainer : cs.secondaryContainer;
    final onBg = failed ? cs.onErrorContainer : cs.onSecondaryContainer;
    final lastError = (e.lastError ?? '').trim();
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: failed ? cs.error.withValues(alpha: 0.45) : cs.outlineVariant,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              isDelete ? Icons.delete_outline : Icons.edit_outlined,
              size: 18,
              color: fg,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${recycleResourceLabel(e.resource)} · ${_outboxOpLabel(e.op)}',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${e.resource} · ${e.op} · 尝试 ${e.attempts} 次',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                if (lastError.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    '最近错误：$lastError',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.35,
                      color: failed ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              failed ? '失败' : '待同步',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: onBg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// AA 分摊编辑行草稿（action_page 私有；只在记账弹窗存活期间使用）。
class _AaDraftRow {
  _AaDraftRow({String name = '', String amount = ''})
      : nameCtrl = TextEditingController(text: name),
        amountCtrl = TextEditingController(text: amount);

  final TextEditingController nameCtrl;
  final TextEditingController amountCtrl;
}

/// 疑似重复组的稳定 key（成员 id 原始顺序拼接；组已是时间升序）。
String _duplicateGroupKey(List<Map<String, dynamic>> group) =>
    group.map((t) => t['id']?.toString() ?? '').join('|');

/// 交易来源的中文标签（与后端 source 取值一一对应）。
String _ledgerSourceLabel(String? source) {
  switch (source) {
    case 'manual':
      return '手动';
    case 'auto_notification':
      return '通知';
    case 'recurring':
      return '周期账';
    case 'import':
      return '导入';
    default:
      return (source == null || source.isEmpty) ? '手动' : source;
  }
}

/// 本地时间 `yyyy-MM-dd HH:mm`（用于疑似重复确认面板）。
String _formatLocalDateTime(DateTime local) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

/// 金额回填文本框用：整数不带小数，其余保留两位。
String _plainAmount(double value) {
  if (value == value.roundToDouble()) return value.toStringAsFixed(0);
  return value.toStringAsFixed(2);
}
