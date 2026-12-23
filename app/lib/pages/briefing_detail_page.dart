import 'package:flutter/material.dart';
import '../widgets/home/home_sheets.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/app_state.dart';
import '../widgets/oil_price_card.dart';

/// 把一个主题文本规整为「一个主题」：去掉首尾空白，连续空白（含全角空格、换行、制表）压成一个空格；
/// 不按空格拆分词组内部空格（如 `Flutter Web 性能` 仍是一个主题）。
String normalizeTopicText(String raw) {
  return raw.replaceAll(RegExp(r'[\s\u3000]+'), ' ').trim();
}

String _topicKey(String raw) => normalizeTopicText(raw).toLowerCase();

/// 追加一个主题：规整后为空则忽略；大小写不敏感去重（保留已有写法）。返回新列表，不修改入参。
List<String> addTopicToList(List<String> topics, String raw) {
  final cleaned = <String>[for (final t in topics) normalizeTopicText(t)]
      .where((e) => e.isNotEmpty)
      .toList();
  final added = normalizeTopicText(raw);
  if (added.isEmpty) return cleaned;
  final key = added.toLowerCase();
  if (cleaned.any((e) => e.toLowerCase() == key)) return cleaned;
  return [...cleaned, added];
}

/// 删除一个主题（大小写不敏感）。返回新列表，不修改入参。
List<String> removeTopicFromList(List<String> topics, String topic) {
  final key = _topicKey(topic);
  return [
    for (final t in topics)
      if (_topicKey(t) != key && normalizeTopicText(t).isNotEmpty) normalizeTopicText(t),
  ];
}

/// 编辑第 [index] 个主题：新文本为空视为删除；与其它主题重名时保留首次出现的位置。返回新列表。
List<String> replaceTopicInList(List<String> topics, int index, String raw) {
  if (index < 0 || index >= topics.length) {
    return [for (final t in topics) normalizeTopicText(t)].where((e) => e.isNotEmpty).toList();
  }
  final replacement = normalizeTopicText(raw);
  final seen = <String>{};
  final result = <String>[];
  for (var i = 0; i < topics.length; i++) {
    final candidate = i == index ? replacement : normalizeTopicText(topics[i]);
    if (candidate.isEmpty) continue;
    final key = candidate.toLowerCase();
    if (seen.add(key)) result.add(candidate);
  }
  return result;
}

/// 「我的关注」里的一条独立检索结果。
class TopicFocusItem {
  const TopicFocusItem({
    required this.title,
    required this.url,
    required this.source,
    this.snippet,
    this.publishedAt,
  });

  final String title;
  final String url;
  final String source;
  final String? snippet;
  final String? publishedAt;
}

/// 「我的关注」里的一个主题小节：主题名 + 条数 + 条目。
class TopicFocusGroup {
  const TopicFocusGroup({required this.topic, required this.items});

  final String topic;
  final List<TopicFocusItem> items;
}

List<TopicFocusGroup> _parseTopicFocusRaw(dynamic raw) {
  if (raw == null) return const [];
  // 兼容 {topic: {items: [...]}} 与 {topic: [...]} 两种 Map 包装形态。
  if (raw is Map) {
    final wrapped = <Map<String, dynamic>>[];
    raw.forEach((key, value) {
      if (value is Map) {
        wrapped.add(<String, dynamic>{'topic': key.toString(), 'items': value['items']});
      } else if (value is List) {
        wrapped.add(<String, dynamic>{'topic': key.toString(), 'items': value});
      }
    });
    raw = wrapped;
  }
  if (raw is! List) return const [];
  final groups = <TopicFocusGroup>[];
  for (final g in raw) {
    if (g is! Map) continue;
    final topicRaw = g['topic'];
    final topic = topicRaw == null ? '' : topicRaw.toString().trim();
    final rawItems = g['items'];
    final items = <TopicFocusItem>[];
    if (rawItems is List) {
      for (final it in rawItems) {
        if (it is! Map) continue;
        final title = (it['title'] ?? '').toString().trim();
        final url = (it['url'] ?? '').toString().trim();
        if (title.isEmpty && url.isEmpty) continue;
        final snippetRaw = it['snippet'];
        final snippet = snippetRaw == null ? '' : snippetRaw.toString().trim();
        final pubRaw = it['published_at'];
        final publishedAt = pubRaw == null ? '' : pubRaw.toString().trim();
        final sourceRaw = it['source'];
        items.add(
          TopicFocusItem(
            title: title.isEmpty ? url : title,
            url: url,
            source: sourceRaw == null ? '' : sourceRaw.toString().trim(),
            snippet: snippet.isEmpty ? null : snippet,
            publishedAt: publishedAt.isEmpty ? null : publishedAt,
          ),
        );
      }
    }
    if (topic.isEmpty && items.isEmpty) continue;
    groups.add(TopicFocusGroup(topic: topic.isEmpty ? '关注主题' : topic, items: items));
  }
  return groups;
}

/// 防御式读取自定义主题独立检索结果：
/// 优先 `briefing['topic_focus']`，其次 `briefing['news_summary']` 为 Map 时的 `topic_focus` 键。
/// 结构 `[{topic: String, items: [{title, url, source, snippet?, published_at?}]}]`，字段缺失/类型不符时跳过。
List<TopicFocusGroup> parseTopicFocus(Map<String, dynamic> briefing) {
  dynamic raw = briefing['topic_focus'];
  if (raw == null) {
    final newsRaw = briefing['news_summary'];
    if (newsRaw is Map) raw = newsRaw['topic_focus'];
  }
  return _parseTopicFocusRaw(raw);
}

/// 合并 topic_focus 与本地保存的自定义主题：保证每个关注主题都有一个小节；
/// 服务端没有返回结果（或主题只在本地存在）时补一个 items 为空的小节，界面显示“暂未检索到…”。
List<TopicFocusGroup> buildFocusGroups(Map<String, dynamic> briefing, List<String> customTopics) {
  final groups = [...parseTopicFocus(briefing)];
  final existing = <String>{for (final g in groups) _topicKey(g.topic)};
  for (final t in customTopics) {
    final topic = normalizeTopicText(t);
    if (topic.isEmpty) continue;
    if (existing.add(topic.toLowerCase())) {
      groups.add(TopicFocusGroup(topic: topic, items: const []));
    }
  }
  return groups;
}

/// 综合热点：`news_summary` 正常是 List；防御它为 Map（包装形态）时从常见键里找列表。
List<Map<String, dynamic>> extractHotNews(Map<String, dynamic> briefing) {
  final raw = briefing['news_summary'];
  dynamic listRaw;
  if (raw is List) {
    listRaw = raw;
  } else if (raw is Map) {
    for (final key in const ['items', 'news', 'list', 'hot', 'hotspots']) {
      if (raw[key] is List) {
        listRaw = raw[key];
        break;
      }
    }
  }
  if (listRaw is! List) return const [];
  return [
    for (final e in listRaw)
      if (e is Map) Map<String, dynamic>.from(e),
  ];
}

/// 独立的「每日 AI 简报」详情页，保持首页清爽不冗长
class BriefingDetailPage extends StatelessWidget {
  final AppState state;
  const BriefingDetailPage({super.key, required this.state});

  Future<void> _openUrl(BuildContext context, String? raw) async {
    final src = raw?.trim() ?? '';
    if (src.isEmpty) return;
    final uri = Uri.tryParse(src);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('该条资讯没有可打开的有效链接')));
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('无法打开链接，请稍后重试')));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('无法打开链接，请稍后重试')));
      }
    }
  }

  Future<void> _editCustomTopics(BuildContext context) async {
    final topicInputCtrl = TextEditingController();
    final urlCtrl = TextEditingController(text: state.customBriefingUrls.join('\n'));
    const presets = [
      'AI大模型',
      '数码科技',
      '财经消费',
      '考研学习',
      '汽车新能源',
      '医药健康',
      '商业职场',
      '游戏影视',
      '国际时事',
    ];
    // 主题以“已确认的 chip 列表”为唯一数据源：输入框里的文字只是待添加草稿。
    final topics = <String>[];
    final seenInit = <String>{};
    for (final t in state.customBriefingTopics) {
      final n = normalizeTopicText(t);
      if (n.isNotEmpty && seenInit.add(n.toLowerCase())) topics.add(n);
    }
    int newsCount = state.briefingNewsCount;

    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          void applyTopics(List<String> next) {
            setS(() {
              topics
                ..clear()
                ..addAll(next);
            });
          }

          void addTopic(String raw) {
            final t = normalizeTopicText(raw);
            if (t.isEmpty) return;
            applyTopics(addTopicToList(topics, t));
            topicInputCtrl.clear();
          }

          Future<void> editTopic(int index) async {
            if (index < 0 || index >= topics.length) return;
            final ctrl = TextEditingController(text: topics[index]);
            final edited = await showDialog<String>(
              context: ctx,
              builder: (dCtx) => AlertDialog(
                title: const Text('编辑主题'),
                content: TextField(
                  controller: ctrl,
                  autofocus: true,
                  maxLines: 2,
                  minLines: 1,
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(
                    hintText: '一个主题可含空格，如 Flutter Web 性能',
                    helperText: '回车或点确定保存；留空则删除该主题',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (v) => Navigator.pop(dCtx, v),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(dCtx), child: const Text('取消')),
                  FilledButton(onPressed: () => Navigator.pop(dCtx, ctrl.text), child: const Text('确定')),
                ],
              ),
            );
            if (edited == null || !ctx.mounted) return;
            applyTopics(replaceTopicInList(topics, index, edited));
          }

          void togglePreset(String preset, bool on) {
            applyTopics(on ? addTopicToList(topics, preset) : removeTopicFromList(topics, preset));
          }

          return Padding(
            padding: EdgeInsets.fromLTRB(18, 4, 18, MediaQuery.of(ctx).viewInsets.bottom + 18),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '定制每日简报抓取规则',
                    style: Theme.of(ctx).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 14),
                  Text('1. 每次抓取精选条数', style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [10, 15, 20, 25].map((n) {
                      return ChoiceChip(
                        label: Text('$n 条'),
                        selected: newsCount == n,
                        onSelected: (_) => setS(() => newsCount = n),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  Text('2. 优先关注的主题领域', style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 4),
                  Text(
                    '一次输入一个主题；回车或点「添加」确认成一个标签，词组里的空格会保留。',
                    style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: topicInputCtrl,
                          textInputAction: TextInputAction.done,
                          onSubmitted: addTopic,
                          decoration: const InputDecoration(
                            hintText: '如 Flutter Web 性能 / 某高校图书馆 寒假开放时间',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: () => addTopic(topicInputCtrl.text),
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (topics.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        '还没有添加主题；可从下方预设里点选，或手动输入后回车。',
                        style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                      ),
                    )
                  else ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (var i = 0; i < topics.length; i++)
                          InputChip(
                            label: Text(topics[i]),
                            visualDensity: VisualDensity.compact,
                            onPressed: () => editTopic(i),
                            onDeleted: () => applyTopics(removeTopicFromList(topics, topics[i])),
                            deleteButtonTooltipMessage: '删除',
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '点主题可修改，点 × 删除；每个主题独立成为一个标签。',
                      style: TextStyle(fontSize: 11.5, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: presets.map((p) {
                      final on = topics.any((t) => t.toLowerCase() == p.toLowerCase());
                      return FilterChip(
                        label: Text(p),
                        selected: on,
                        visualDensity: VisualDensity.compact,
                        onSelected: (v) => togglePreset(p, v),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  Text('3. 自定义信息源链接（选填，不会在简报页暴露网址）', style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 6),
                  TextField(
                    controller: urlCtrl,
                    minLines: 2,
                    maxLines: 4,
                    decoration: const InputDecoration(
                      hintText: '每行一个 RSS 或网页链接（如 https://...）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 2,
                        child: FilledButton.icon(
                          onPressed: () => Navigator.pop(ctx, true),
                          icon: const Icon(Icons.auto_awesome, size: 18),
                          label: const Text('保存并立即抓取'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (ok == true) {
      final finalTopics = <String>[];
      final seen = <String>{};
      for (final t in topics) {
        final n = normalizeTopicText(t);
        if (n.isNotEmpty && seen.add(n.toLowerCase())) finalTopics.add(n);
      }
      final urls = urlCtrl.text
          .split(RegExp(r'[\r\n]+'))
          .map((e) => e.trim())
          .where((e) => e.startsWith('http://') || e.startsWith('https://'))
          .toList();
      await state.saveCustomBriefingConfig(topics: finalTopics, urls: urls, newsCount: newsCount);
      if (state.isConfigured) {
        try {
          await state.generateBriefingForCurrentRegion();
        } catch (e) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('配置已保存，刷新简报失败：$e')));
          }
        }
      }
    }
  }

  Widget _buildTopicItem(BuildContext context, TopicFocusItem item) {
    final cs = Theme.of(context).colorScheme;
    final metaStyle = TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.3);
    final hasUrl = item.url.isNotEmpty;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: hasUrl ? () => _openUrl(context, item.url) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    item.title,
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, height: 1.35, color: cs.onSurface),
                  ),
                ),
                if (hasUrl) ...[
                  const SizedBox(width: 4),
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(Icons.open_in_new, size: 15, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
            if (item.snippet != null) ...[
              const SizedBox(height: 4),
              Text(
                item.snippet!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 5),
            Wrap(
              spacing: 10,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.public, size: 13, color: cs.onSurfaceVariant),
                    const SizedBox(width: 3),
                    Text(item.source.isEmpty ? '来源未知' : item.source, style: metaStyle),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.schedule, size: 13, color: cs.onSurfaceVariant),
                    const SizedBox(width: 3),
                    Text(item.publishedAt ?? '时间未知', style: metaStyle),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopicCard(BuildContext context, TopicFocusGroup group) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final empty = group.items.isEmpty;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(Icons.push_pin_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    group.topic,
                    style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: empty ? cs.surfaceContainerHighest : cs.primaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${group.items.length} 条',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: empty ? cs.onSurfaceVariant : cs.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            if (empty)
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 10),
                child: Text(
                  '暂未检索到该主题的相关结果',
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                ),
              )
            else
              for (var i = 0; i < group.items.length; i++) ...[
                if (i > 0) Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.5)),
                _buildTopicItem(context, group.items[i]),
              ],
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (state.isGeneratingBriefing) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
            const SizedBox(height: 12),
            Text('正在生成今日简报，稍等片刻…', style: TextStyle(color: cs.onSurfaceVariant)),
          ],
        ),
      );
    }
    return const Center(child: Text('暂无简报，请点击右上角「AI刷新」生成'));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: AnimatedBuilder(
          animation: state,
          builder: (_, _) => Text('每日简报 · ${state.region.label}', overflow: TextOverflow.ellipsis),
        ),
        actions: [
IconButton(tooltip:'天气',icon:const Icon(Icons.wb_sunny_outlined,size:21),onPressed:()=>showHomeWeatherSheet(context,state)),
          IconButton(
            tooltip: '自定义抓取主题',
            icon: const Icon(Icons.tune),
            onPressed: () => _editCustomTopics(context),
          ),
          AnimatedBuilder(
            animation: state,
            builder: (_, _) => TextButton.icon(
              onPressed: !state.isConfigured || state.isGeneratingBriefing
                  ? null
                  : () async {
                      try {
                        await state.generateBriefingForCurrentRegion();
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('刷新失败：$e')));
                        }
                      }
                    },
              icon: const Icon(Icons.auto_awesome, size: 18),
              label: Text(state.isGeneratingBriefing ? '审查生成中…' : 'AI刷新'),
            ),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          final briefing = state.briefing;
          if (briefing == null) {
            return _buildEmptyState(context);
          }
          final hotNews = extractHotNews(briefing);
          final focusGroups = buildFocusGroups(briefing, state.customBriefingTopics);
          final aiDeals = <Map<String, dynamic>>[
            if (briefing['ai_deals'] is List)
              for (final e in briefing['ai_deals'] as List)
                if (e is Map) Map<String, dynamic>.from(e),
          ];
          final briefDate = (briefing['brief_date'] ?? '').toString();
          final weatherTip = (briefing['weather_tip'] ?? '').toString().trim();
          final hasCustomFocus = focusGroups.isNotEmpty;

          return ListView(
            padding: const EdgeInsets.all(14),
            children: [
              Card(
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.interests_outlined, color: cs.primary),
                  title: Text('简报定制（每次 ${state.briefingNewsCount} 条）'),
                  subtitle: Text(
                    state.customBriefingTopics.isEmpty
                        ? '多品类均衡抓取${state.customBriefingUrls.isNotEmpty ? ' · 已添 ${state.customBriefingUrls.length} 个自选源' : ''}'
                        : '${state.customBriefingTopics.join(' · ')}${state.customBriefingUrls.isNotEmpty ? ' · +${state.customBriefingUrls.length} 个自选源' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: TextButton(
                    onPressed: () => _editCustomTopics(context),
                    child: const Text('设置'),
                  ),
                ),
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.wb_sunny_outlined, color: cs.primary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              briefDate.isEmpty ? '今日天气' : '今日天气（$briefDate）',
                              style: textTheme.titleMedium,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        weatherTip.isEmpty ? '天气信息待核实，可点击右上角「AI刷新」重新获取。' : weatherTip,
                        style: TextStyle(height: 1.45, color: weatherTip.isEmpty ? cs.onSurfaceVariant : cs.onSurface),
                      ),
                      const SizedBox(height: 12),
                      // 结构化油价视图（与首页同一个组件，内嵌样式；详情页额外展示 98号等其他品种）。
                      OilPriceCard(state: state, embedded: true, showExtraGrades: true),
                    ],
                  ),
                ),
              ),
              if (hasCustomFocus) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
                  child: Row(
                    children: [
                      Icon(Icons.track_changes_outlined, size: 19, color: cs.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '我的关注',
                          style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                        ),
                      ),
                      Text(
                        '按主题独立检索 · 优先展示',
                        style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                for (final group in focusGroups) _buildTopicCard(context, group),
              ],
              if (hotNews.isNotEmpty || hasCustomFocus)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.local_fire_department_outlined, color: cs.primary),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '综合热点',
                                style: textTheme.titleMedium,
                              ),
                            ),
                            Text(
                              'AI 审查去水',
                              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                        if (hotNews.isEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8, bottom: 8),
                            child: Text(
                              '暂无综合热点，可下拉刷新简报后再试。',
                              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                            ),
                          )
                        else
                          ...hotNews.map(
                            (n) => ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(n['title']?.toString() ?? ''),
                              subtitle: Text(n['summary']?.toString() ?? ''),
                              trailing: n['tag'] != null
                                  ? Chip(
                                      label: Text(n['tag'].toString(), style: const TextStyle(fontSize: 11)),
                                      visualDensity: VisualDensity.compact,
                                    )
                                  : null,
                              onTap: () => _openUrl(context, n['url']?.toString()),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              if (state.showAiDeals && aiDeals.isNotEmpty)
                Card(
                  margin: const EdgeInsets.only(bottom: 12),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.auto_awesome_outlined, color: cs.primary),
                            const SizedBox(width: 8),
                            Text('AI 动态与羊毛', style: textTheme.titleMedium),
                          ],
                        ),
                        const SizedBox(height: 6),
                        ...aiDeals.map(
                          (a) => ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(a['title']?.toString() ?? ''),
                            subtitle: Text(a['summary']?.toString() ?? ''),
                            onTap: () => _openUrl(context, a['url']?.toString()),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
