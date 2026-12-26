// ignore_for_file: deprecated_member_use
// 说明：根壳与现有页面仍使用 flutter/material，本页须与它们保持同一套 Material
// 类型（Theme / ScaffoldMessenger / Navigator 才能互通），故不改用 material_ui。
import 'package:flutter/material.dart';

import '../features/weekly_decisions/weekly_decisions_models.dart';
import '../features/weekly_decisions/weekly_decisions_page.dart';
import '../services/app_state.dart';
import '../widgets/markdown_message_view.dart';
import 'report_detail_page.dart';

/// 独立的「AI 个人周报 & 月度深度洞察」详情页（双 Tab + Markdown 富文本渲染）
/// v1.6：右上角「报告中心」进入固定章节的日/周/月快照中心（旧接口仍兼容，生成后会落库快照）。
class WeeklyReportDetailPage extends StatefulWidget {
  final AppState state;
  const WeeklyReportDetailPage({super.key, required this.state});

  @override
  State<WeeklyReportDetailPage> createState() => _WeeklyReportDetailPageState();
}

class _WeeklyReportDetailPageState extends State<WeeklyReportDetailPage> {
  int _tab = 0; // 0=周报 1=月度洞察

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Text(_tab == 0 ? 'AI 个人周报' : 'AI 月度深度洞察'),
          actions: [
            IconButton(
              key: const Key('weekly-report-open-center'),
              tooltip: '报告中心',
              icon: const Icon(Icons.description_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ReportCenterPage(
                    state: s,
                    initialType: _tab == 0 ? 'weekly' : 'monthly',
                  ),
                ),
              ),
            ),
            TextButton.icon(
              onPressed: !s.isConfigured || s.isGeneratingReport
                  ? null
                  : () async {
                      try {
                        if (_tab == 0) {
                          await s.generateWeeklyReport();
                        } else {
                          await s.generateMonthlyInsight();
                        }
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context)
                              .showSnackBar(SnackBar(content: Text('生成失败：$e')));
                        }
                      }
                    },
              icon: const Icon(Icons.auto_awesome, size: 18),
              label: Text(
                s.isGeneratingReport ? '生成中…' : (_tab == 0 ? '生成本周' : '生成本月'),
              ),
            ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: SegmentedButton<int>(
                segments: const [
                  ButtonSegment(
                    value: 0,
                    icon: Icon(Icons.calendar_view_week),
                    label: Text('个人周报'),
                  ),
                  ButtonSegment(
                    value: 1,
                    icon: Icon(Icons.insights),
                    label: Text('月度深度洞察'),
                  ),
                ],
                selected: {_tab},
                onSelectionChanged: (v) => setState(() => _tab = v.first),
              ),
            ),
            Expanded(
              child: _tab == 0 ? _buildWeekly(s, cs) : _buildMonthly(s, cs),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWeekly(AppState s, ColorScheme cs) {
    final reports = s.reports;
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        if (reports.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: Text('还没有个人周报，点右上角「生成本周」即可生成')),
          )
        else
          for (final r in reports)
            Card(
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '周起始日：${r['week_start_date']}',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const Divider(height: 16),
                    MarkdownMessageView(
                      text: r['summary_markdown']?.toString() ?? '',
                      textColor: cs.onSurface,
                    ),
                  ],
                ),
              ),
            ),
        // E3 · 本人回顾（个人周报）末尾：个人作用域的「本周还要决定什么」
        // 内嵌区块（原地处理 / 稍后提醒 / 本周忽略；不依赖 AI）。
        const SizedBox(height: 8),
        WeeklyDecisionsSection(
          key: const ValueKey('weekly-decisions-section-personal'),
          state: s,
          scope: WeeklyScope.personal,
        ),
      ],
    );
  }

  Widget _buildMonthly(AppState s, ColorScheme cs) {
    final insight = s.latestMonthlyInsight;
    if (insight == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.insights, size: 48, color: cs.primary),
              const SizedBox(height: 10),
              const Text(
                'AI 月度深度洞察（仅汇总本人数据）',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              const Text(
                '自动分析本月收支结构、预算执行、作息规律，并给出下月行动建议。',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey),
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: !s.isConfigured || s.isGeneratingReport
                    ? null
                    : () => s.generateMonthlyInsight(),
                icon: const Icon(Icons.auto_awesome),
                label: Text(s.isGeneratingReport ? '正在分析生成…' : '立即生成本月洞察'),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '月份：${insight['month']}',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const Divider(height: 16),
                MarkdownMessageView(
                  text: insight['summary_markdown']?.toString() ?? '',
                  textColor: cs.onSurface,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
