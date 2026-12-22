/// §10.2 S5 / §10.3 来源卡、核实状态与「如何核实」指引的纯逻辑。
///
/// 防御式解析服务端 `done.sources` / `done.citations` 与 `verification_guidance`：
/// 旧格式（仅 index/title/url/source/published_at）照常展示；单条非法数据跳过，
/// 绝不让一个来源的异常阻断回答渲染。
library;

import 'ai_modes.dart' show aiChatIsPureMode;

/// 核实状态：verified / unverified / estimated / stale / unknown。
class AiSourceCard {
  const AiSourceCard({
    required this.index,
    required this.title,
    this.url = '',
    this.source = '',
    this.domain = '',
    this.publishedAt,
    this.category = 'general',
    this.verificationStatus = 'unverified',
    this.verificationNote = '',
    this.crossVerified = false,
    this.corroboratingIndices = const <int>[],
    this.conflictIndices = const <int>[],
    this.provider,
    this.summaryOnly = false,
    this.snippet = '',
  });

  final int index;
  final String title;
  final String url;
  final String source;
  final String domain;
  final String? publishedAt;
  final String category;
  final String verificationStatus;
  final String verificationNote;
  final bool crossVerified;
  final List<int> corroboratingIndices;
  final List<int> conflictIndices;
  final String? provider;
  final bool summaryOnly;
  final String snippet;

  bool get hasLink => url.trim().isNotEmpty;
  String get verificationLabel => aiSourceVerificationLabel(verificationStatus);
  String get categoryLabel => aiSourceCategoryLabel(category);
  bool get isReliable => verificationStatus == 'verified' || crossVerified;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'index': index,
    'title': title,
    'url': url,
    'source': source,
    'domain': domain,
    if (publishedAt != null) 'published_at': publishedAt,
    'category': category,
    'verification_status': verificationStatus,
    'verification_note': verificationNote,
    'cross_verified': crossVerified,
    'corroborating_indices': corroboratingIndices,
    if (conflictIndices.isNotEmpty) 'conflicting_indices': conflictIndices,
    if (provider != null) 'provider': provider,
    if (summaryOnly) 'summary_only': true,
    if (snippet.isNotEmpty) 'snippet': snippet,
  };
}

String aiSourceCategoryLabel(String? category) {
  switch ((category ?? '').trim().toLowerCase()) {
    case 'official':
      return '官方';
    case 'policy':
      return '政策';
    case 'legal':
      return '法律';
    case 'medical':
      return '医疗';
    case 'finance':
      return '财经';
    case 'weather':
      return '天气';
    case 'academic':
      return '学术';
    case 'news':
      return '新闻';
    case 'tech':
      return '科技';
    case 'general':
    default:
      return '综合';
  }
}

String aiSourceVerificationLabel(String? status) {
  switch ((status ?? '').trim().toLowerCase()) {
    case 'verified':
      return '已验证';
    case 'estimated':
      return '估算';
    case 'stale':
    case 'expired':
      return '已过期';
    case 'unverified':
    default:
      return '未核实';
  }
}

String aiSourceNormalizeVerification(dynamic raw) {
  if (raw is bool) return raw ? 'verified' : 'unverified';
  final v = (raw ?? '').toString().trim().toLowerCase();
  switch (v) {
    case 'verified':
    case '已核实':
    case '已验证':
    case 'true':
      return 'verified';
    case 'estimated':
    case 'estimate':
    case '估算':
      return 'estimated';
    case 'stale':
    case 'expired':
    case 'outdated':
    case '已过期':
      return 'stale';
    case 'unverified':
    case '未核实':
    case 'false':
    default:
      return 'unverified';
  }
}

const List<String> _knownCategories = <String>[
  'official',
  'policy',
  'legal',
  'medical',
  'finance',
  'weather',
  'academic',
  'news',
  'tech',
  'general',
];

String _normCategory(dynamic raw) {
  final v = (raw ?? '').toString().trim().toLowerCase();
  if (_knownCategories.contains(v)) return v;
  switch (v) {
    case '官方':
      return 'official';
    case '政策':
      return 'policy';
    case '法律':
      return 'legal';
    case '医疗':
    case '健康':
      return 'medical';
    case '财经':
    case '金融':
      return 'finance';
    case '天气':
      return 'weather';
    case '学术':
      return 'academic';
    case '新闻':
      return 'news';
    case '科技':
      return 'tech';
    default:
      return 'general';
  }
}

String _hostOf(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return '';
  return uri.host.replaceFirst(RegExp(r'^www\.'), '').toLowerCase();
}

List<int> _intList(dynamic raw) {
  final out = <int>[];
  if (raw is List) {
    for (final e in raw) {
      int? n;
      if (e is num) {
        n = e.toInt();
      } else if (e is String) {
        n = int.tryParse(e.trim());
      } else if (e is Map) {
        n = int.tryParse((e['index'] ?? e['id'] ?? '').toString());
      }
      if (n != null && !out.contains(n)) out.add(n);
    }
  } else if (raw is num) {
    out.add(raw.toInt());
  } else if (raw is String) {
    for (final p in raw.split(RegExp(r'[,，\s]+'))) {
      final n = int.tryParse(p);
      if (n != null && !out.contains(n)) out.add(n);
    }
  }
  return out;
}

bool _truthy(dynamic v) {
  if (v == true) return true;
  if (v is num) return v != 0;
  final s = (v ?? '').toString().trim().toLowerCase();
  return s == 'true' || s == '1' || s == 'yes';
}

AiSourceCard? _cardFromMap(Map raw, int fallbackIndex) {
  final m = raw.map((k, v) => MapEntry(k.toString(), v));
  final title = (m['title'] ?? m['name'] ?? m['heading'] ?? '').toString().trim();
  final url = (m['url'] ?? m['link'] ?? m['href'] ?? '').toString().trim();
  if (title.isEmpty && url.isEmpty) return null;
  final n = m['index'] is num
      ? (m['index'] as num).toInt()
      : int.tryParse((m['index'] ?? m['ref'] ?? m['number'] ?? '').toString());
  final index = (n != null && n > 0) ? n : fallbackIndex;
  final source = (m['source'] ?? m['site'] ?? m['provider'] ?? '').toString().trim();
  final rawStatus = m['verification_status'] ??
      m['verify_status'] ??
      m['verification'] ??
      m['verified'];
  final status = rawStatus == null || rawStatus.toString().trim().isEmpty
      ? 'unverified'
      : aiSourceNormalizeVerification(rawStatus);
  final published = m['published_at'] ?? m['publishedAt'] ?? m['published'] ?? m['date'];
  final pub = published == null || published.toString().trim().isEmpty
      ? null
      : published.toString().trim();
  final domainRaw = (m['domain'] ?? '').toString().trim();
  final categoryRaw = m['category'] ?? m['source_category'] ?? m['type'];
  return AiSourceCard(
    index: index,
    title: title.isEmpty ? url : title,
    url: url,
    source: source,
    domain: domainRaw.isNotEmpty ? domainRaw : _hostOf(url),
    publishedAt: pub,
    category: _normCategory(categoryRaw),
    verificationStatus: status,
    verificationNote: (m['verification_note'] ?? m['verify_note'] ?? '')
        .toString()
        .trim(),
    crossVerified: _truthy(m['cross_verified'] ?? m['crossVerified']),
    corroboratingIndices: _intList(
      m['corroborating_indices'] ?? m['corroborating'] ?? m['agrees_with'],
    ),
    conflictIndices: _intList(
      m['conflicting_indices'] ?? m['conflicts'] ?? m['conflict_with'],
    ),
    provider: m['provider']?.toString(),
    summaryOnly: _truthy(m['summary_only'] ?? m['summaryOnly']),
    snippet: (m['snippet'] ?? m['summary'] ?? '').toString(),
  );
}

/// 解析来源卡列表；兼容 `sources`（对象数组）与 `citations`（编号/字符串/对象数组）。
List<AiSourceCard> aiParseSourceCards(dynamic rawSources, {dynamic rawCitations}) {
  final out = <AiSourceCard>[];
  final seenIndex = <int>{};
  var autoIndex = 1;

  void addCard(AiSourceCard card) {
    if (seenIndex.contains(card.index)) {
      // 同编号已存在：仅在原条目缺链接时补齐。
      final pos = out.indexWhere((c) => c.index == card.index);
      if (pos >= 0 && !out[pos].hasLink && card.hasLink) {
        out[pos] = card;
      }
      return;
    }
    seenIndex.add(card.index);
    out.add(card);
    if (card.index >= autoIndex) autoIndex = card.index + 1;
  }

  void consume(dynamic raw) {
    if (raw is List) {
      for (final e in raw) {
        try {
          if (e is Map) {
            final card = _cardFromMap(e, autoIndex);
            if (card != null) addCard(card);
          } else if (e is String) {
            final text = e.trim();
            if (text.isEmpty) continue;
            final isUrl = text.startsWith('http://') || text.startsWith('https://');
            addCard(
              AiSourceCard(
                index: autoIndex,
                title: isUrl ? _hostOf(text) : text,
                url: isUrl ? text : '',
                domain: isUrl ? _hostOf(text) : '',
              ),
            );
          }
        } catch (_) {
          // 单个来源解析失败不影响其余来源与回答渲染。
        }
      }
    } else if (raw is Map) {
      // 某些服务端返回 {1: {...}, 2: {...}} 或 {sources: [...]}。
      final nested = raw['sources'] ?? raw['items'];
      if (nested is List) {
        consume(nested);
      } else {
        for (final entry in raw.entries) {
          final v = entry.value;
          if (v is Map) {
            final card = _cardFromMap({...v, 'index': v['index'] ?? entry.key}, autoIndex);
            if (card != null) addCard(card);
          }
        }
      }
    }
  }

  try {
    consume(rawSources);
  } catch (_) {}
  try {
    consume(rawCitations);
  } catch (_) {}
  out.sort((a, b) => a.index.compareTo(b.index));
  return out;
}

/// 来源日期展示：纯日期原样；ISO 时间转北京时间日期，避免跨时区显示成前一天。
String aiSourceDateText(String? raw, {bool withPrefix = true}) {
  final t = (raw ?? '').trim();
  if (t.isEmpty) return '';
  String out;
  if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(t)) {
    out = t;
  } else {
    final dt = DateTime.tryParse(t);
    if (dt == null) {
      out = t.length > 10 ? t.substring(0, 10) : t;
    } else {
      final bj = dt.toUtc().add(const Duration(hours: 8));
      out =
          '${bj.year.toString().padLeft(4, '0')}-${bj.month.toString().padLeft(2, '0')}-${bj.day.toString().padLeft(2, '0')}';
    }
  }
  return withPrefix ? ' · $out' : out;
}

/// 多源交叉验证/冲突提示（仅在服务端给出对应元数据时返回非空）。
List<String> aiSourceCrossNotes(List<AiSourceCard> cards) {
  final notes = <String>[];
  for (final c in cards) {
    if (c.crossVerified && c.corroboratingIndices.isNotEmpty) {
      final others = c.corroboratingIndices.map((i) => '[$i]').join('');
      notes.add('交叉验证：来源 [${c.index}] 与 $others 相互印证');
    }
  }
  for (final c in cards) {
    if (c.conflictIndices.isNotEmpty) {
      final others = c.conflictIndices.map((i) => '[$i]').join('、');
      notes.add('来源说法不一致：来源 [${c.index}] 与 $others 结论存在差异，请对照原文判断');
    }
  }
  return notes;
}

/// 服务端返回的「如何核实」指引（或空）。
class AiVerificationGuidance {
  const AiVerificationGuidance({
    this.domains = const <String>[],
    this.missingReliableEvidence = false,
    this.steps = const <String>[],
    this.note = '',
    this.fromServer = false,
  });

  final List<String> domains;
  final bool missingReliableEvidence;
  final List<String> steps;
  final String note;
  final bool fromServer;

  bool get isEmpty => steps.isEmpty && note.trim().isEmpty;
}

/// 解析服务端 `verification_guidance`（Map/List/String 变体）。
AiVerificationGuidance? aiParseVerificationGuidance(dynamic raw) {
  if (raw == null) return null;
  if (raw is String) {
    final t = raw.trim();
    if (t.isEmpty) return null;
    return AiVerificationGuidance(steps: <String>[t], fromServer: true);
  }
  if (raw is List) {
    final steps = raw
        .map((e) => e is Map ? (e['text'] ?? e['message'] ?? '').toString() : e.toString())
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (steps.isEmpty) return null;
    return AiVerificationGuidance(steps: steps, fromServer: true);
  }
  if (raw is Map) {
    final m = raw.map((k, v) => MapEntry(k.toString(), v));
    final rawSteps = m['how_to_verify'] ?? m['steps'] ?? m['guidance'];
    final steps = <String>[];
    if (rawSteps is List) {
      for (final e in rawSteps) {
        final t = (e is Map ? (e['text'] ?? e['message'] ?? '') : e).toString().trim();
        if (t.isNotEmpty) steps.add(t);
      }
    } else if (rawSteps is String && rawSteps.trim().isNotEmpty) {
      steps.add(rawSteps.trim());
    }
    final rawDomains = m['categories'] ?? m['domains'];
    final domains = <String>[];
    if (rawDomains is List) {
      for (final e in rawDomains) {
        final t = e.toString().trim();
        if (t.isNotEmpty) domains.add(t);
      }
    }
    final missing = _truthy(m['missing_reliable_evidence'] ?? m['missing_evidence']);
    final note = (m['note'] ?? m['message'] ?? '').toString().trim();
    if (steps.isEmpty && note.isEmpty && domains.isEmpty) return null;
    return AiVerificationGuidance(
      domains: domains,
      missingReliableEvidence: missing,
      steps: steps,
      note: note,
      fromServer: true,
    );
  }
  return null;
}

// ---- 敏感领域确定性兜底（与服务器判定口径一致） ----

final RegExp _financeRe = RegExp(
  r'(股票|基金|证券|投资|理财|贷款|利率|汇率|股市|牛市|熊市|比特币|加密货币|房价|收益|期货|债券|财报|财经|油价|金融)',
);
final RegExp _medicalRe = RegExp(
  r'(医院|医生|药品|用药|药物|症状|治疗|诊断|疾病|疫苗|体检|血压|血糖|患者|临床|卫健委|医保)',
);
final RegExp _legalRe = RegExp(
  r'(法律|律师|法院|诉讼|仲裁|合同|侵权|违法|刑法|民法|继承|离婚|劳动法|判决)',
);
final RegExp _policyRe = RegExp(
  r'(政策|法规|条例|办法|通知|公告|意见|规定|社保|公积金|落户|补贴|个税|监管)',
);

const Map<String, String> kAiDomainGuidance = <String, String>{
  'finance':
      '涉及资金/投资：请以银行、交易所、监管机构（如央行、证监会、金融监管总局）官方渠道或产品官方公告为准，必要时咨询持牌专业人士；不要仅依据搜索摘要做出交易或转账决定。',
  'medical':
      '涉及健康/用药：请咨询医生或药师，以正规医疗机构、药品说明书及国家药监局/卫健委等官方信息为准；不要据此自行诊断、停药或用药。',
  'legal':
      '涉及法律：请以现行法律法规原文、司法机关或执业律师意见为准，并注意适用地区与生效时间；不要仅依据搜索摘要作出法律决定。',
  'policy':
      '涉及政策法规：请以政府/主管部门官方网站发布的最新原文为准，核对发布日期、适用地区与生效时间。',
};

const Map<String, String> aiSensitiveDomainLabels = <String, String>{
  'finance': '资金/投资',
  'medical': '健康/用药',
  'legal': '法律',
  'policy': '政策法规',
};

/// 识别问题是否属于需要严格核实的敏感领域（可同时命中多个）。
List<String> aiDetectSensitiveDomains(String query) {
  final text = query;
  if (text.trim().isEmpty) return const <String>[];
  final out = <String>[];
  if (_financeRe.hasMatch(text) ||
      (RegExp(r'(汇|钱|税|工资|社保|公积金|报销)').hasMatch(text) &&
          RegExp(r'(怎么|多少|政策|比例|缴|贷)').hasMatch(text))) {
    out.add('finance');
  }
  if (_medicalRe.hasMatch(text) ||
      RegExp(r'(吃什么药|副作用|剂量|发烧|疼|怀孕)').hasMatch(text)) {
    out.add('medical');
  }
  if (_legalRe.hasMatch(text)) out.add('legal');
  if (_policyRe.hasMatch(text)) out.add('policy');
  return out;
}

/// 综合服务端指引与客户端确定性兜底，决定是否展示「如何核实」提示框。
///
/// - 服务端明确给出缺失可靠证据（missing_reliable_evidence=true）或给出核实步骤 → 使用服务端内容；
/// - 服务端明确表示已有可靠来源且无步骤 → 不展示指引框；
/// - 旧服务端无该字段 → 客户端按敏感领域 + 来源可靠性确定性判断。
AiVerificationGuidance? aiResolveVerificationGuidance({
  required String query,
  required List<AiSourceCard> cards,
  dynamic serverGuidance,
}) {
  final server = aiParseVerificationGuidance(serverGuidance);
  if (server != null) {
    if (server.missingReliableEvidence || server.steps.isNotEmpty) return server;
    return null;
  }
  final domains = aiDetectSensitiveDomains(query);
  if (domains.isEmpty) return null;
  final reliable = cards.any((c) => c.isReliable);
  if (reliable) return null;
  final steps = <String>[];
  for (final d in domains) {
    final g = kAiDomainGuidance[d];
    if (g != null) steps.add(g);
  }
  if (steps.isEmpty) return null;
  return AiVerificationGuidance(
    domains: domains,
    missingReliableEvidence: true,
    steps: steps,
    note: '本轮缺少可核实的权威来源，以下为通用核实建议，请以官方原文为准',
    fromServer: false,
  );
}

/// 纯模型/直答场景的输入端说明（远端模型仍会收到用户输入）。
String aiInputDisclosureNotice(String? mode) {
  if (aiChatIsPureMode(mode)) {
    return '纯模型模式不联网、不读取个人数据、不调用工具，但你的输入仍会发送给远端模型。';
  }
  return '';
}
