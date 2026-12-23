// v2.0 行程导入（方案 §4.5.3 #12 / P4）：粘贴 12306 / 航班文本 → 解析预览
// （可编辑、勾选）→ state.upsertLocalResource('trips', {...})，用 findChinaCity 补坐标。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_state.dart';
import '../../utils/china_cities.dart';
import '../../utils/trip_text_parse.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

const Map<String, String> kTripTransportLabels = <String, String>{
  'train': '火车',
  'plane': '飞机',
  'other': '其他',
};

const Map<String, String> kTripVisitLabels = <String, String>{
  'travel': '旅行',
  'business': '出差',
  'visit': '探亲',
  'other': '其他',
};

class _TripDraft {
  _TripDraft(this.candidate) : selected = true;

  final TripTextCandidate candidate;
  bool selected;
}

class TripImportPage extends StatefulWidget {
  const TripImportPage({super.key, required this.state,this.initialText});
  final String? initialText;

  final AppState state;

  @override
  State<TripImportPage> createState() => _TripImportPageState();
}

class _TripImportPageState extends State<TripImportPage> {
  late final TextEditingController _inputCtrl = TextEditingController(text:widget.initialText);
  final List<_TripDraft> _drafts = <_TripDraft>[];
  List<String> _topWarnings = const <String>[];
  bool _importing = false;
  String _resultText = '';

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  void _parse() {
    final res = parseTripText(_inputCtrl.text);
    setState(() {
      _drafts
        ..clear()
        ..addAll(res.candidates.map(_TripDraft.new));
      _topWarnings = res.warnings;
      _resultText = '';
    });
  }

  Future<void> _pasteFromClipboard() async {
    String text = '';
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      text = data?.text ?? '';
    } catch (_) {}
    if (!mounted) return;
    if (text.trim().isEmpty) {
      plannerSnack(context, '剪贴板里没有文字内容', error: true);
      return;
    }
    _inputCtrl.text = text;
    _parse();
  }

  void _updateCandidate(_TripDraft d, VoidCallback change) {
    setState(change);
  }

  Future<void> _importSelected() async {
    if (_importing) return;
    final picked = _drafts.where((d) => d.selected).toList();
    if (picked.isEmpty) {
      plannerSnack(context, '请先勾选要导入的行程', error: true);
      return;
    }
    setState(() => _importing = true);
    var imported = 0;
    var failed = 0;
    final now = DateTime.now().microsecondsSinceEpoch;
    for (var i = 0; i < picked.length; i++) {
      final c = picked[i].candidate;
      final cityName = c.cityName.trim();
      if (cityName.isEmpty) {
        failed++;
        continue;
      }
      final located = findChinaCity(cityName, preferProvince: c.province);
      final province = (c.province ?? '').trim().isNotEmpty
          ? c.province!.trim()
          : (located?.province ?? '');
      final startDate = c.startDate.trim().isEmpty ? plannerYmd(DateTime.now()) : c.startDate.trim();
      final endDate = (c.endDate ?? '').trim();
      final row = <String, dynamic>{
        'id': 'trip-$now-$i',
        'city_name': cityName,
        'province': province,
        'start_date': startDate,
        'end_date': endDate.isEmpty ? null : endDate,
        'notes': c.notes.trim(),
        'lat': located?.city.lat,
        'lng': located?.city.lng,
        'visit_type': c.visitType,
        'transport_mode': c.transportMode,
      };
      try {
        await widget.state.upsertLocalResource('trips', row);
        imported++;
        picked[i].selected = false;
      } catch (_) {
        failed++;
      }
    }
    if (!mounted) return;
    setState(() {
      _importing = false;
      _resultText = '已导入 $imported 条行程${failed > 0 ? '，$failed 条失败' : ''}';
    });
    plannerSnack(
      context,
      _resultText,
      error: imported == 0,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final selectedCount = _drafts.where((d) => d.selected).length;
    return Scaffold(
      key: const ValueKey('trip-import-page'),
      appBar: AppBar(title: const Text('行程导入')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 32),
        children: [
          const PlannerNote(
            '粘贴 12306 购票短信/邮件或航班行程文本，自动识别车次/航班号、出发到达城市与日期；预览可逐项编辑与勾选，导入后写入足迹（不登录抓取任何账号）。',
            icon: Icons.train_outlined,
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('trip-import-input'),
            controller: _inputCtrl,
            minLines: 4,
            maxLines: 8,
            decoration: const InputDecoration(
              labelText: '粘贴 12306 / 机票行程文本',
              hintText: '例：\nG1234 北京南站 上海虹桥站 2026-12-25 08:00\n或：CA1501 北京飞往上海 2026-12-25',
              alignLabelWithHint: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('trip-import-paste'),
                  onPressed: _pasteFromClipboard,
                  icon: const Icon(Icons.content_paste_go_rounded, size: 18),
                  label: const Text('从剪贴板粘贴'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.icon(
                  key: const ValueKey('trip-import-parse'),
                  onPressed: _parse,
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                  label: const Text('解析预览'),
                ),
              ),
            ],
          ),
          if (_topWarnings.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final w in _topWarnings)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        '· $w',
                        style: TextStyle(fontSize: 12, color: cs.error),
                      ),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          if (_drafts.isNotEmpty)
            Row(
              children: [
                Expanded(
                  child: Text(
                    '解析到 ${_drafts.length} 条候选行程（已选 $selectedCount 条）',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          if (_drafts.isNotEmpty) const SizedBox(height: 4),
          for (var i = 0; i < _drafts.length; i++) _buildDraftCard(cs, i, _drafts[i]),
          if (_drafts.isNotEmpty) ...[
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('trip-import-confirm'),
              onPressed: _importing ? null : _importSelected,
              icon: _importing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save_alt_rounded, size: 18),
              label: Text(_importing ? '正在导入…' : '导入所选行程（$selectedCount）'),
            ),
          ],
          if (_resultText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                _resultText,
                key: const ValueKey('trip-import-result'),
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: cs.primary),
              ),
            ),
          const SizedBox(height: 8),
          const PlannerNote('未识别到的字段已给出默认值并提示；导入前可直接修改城市、日期、交通方式与备注，坐标按内置城市表自动补齐。'),
        ],
      ),
    );
  }

  Widget _buildDraftCard(ColorScheme cs, int index, _TripDraft draft) {
    final c = draft.candidate;
    return Card(
      key: ValueKey('trip-candidate-$index'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Checkbox(
                  key: ValueKey('trip-candidate-select-$index'),
                  value: draft.selected,
                  onChanged: (v) => setState(() => draft.selected = v ?? false),
                ),
                Expanded(
                  child: Text(
                    c.title,
                    style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            if (c.warnings.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  c.warnings.join('；'),
                  style: TextStyle(fontSize: 11.5, color: cs.error),
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: TextFormField(
                    key: ValueKey('trip-candidate-city-$index'),
                    initialValue: c.cityName,
                    decoration: const InputDecoration(labelText: '到达城市', isDense: true),
                    onChanged: (v) => c.cityName = v.trim(),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextFormField(
                    key: ValueKey('trip-candidate-start-$index'),
                    initialValue: c.startDate,
                    decoration: const InputDecoration(labelText: '开始日期（YYYY-MM-DD）', isDense: true),
                    onChanged: (v) => c.startDate = v.trim(),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextFormField(
                    key: ValueKey('trip-candidate-end-$index'),
                    initialValue: c.endDate ?? '',
                    decoration: const InputDecoration(labelText: '结束日期（选填）', isDense: true),
                    onChanged: (v) => c.endDate = v.trim(),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: AppDropdownField<String>(
                    key: ValueKey('trip-candidate-mode-$index'),
                    label: '交通方式',
                    value: c.transportMode,
                    items: [
                      for (final e in kTripTransportLabels.entries)
                        AppDropdownOption<String>(value: e.key, label: e.value),
                    ],
                    onChanged: (v) => _updateCandidate(draft, () => c.transportMode = v ?? 'other'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            AppDropdownField<String>(
              key: ValueKey('trip-candidate-visit-$index'),
              label: '出行类型',
              value: c.visitType,
              items: [
                for (final e in kTripVisitLabels.entries)
                  AppDropdownOption<String>(value: e.key, label: e.value),
              ],
              onChanged: (v) => _updateCandidate(draft, () => c.visitType = v ?? 'travel'),
            ),
            const SizedBox(height: 6),
            TextFormField(
              key: ValueKey('trip-candidate-notes-$index'),
              initialValue: c.notes,
              decoration: const InputDecoration(labelText: '备注', isDense: true),
              onChanged: (v) => c.notes = v.trim(),
            ),
          ],
        ),
      ),
    );
  }
}
