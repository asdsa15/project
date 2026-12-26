/// §10.3 AI 五种模式、三档约束、上下文档位与回合元数据的纯逻辑工具。
///
/// 服务端契约（`/api/ai/chat` 请求与 `meta`/`done` 事件）以追加字段形式提供，
/// 这里的解析全部防御式处理：字段缺失、类型不同（字符串/数字/布尔/Map 变体）
/// 或旧服务端完全不返回时都回退到旧行为，不抛异常。
library;

// ---- 模式常量 ----
const String kAiChatModeAuto = 'auto';
const String kAiChatModeQuick = 'quick';
const String kAiChatModeDirect = 'direct';
const String kAiChatModePure = 'pure';
const String kAiChatModeAgent = 'agent';
const String kAiChatModeWeb = 'web';
const String kAiChatModeResearch = 'research';

/// 主选择器提供的五种模式（纯模型对外发送兼容值 direct，服务端与 pure 等价）。
const List<String> kAiChatPrimaryModes = <String>[
  kAiChatModeAuto,
  kAiChatModeQuick,
  kAiChatModeAgent,
  kAiChatModeResearch,
  kAiChatModeDirect,
];

/// §5.1 简化双模式（智能 / 纯聊天）：隐藏温度、轮数和预算档位，保持旧请求值兼容。
const List<String> kAiChatSimpleModes = <String>[
  kAiChatModeAuto,
  kAiChatModeDirect,
];

/// §5.1 业务页进入纯聊天时的上下文舍弃提示文案。
const String kAiPureModeContextDiscardedNotice =
    '已切换为纯聊天模式：已舍弃当前页面上下文，不读取账单、待办、库存、画像与记忆，且不会生成记忆候选。当前输入仍会发往远端模型。';

// ---- 约束常量 ----
const String kAiChatConstraintLoose = 'loose';
const String kAiChatConstraintStandard = 'standard';
const String kAiChatConstraintStrict = 'strict';
const String kAiChatDefaultConstraint = kAiChatConstraintStandard;
const List<String> kAiChatConstraintLevels = <String>[
  kAiChatConstraintLoose,
  kAiChatConstraintStandard,
  kAiChatConstraintStrict,
];

// ---- 偏好键 ----
const String kAiChatConstraintPrefsKey = 'ai_chat_constraint_level';
const String kAiChatContextTierPrefsKey = 'ai_chat_context_tier';

// ---- 上下文档位 ----

/// 与服务端 `CONTEXT_TIERS` 对齐的档位规格。
class AiContextTierSpec {
  const AiContextTierSpec({
    required this.id,
    required this.label,
    required this.rounds,
    required this.requiredContext,
    required this.note,
  });

  /// short / medium / long / max
  final String id;
  final String label;

  /// 兼容旧 `history_rounds`：选择档位时同时下发的轮数。
  final int rounds;

  /// 该档位所需的最小模型上下文（tokens）。
  final int requiredContext;
  final String note;
}

const List<AiContextTierSpec> kAiChatContextTiers = <AiContextTierSpec>[
  AiContextTierSpec(
    id: 'short',
    label: '短',
    rounds: 5,
    requiredContext: 0,
    note: '最近约 4 轮，适合快速追问',
  ),
  AiContextTierSpec(
    id: 'medium',
    label: '中',
    rounds: 10,
    requiredContext: 8000,
    note: '默认预算规模（约 8 轮）',
  ),
  AiContextTierSpec(
    id: 'long',
    label: '长',
    rounds: 20,
    requiredContext: 32000,
    note: '较长对话历史，需模型支持 32K 以上上下文',
  ),
  AiContextTierSpec(
    id: 'max',
    label: '1M 全量',
    rounds: 50,
    requiredContext: 128000,
    note: '长文档/超长对话；需模型支持 128K 以上上下文，须主动选择',
  ),
];

AiContextTierSpec? aiChatContextTierSpec(String? id) {
  final key = aiChatNormalizeContextTier(id);
  if (key == null) return null;
  for (final s in kAiChatContextTiers) {
    if (s.id == key) return s;
  }
  return null;
}

/// 规范化上下文档位；`1m`/`1m_full`/`full` 均为 `max` 的别名；空/非法返回 null。
String? aiChatNormalizeContextTier(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  if (v.isEmpty) return null;
  if (v == '1m' || v == '1m_full' || v == 'full' || v == 'max') return 'max';
  if (v == 'short' || v == 'medium' || v == 'long') return v;
  return null;
}

/// 读取模型 Profile 的上下文上限（tokens）；字段缺失/非法返回 null（未知）。
int? aiChatModelMaxContext(Map<String, dynamic>? profile) {
  if (profile == null) return null;
  int? pick(dynamic v) {
    if (v is num) return v > 0 ? v.toInt() : null;
    if (v is String) {
      final n = int.tryParse(v.replaceAll(RegExp(r'[^0-9]'), ''));
      return (n != null && n > 0) ? n : null;
    }
    return null;
  }

  final caps = profile['capabilities'];
  if (caps is Map) {
    for (final k in const ['max_context', 'context_window', 'maxContext', 'context_length']) {
      final n = pick(caps[k]);
      if (n != null) return n;
    }
  }
  for (final k in const ['max_context', 'context_window', 'maxContext', 'context_length']) {
    final n = pick(profile[k]);
    if (n != null) return n;
  }
  return null;
}

/// 模型上限是否支持该档位；上限未知（null/<=0）时按可尝试处理，由服务端最终裁决。
bool aiChatContextTierSupported(String? tier, int? maxContext) {
  final spec = aiChatContextTierSpec(tier);
  if (spec == null) return true;
  if (maxContext == null || maxContext <= 0) return true;
  return maxContext >= spec.requiredContext;
}

String aiFormatContextTokens(num? n) {
  if (n == null || n <= 0) return '未知';
  final v = n.toDouble();
  if (v >= 1000000) {
    final m = v / 1000000;
    return '${m == m.roundToDouble() ? m.toStringAsFixed(0) : m.toStringAsFixed(1)}M';
  }
  if (v >= 1000) {
    final k = v / 1000;
    return '${k == k.roundToDouble() ? k.toStringAsFixed(0) : k.toStringAsFixed(1)}K';
  }
  return v.round().toString();
}

/// 不支持档位的友好提示（含上限与替代建议）。
String aiChatContextTierUnsupportedHint(String? tier, int? maxContext) {
  final spec = aiChatContextTierSpec(tier);
  final label = spec?.label ?? (tier ?? '');
  final limit = maxContext != null && maxContext > 0
      ? aiFormatContextTokens(maxContext)
      : '未知';
  return '该模型上限 $limit，不支持 $label 档；可选择较短档或分段摘要';
}

// ---- 模式 ----

/// 规范化模式字符串；旧值 direct / agent / web 保留，未知/缺失回退 agent（旧默认）。
String aiChatNormalizeMode(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  switch (v) {
    case kAiChatModeAuto:
    case 'chat':
      return kAiChatModeAuto;
    case kAiChatModeQuick:
    case 'fast':
    case 'fast_answer':
      return kAiChatModeQuick;
    case kAiChatModeDirect:
      return kAiChatModeDirect;
    case kAiChatModePure:
    case 'pure_model':
      return kAiChatModePure;
    case kAiChatModeAgent:
      return kAiChatModeAgent;
    case kAiChatModeWeb:
      return kAiChatModeWeb;
    case kAiChatModeResearch:
    case 'deep':
    case 'deep_research':
      return kAiChatModeResearch;
    default:
      return kAiChatModeAgent;
  }
}

/// 纯模型语义（direct 旧值与 pure 等价：无工具、无联网、无个人数据注入、约束强制严格）。
bool aiChatIsPureMode(String? mode) {
  final m = aiChatNormalizeMode(mode);
  return m == kAiChatModePure || m == kAiChatModeDirect;
}

String aiChatModeLabel(String? mode) {
  switch (aiChatNormalizeMode(mode)) {
    case kAiChatModeAuto:
      return '自动';
    case kAiChatModeQuick:
      return '快速回答';
    case kAiChatModeDirect:
    case kAiChatModePure:
      return '纯模型';
    case kAiChatModeAgent:
      return '管家';
    case kAiChatModeResearch:
      return '深度研究';
    case kAiChatModeWeb:
      return '联网（旧）';
    default:
      return '管家';
  }
}

String aiChatModeDescription(String? mode) {
  switch (aiChatNormalizeMode(mode)) {
    case kAiChatModeAuto:
      return '自动：按任务选择路径（生活数据/动作→管家，实时信息→深度研究，其余→快速回答）';
    case kAiChatModeQuick:
      return '快速回答：直答，不启用工具；默认不联网';
    case kAiChatModeDirect:
    case kAiChatModePure:
      return '纯模型：关闭工具、联网检索与个人数据注入；远端模型仍会收到你的输入';
    case kAiChatModeAgent:
      return '管家：按需使用已授权工具与只读查询；敏感操作仍需你确认';
    case kAiChatModeResearch:
      return '深度研究：强制联网检索，展示检索进度与来源，不启用写操作工具';
    case kAiChatModeWeb:
      return '联网（旧别名）：沿用旧 web 模式，强制联网 + 工具';
    default:
      return '';
  }
}

/// 本轮实际联网开关（纯模型强制关；深度研究/旧联网强制开；快速默认关；其余沿用偏好）。
bool aiChatEffectiveWebSearch(String? mode, bool pref) {
  final m = aiChatNormalizeMode(mode);
  if (aiChatIsPureMode(m)) return false;
  if (m == kAiChatModeResearch || m == kAiChatModeWeb) return true;
  if (m == kAiChatModeQuick) return false;
  return pref;
}

/// 本轮实际个人数据开关（纯模型强制关；快速默认不注入；其余沿用偏好）。
bool aiChatEffectivePersonalData(String? mode, bool pref) {
  final m = aiChatNormalizeMode(mode);
  if (aiChatIsPureMode(m)) return false;
  if (m == kAiChatModeQuick) return false;
  return pref;
}

/// 模式用途的一句话说明（去掉「模式名：」前缀，供模式弹层逐条展示）。
String aiChatModePurpose(String? mode) {
  final d = aiChatModeDescription(mode);
  final i = d.indexOf('：');
  return i >= 0 ? d.substring(i + 1) : d;
}

/// 标题副行：按实际生效规则说明本轮联网 / 个人数据 / 约束，避免只展示偏好开关。
///
/// - 纯模型：明确「不联网 · 不上传个人数据 · 仍发送到远端模型」；
/// - 深度研究：强制联网（不管偏好是否关闭）；
/// - 快速回答：默认不联网、不注入个人数据；
/// - 自动 / 管家：按偏好生效。
String aiChatModeStatusText(
  String? mode, {
  bool webSearchPref = true,
  bool personalDataPref = true,
  String? constraint,
}) {
  final m = aiChatNormalizeMode(mode);
  final web = aiChatEffectiveWebSearch(m, webSearchPref);
  final personal = aiChatEffectivePersonalData(m, personalDataPref);
  final parts = <String>[];
  if (aiChatIsPureMode(m)) {
    parts.add('不联网');
    parts.add('不上传个人数据');
    parts.add('仍发送到远端模型');
  } else if (m == kAiChatModeResearch) {
    parts.add('强制联网');
    parts.add(personal ? '含个人数据' : '不含个人数据');
  } else if (m == kAiChatModeQuick) {
    parts.add('不联网');
    parts.add('不含个人数据');
  } else {
    parts.add(web ? '联网' : '不联网');
    parts.add(personal ? '含个人数据' : '不含个人数据');
  }
  parts.add('${aiChatConstraintLabel(aiChatEffectiveConstraint(m, constraint))}约束');
  return parts.join(' · ');
}

// ---- 三档约束 ----

String aiChatNormalizeConstraint(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  if (v == kAiChatConstraintLoose || v == '宽松') return kAiChatConstraintLoose;
  if (v == kAiChatConstraintStrict || v == '严格') return kAiChatConstraintStrict;
  return kAiChatConstraintStandard;
}

/// 本轮实际约束：纯模型/直答强制 strict；其余按用户选择（默认标准）。
String aiChatEffectiveConstraint(String? mode, String? selected) {
  if (aiChatIsPureMode(mode)) return kAiChatConstraintStrict;
  return aiChatNormalizeConstraint(selected);
}

bool aiChatConstraintLockedByMode(String? mode) => aiChatIsPureMode(mode);

String aiChatConstraintLabel(String? level) {
  switch (aiChatNormalizeConstraint(level)) {
    case kAiChatConstraintLoose:
      return '宽松';
    case kAiChatConstraintStrict:
      return '严格';
    default:
      return '标准';
  }
}

String aiChatConstraintDescription(String? level) {
  switch (aiChatNormalizeConstraint(level)) {
    case kAiChatConstraintLoose:
      return '自然展开、可举例；引用外部事实标 [n]';
    case kAiChatConstraintStrict:
      return '只陈述有依据内容；外部事实须标 [n]，无法核实写明「未核实」；不主动生成写操作提案';
    default:
      return '简洁、结论先行；外部事实标 [n]，非联网知识提示核实';
  }
}

/// 约束说明（所有档位共用）：只收紧表达/引用/工具，不扩大权限、不取消确认。
const String kAiChatConstraintSafetyNote = '档位只影响表达、引用与工具范围，不扩大数据权限，也不取消敏感操作确认';

// ---- 回合元数据（meta / done 追加字段） ----

bool? _aiBoolOf(dynamic v) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s.isEmpty) return null;
    if (const ['true', '1', 'yes', 'y', 'on', '是'].contains(s)) return true;
    if (const ['false', '0', 'no', 'n', 'off', '否'].contains(s)) return false;
  }
  return null;
}

int? _aiIntOf(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

List<String> _aiToolsOf(dynamic raw) {
  final out = <String>[];
  void add(dynamic e) {
    if (e == null) return;
    if (e is Map) {
      final n = (e['name'] ?? e['tool'] ?? e['id'] ?? '').toString().trim();
      if (n.isNotEmpty && !out.contains(n)) out.add(n);
      return;
    }
    final s = e.toString().trim();
    if (s.isNotEmpty && !out.contains(s)) out.add(s);
  }

  if (raw is List) {
    for (final e in raw) {
      add(e);
    }
  } else if (raw is String) {
    for (final part in raw.split(RegExp(r'[,，;；\s]+'))) {
      add(part);
    }
  } else if (raw is Map) {
    final names = raw['names'] ?? raw['tools'] ?? raw['used'];
    if (names is List) {
      for (final e in names) {
        add(e);
      }
    }
  } else if (raw != null) {
    add(raw);
  }
  return out;
}

/// 从 meta / done 事件中提取 §10.3 元数据补丁（只包含存在的字段，用于合并到消息）。
Map<String, dynamic> aiTurnMetaPatch(dynamic event) {
  if (event is! Map) return <String, dynamic>{};
  final out = <String, dynamic>{};
  dynamic pick(List<String> keys) {
    for (final k in keys) {
      if (event.containsKey(k) && event[k] != null) return event[k];
    }
    return null;
  }

  final mode = pick(['mode', 'mode_requested', 'requested_mode']);
  if (mode != null && mode.toString().trim().isNotEmpty) {
    out['mode'] = mode.toString().trim();
  }
  final resolved = pick(['resolved_mode', 'mode_used', 'resolved']);
  if (resolved != null && resolved.toString().trim().isNotEmpty) {
    out['resolved_mode'] = resolved.toString().trim();
  }
  final reason = pick(['mode_reason', 'reason']);
  if (reason != null && reason.toString().trim().isNotEmpty) {
    out['mode_reason'] = reason.toString().trim();
  }
  final constraint = pick(['constraint_level', 'constraint']);
  if (constraint != null && constraint.toString().trim().isNotEmpty) {
    out['constraint_level'] = aiChatNormalizeConstraint(constraint.toString());
  }
  final forced = _aiBoolOf(pick(['constraint_forced', 'constraint_locked']));
  if (forced != null) out['constraint_forced'] = forced;
  final toolsRaw = pick(['tools_used', 'tools', 'used_tools']);
  if (toolsRaw != null) out['tools_used'] = _aiToolsOf(toolsRaw);
  final web = _aiBoolOf(pick(['web_used', 'web_search_used', 'used_web', 'web_search']));
  if (web != null) out['web_used'] = web;
  final personal = _aiBoolOf(pick([
    'personal_data_used',
    'used_personal_data',
    'personal_data',
  ]));
  if (personal != null) out['personal_data_used'] = personal;
  final pure = _aiBoolOf(pick(['pure_model', 'pure']));
  if (pure != null) out['pure_model'] = pure;
  final research = _aiBoolOf(pick(['research', 'is_research']));
  if (research != null) out['research'] = research;
  final receives = _aiBoolOf(pick(['model_receives_input', 'llm_input_disclosure']));
  if (receives != null) out['model_receives_input'] = receives;
  final noEvidence = _aiBoolOf(pick(['no_evidence', 'noEvidence']));
  if (noEvidence != null) out['no_evidence'] = noEvidence;
  final stage = pick(['stage']);
  if (stage != null && stage.toString().trim().isNotEmpty) {
    out['stage'] = stage.toString().trim();
  }
  final context = pick(['context_usage', 'contextUsage', 'context']);
  final parsedUsage = aiParseContextUsage(context);
  if (parsedUsage != null) out['context_usage'] = parsedUsage.toJson();
  return out;
}

/// 展示用的回合元数据（容错读取）。
class AiTurnMeta {
  const AiTurnMeta({
    this.mode,
    this.resolvedMode,
    this.modeReason,
    this.constraintLevel,
    this.constraintForced = false,
    this.toolsUsed = const <String>[],
    this.webUsed,
    this.personalDataUsed,
    this.pureModel = false,
    this.research = false,
    this.modelReceivesInput,
    this.noEvidence,
  });

  final String? mode;
  final String? resolvedMode;
  final String? modeReason;
  final String? constraintLevel;
  final bool constraintForced;
  final List<String> toolsUsed;
  final bool? webUsed;
  final bool? personalDataUsed;
  final bool pureModel;
  final bool research;
  final bool? modelReceivesInput;
  final bool? noEvidence;

  bool get isEmpty =>
      mode == null &&
      resolvedMode == null &&
      constraintLevel == null &&
      toolsUsed.isEmpty &&
      webUsed == null &&
      personalDataUsed == null &&
      !pureModel &&
      !research &&
      modelReceivesInput == null;

  factory AiTurnMeta.fromPatch(dynamic raw) {
    if (raw is! Map) return const AiTurnMeta();
    final m = raw.map((k, v) => MapEntry(k.toString(), v));
    bool? b(String k) => _aiBoolOf(m[k]);
    String? s(String k) {
      final v = m[k];
      if (v == null) return null;
      final t = v.toString().trim();
      return t.isEmpty ? null : t;
    }

    final tools = _aiToolsOf(m['tools_used']);
    return AiTurnMeta(
      mode: s('mode'),
      resolvedMode: s('resolved_mode'),
      modeReason: s('mode_reason'),
      constraintLevel: s('constraint_level') == null
          ? null
          : aiChatNormalizeConstraint(s('constraint_level')),
      constraintForced: b('constraint_forced') == true,
      toolsUsed: tools,
      webUsed: b('web_used'),
      personalDataUsed: b('personal_data_used'),
      pureModel: b('pure_model') == true,
      research: b('research') == true,
      modelReceivesInput: b('model_receives_input'),
      noEvidence: b('no_evidence'),
    );
  }
}

/// 合并两种来源的回合元数据（如 meta 与 done），后者覆盖前者已给出的字段。
Map<String, dynamic> aiMergeTurnMeta(dynamic existing, dynamic patch) {
  final out = <String, dynamic>{};
  if (existing is Map) {
    existing.forEach((k, v) {
      out[k.toString()] = v;
    });
  }
  final p = aiTurnMetaPatch(patch);
  p.forEach((k, v) {
    if (k == 'tools_used' && out['tools_used'] is List && (v as List).isEmpty) {
      return; // 已有工具列表时不被空列表覆盖
    }
    out[k] = v;
  });
  return out;
}

/// 本轮透明度摘要（模式 / 约束 / 工具 / 联网 / 个人数据）。
String aiTurnMetaSummary(AiTurnMeta meta, {String? requestedMode}) {
  final parts = <String>[];
  final modeKey = meta.resolvedMode ?? meta.mode ?? requestedMode;
  if (modeKey != null && modeKey.trim().isNotEmpty) {
    final m = meta.resolvedMode ?? meta.mode;
    parts.add('模式：${m == null ? aiChatModeLabel(requestedMode) : _modeDisplayFromServer(m)}');
  }
  if (meta.constraintLevel != null) {
    final forced = meta.constraintForced || meta.pureModel;
    parts.add('约束：${aiChatConstraintLabel(meta.constraintLevel)}${forced ? '（锁定）' : ''}');
  }
  if (meta.toolsUsed.isNotEmpty) {
    parts.add('工具：${meta.toolsUsed.join('、')}');
  } else if (meta.resolvedMode != null || meta.mode != null) {
    final m = meta.resolvedMode ?? meta.mode ?? '';
    if (m == 'quick' || m == 'pure' || m == 'research') {
      parts.add('工具：未使用');
    }
  }
  if (meta.webUsed != null) {
    parts.add('联网：${meta.webUsed == true ? '已使用' : '未使用'}');
  }
  if (meta.personalDataUsed != null) {
    parts.add('个人数据：${meta.personalDataUsed == true ? '已参考' : '未读取'}');
  }
  return parts.join(' · ');
}

String _modeDisplayFromServer(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'quick':
      return '快速回答';
    case 'pure':
    case 'direct':
      return '纯模型';
    case 'agent':
      return '管家';
    case 'research':
      return '深度研究';
    case 'web':
      return '联网';
    case 'auto':
      return '自动';
    case 'legacy':
      return '默认';
    default:
      return raw;
  }
}

// ---- 上下文用量 ----

int? _firstInt(Map m, List<String> keys) {
  for (final k in keys) {
    if (!m.containsKey(k)) continue;
    final n = _aiIntOf(m[k]);
    if (n != null) return n;
  }
  return null;
}

bool _truthy(dynamic v) => _aiBoolOf(v) == true;

class AiContextUsage {
  const AiContextUsage({
    this.tier,
    this.usedTokens,
    this.maxTokens,
    this.usedChars,
    this.charBudget,
    this.historyRoundsKept,
    this.maxMessages,
    this.truncated = false,
    this.clamped = false,
    this.estimated = false,
    this.costText,
    this.note,
  });

  final String? tier;
  final int? usedTokens;
  final int? maxTokens;
  final int? usedChars;
  final int? charBudget;
  final int? historyRoundsKept;
  final int? maxMessages;
  final bool truncated;
  final bool clamped;

  /// true = 客户端按历史长度粗估（非服务端元数据）。
  final bool estimated;
  final String? costText;
  final String? note;

  Map<String, dynamic> toJson() => <String, dynamic>{
    if (tier != null) 'tier': tier,
    if (usedTokens != null) 'used_tokens': usedTokens,
    if (maxTokens != null) 'max_context': maxTokens,
    if (usedChars != null) 'used_chars': usedChars,
    if (charBudget != null) 'char_budget': charBudget,
    if (historyRoundsKept != null) 'history_rounds_kept': historyRoundsKept,
    if (maxMessages != null) 'max_messages': maxMessages,
    'truncated': truncated,
    'clamped': clamped,
    'estimated': estimated,
    if (costText != null) 'cost_text': costText,
    if (note != null) 'note': note,
  };
}

/// 解析服务端 `context_usage`（Map 或数字变体）；空/非法返回 null。
AiContextUsage? aiParseContextUsage(dynamic raw) {
  if (raw == null) return null;
  if (raw is num) {
    return AiContextUsage(usedTokens: raw.round());
  }
  if (raw is! Map) return null;
  final m = raw.map((k, v) => MapEntry(k.toString(), v));
  if (m.isEmpty) return null;
  String? str(List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v != null && v.toString().trim().isNotEmpty) return v.toString().trim();
    }
    return null;
  }

  final costRaw = m['estimated_cost'] ?? m['estimatedCost'] ?? m['cost'];
  String? costText;
  if (costRaw is Map) {
    final cm = costRaw.map((k, v) => MapEntry(k.toString(), v));
    final total = cm['total'] ?? cm['amount'] ?? cm['cost'];
    final currency = (cm['currency'] ?? '').toString().trim();
    if (total is num) {
      final t = total == 0 ? '0' : total.toStringAsFixed(total < 0.01 ? 6 : 4);
      costText = '${currency.isEmpty ? '' : '$currency '}$t';
    } else if (total != null && total.toString().trim().isNotEmpty) {
      costText = '${currency.isEmpty ? '' : '$currency '}${total.toString().trim()}';
    }
  } else if (costRaw is num) {
    costText = costRaw.toString();
  } else if (costRaw is String && costRaw.trim().isNotEmpty) {
    costText = costRaw.trim();
  }
  final note = str(['note', 'notes', 'remark']);
  return AiContextUsage(
    tier: aiChatNormalizeContextTier(str(['tier', 'context_tier'])) ?? str(['tier']),
    usedTokens: _firstInt(m, ['used_tokens', 'usedTokens', 'tokens', 'prompt_tokens', 'used']),
    maxTokens: _firstInt(m, [
      'max_context',
      'max_tokens',
      'maxTokens',
      'available_tokens',
      'availableTokens',
      'limit',
    ]),
    usedChars: _firstInt(m, ['used_chars', 'chars']),
    charBudget: _firstInt(m, ['char_budget', 'charBudget']),
    historyRoundsKept: _firstInt(m, [
      'history_rounds_kept',
      'history_rounds',
      'rounds_kept',
      'rounds',
    ]),
    maxMessages: _firstInt(m, ['max_messages', 'maxMessages']),
    truncated: _truthy(m['truncated']) || _truthy(m['is_truncated']),
    clamped: _truthy(m['clamped']) || _truthy(m['is_clamped']),
    estimated: _truthy(m['estimated']) ||
        _truthy(m['estimate']) ||
        (note != null && (note.contains('预估') || note.contains('估算'))),
    costText: costText,
    note: note,
  );
}

/// 旧服务端/无元数据时按历史消息与轮数粗估上下文用量（标记估算）。
AiContextUsage aiEstimateContextUsage(
  List<Map<String, dynamic>> messages, {
  int? rounds,
  int? maxContext,
  String? tier,
}) {
  final keepRounds = (rounds == null || rounds < 1) ? 10 : rounds;
  final keepMessages = keepRounds * 2;
  final start = messages.length > keepMessages ? messages.length - keepMessages : 0;
  var chars = 0;
  for (var i = start; i < messages.length; i++) {
    final m = messages[i];
    if (m['role'] == 'system') continue;
    if (m['_failed'] == true) continue;
    final c = (m['content'] ?? '').toString();
    chars += c.length;
  }
  final tokens = (chars * 1.2).ceil();
  return AiContextUsage(
    tier: aiChatNormalizeContextTier(tier) ?? 'default',
    usedTokens: tokens,
    maxTokens: maxContext,
    usedChars: chars,
    historyRoundsKept: keepRounds,
    truncated: messages.length > keepMessages,
    estimated: true,
    note: 'tokens 为客户端粗估（中文约 1.2 token/字），仅供参考',
  );
}

/// 用量展示文案：已用/上限（估算）· 保留轮数 · 裁剪提示 · 费用。
String aiContextUsageText(AiContextUsage u) {
  final parts = <String>[];
  final estLabel = u.estimated ? '（估算）' : '';
  if (u.usedTokens != null) {
    final used = aiFormatContextTokens(u.usedTokens);
    if (u.maxTokens != null && u.maxTokens! > 0) {
      parts.add('上下文：已用 $used / ${aiFormatContextTokens(u.maxTokens)} tokens$estLabel');
    } else {
      parts.add('上下文：已用 $used tokens$estLabel');
    }
  } else if (u.usedChars != null) {
    parts.add('上下文：约 ${u.usedChars} 字$estLabel');
  }
  if (u.historyRoundsKept != null) {
    parts.add('保留 ${u.historyRoundsKept} 轮');
  }
  if (u.truncated) parts.add('已裁剪较早历史');
  if (u.clamped) parts.add('已按模型上限裁剪');
  if (u.costText != null && u.costText!.trim().isNotEmpty) {
    parts.add('预估费用 ${u.costText}');
  }
  return parts.join(' · ');
}

/// 档位切换时的兼容轮数：返回该档位对应的 `history_rounds`。
int? aiChatContextTierRounds(String? tier) => aiChatContextTierSpec(tier)?.rounds;
