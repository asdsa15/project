import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/ai_actions.dart';
import '../services/ai_boundary_guard.dart';
import '../services/ai_chat_draft_guard.dart';
import '../services/ai_modes.dart';
import '../services/ai_sources.dart';
import '../services/app_state.dart';
import '../services/vision_preprocess_service.dart';
import '../utils/chat_format.dart';
import '../widgets/chat/chat_composer.dart';
import '../widgets/chat/chat_empty_state.dart';
import '../widgets/chat/chat_history_sheet.dart';
import '../widgets/chat/chat_message_actions.dart';
import '../widgets/chat/chat_outline_panel.dart';
import '../widgets/chat/chat_quota_banner.dart';
import '../widgets/chat/chat_scene_conflict_dialog.dart';
import '../widgets/chat/chat_session_drawer.dart';
import '../widgets/chat/chat_settings_sheet.dart';
import '../widgets/chat/chat_stage_bar.dart';
import '../widgets/markdown_message_view.dart';
import '../widgets/ai/proposal_edit_card.dart';
import '../widgets/ai/voice_input_button.dart';
import 'ai_settings_page.dart';
import 'global_search_page.dart';
import 'persona_settings_page.dart';

/// AI 对话图片约束（服务端契约：单条消息最多 3 张，单张不超过 2MB）。
const int kAiChatMaxImages = 3;
const int kAiChatMaxImageBytes = 2 * 1024 * 1024;
const String kAiChatImageOnlyMessage = '请看看这张图片';
const String kAiChatPersonalDataPrefsKey = 'ai_use_personal_data';

// ---- v1.8.1：模型 Profile / 工作模式 / 文档直读 ----
// 模式、约束与上下文档位的规范化/映射由 services/ai_modes.dart 提供（§10.3）：
// 自动 auto / 快速 quick / 纯模型 direct|pure / 管家 agent / 深度研究 research / 联网旧别名 web。
const String kAiChatModePrefsKey = 'ai_chat_mode';
const String kAiChatProfilePrefsKey = 'ai_chat_profile_id';

/// v1.8.1 会话参数：温度（精准 0.2 / 平衡 0.7 / 创意 1.0）与上下文轮数（5 / 10 / 20）。
const String kAiChatTemperaturePrefsKey = 'ai_chat_temperature';
const String kAiChatHistoryRoundsPrefsKey = 'ai_chat_history_rounds';
const double kAiChatDefaultTemperature = 0.7;
const int kAiChatDefaultHistoryRounds = 10;

/// 单轮最多附加 3 份文档（服务端契约：最多 3 份，每份裁剪约 4000 字）。
const int kAiChatMaxDocuments = 3;
const String kAiChatDocumentOnlyMessage = '请阅读我附上的文档并回答';

/// 从 `GET /api/ai/models` 响应中解析 Profile 列表（只保留 Map 元素）。
List<Map<String, dynamic>> aiChatParseModelProfiles(dynamic raw) {
  if (raw is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final e in raw) {
    if (e is Map) out.add(Map<String, dynamic>.from(e));
  }
  return out;
}

/// 模型 Profile 的展示名：name > label > model > id。
String aiChatModelProfileName(Map<String, dynamic> profile) {
  for (final key in const ['name', 'label', 'model', 'id']) {
    final v = (profile[key] ?? '').toString().trim();
    if (v.isNotEmpty) return v;
  }
  return '模型';
}

/// 模型 Profile 的能力提示文案（如 `gpt-4o · 工具 · 视觉 · 128K 上下文`）。
String aiChatModelCapabilityHint(Map<String, dynamic> profile) {
  final parts = <String>[];
  final model = (profile['model'] ?? '').toString().trim();
  if (model.isNotEmpty) parts.add(model);
  final rawCaps = profile['capabilities'];
  if (rawCaps is Map) {
    if (rawCaps['tools'] == true) parts.add('工具');
    if (rawCaps['vision'] == true) parts.add('视觉');
    if (rawCaps['json_mode'] == true) parts.add('JSON');
    if (rawCaps['stream'] == true) parts.add('流式');
    final ctx = rawCaps['max_context'];
    final n = ctx is num ? ctx.toInt() : int.tryParse('${ctx ?? ''}');
    if (n != null && n > 0) {
      parts.add(n >= 1000 ? '${(n / 1000).round()}K 上下文' : '$n 上下文');
    }
  }
  final provider = (profile['provider'] ?? '').toString().trim();
  if (provider.isNotEmpty) parts.add(provider);
  return parts.join(' · ');
}

/// 从消息的 `documents` 字段提取文档标题列表（用于用户气泡展示）。
List<String> aiChatMessageDocuments(dynamic raw) {
  if (raw is! List) return const [];
  final out = <String>[];
  for (final e in raw) {
    if (e is Map) {
      final n = (e['name'] ?? e['title'] ?? '').toString().trim();
      if (n.isNotEmpty) out.add(n);
    } else {
      final n = e.toString().trim();
      if (n.isNotEmpty) out.add(n);
    }
  }
  return out;
}

/// 思考过程耗时文案：`用时 X.X 秒`；流式中尚未结束返回 `思考中…`。
String aiChatReasoningDurationLabel(
  Map<String, dynamic> message, {
  bool streaming = false,
}) {
  final raw = message['reasoning_ms'];
  final ms = raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}');
  if (ms != null && ms >= 0) return '用时 ${(ms / 1000).toStringAsFixed(1)} 秒';
  if (streaming) return '思考中…';
  return '';
}

// ---- v1.8 滚动定位参数 ----
/// 贴底锁定期间，连续多少帧位置不再移动就认为布局已稳定（图片/Markdown 排版完成）。
const int kAiChatBottomStableFrames = 3;

/// 列表尚未挂载时，贴底循环最多重试的帧数。
const int kAiChatBottomAttachRetryFrames = 6;

/// 目录定位时，目标消息尚未构建（懒加载）情况下最多重试的轮数。
const int kAiChatJumpAttempts = 10;

/// 用户距底部多少像素内松手/点击才恢复自动跟随。
const double kAiChatFollowResumeThreshold = 16;

/// 是否满足发送条件：有文字、有待发送图片或文档，且当前未在发送/上传/解析中。
bool aiChatCanSend(
  String text,
  List<String> pendingImages, {
  bool sending = false,
  bool uploading = false,
  bool hasDocuments = false,
}) {
  if (sending || uploading) {
    return false;
  }
  return text.trim().isNotEmpty || pendingImages.isNotEmpty || hasDocuments;
}

/// 实际发送给服务端的文字：无字有图时使用对用户更友好的提示语。
String aiChatMessageText(String typed, List<String> images) {
  final text = typed.trim();
  if (text.isEmpty && images.isNotEmpty) {
    return kAiChatImageOnlyMessage;
  }
  return text;
}

/// 还能再添加几张图片。
int aiChatRemainingImageSlots(int currentCount) {
  final remain = kAiChatMaxImages - currentCount;
  return remain < 0 ? 0 : remain;
}

/// 按文件扩展名推断上传 MIME：png/webp 明确识别，其余按 jpeg 处理。
String aiChatImageMime(String nameOrPath) {
  final clean = nameOrPath.split('?').first.split('#').first.toLowerCase();
  if (clean.endsWith('.png')) {
    return 'image/png';
  }
  if (clean.endsWith('.webp')) {
    return 'image/webp';
  }
  return 'image/jpeg';
}

/// 将服务端 data_domains 规范化为 [{key,label,items}]；字段缺失/非法返回 null。
List<Map<String, dynamic>>? aiChatParseDataDomains(dynamic raw) {
  if (raw is! List) {
    return null;
  }
  final result = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is! Map) {
      continue;
    }
    final label = (item['label'] ?? '').toString().trim();
    if (label.isEmpty) {
      continue;
    }
    final rawItems = item['items'];
    final items = rawItems is num
        ? rawItems.toInt()
        : int.tryParse('${rawItems ?? ''}') ?? 0;
    result.add({
      'key': (item['key'] ?? '').toString(),
      'label': label,
      'items': items,
    });
  }
  return result;
}

/// 从 data_domains 中取出非空 label（去重并保持服务端顺序）。
List<String> aiChatDomainLabels(dynamic raw) {
  final parsed = aiChatParseDataDomains(raw) ?? const <Map<String, dynamic>>[];
  final labels = <String>[];
  final seen = <String>{};
  for (final domain in parsed) {
    final label = domain['label'] as String;
    if (seen.add(label)) {
      labels.add(label);
    }
  }
  return labels;
}

/// 助手消息「已参考：本月账本 · 待办 · 考试」文案；无数据来源时返回空串。
String aiChatReferenceText(dynamic raw) {
  final labels = aiChatDomainLabels(raw);
  if (labels.isEmpty) {
    return '';
  }
  return '已参考：${labels.join(' · ')}';
}

/// 提取消息里的图片相对地址列表。
List<String> aiChatMessageImages(dynamic raw) {
  if (raw is! List) {
    return const [];
  }
  return raw
      .map((e) => e.toString().trim())
      .where((e) => e.isNotEmpty)
      .toList();
}

/// 1.4.7 起一条助手回复可含多个操作提案，每条提案以自己的 proposal_id 定位、
/// 以服务端回执 status（proposed/committed/undone）为准；旧服务端/旧消息没有
/// proposal_id 时为 null，界面退回旧版按消息/类型定位的逻辑。
class AiChatProposal {
  AiChatProposal({
    required this.action,
    this.proposalId,
    this.status,
    this.resultId,
  });

  final Map<String, dynamic> action;
  final String? proposalId;
  final String? status;
  final String? resultId;

  String get type => (action['type'] ?? '').toString();
}

class _BatchProposal {
  _BatchProposal({required this.key, required this.type, this.proposalId});

  final String key;
  final String type;
  final String? proposalId;
}

AiChatProposal _aiChatProposalFromAction(
  Map<String, dynamic> action, {
  Map<String, dynamic>? receipt,
}) {
  final m = Map<String, dynamic>.from(action);
  final rawPid = m['proposal_id'] ?? receipt?['proposal_id'];
  final pid = rawPid?.toString();
  final rawStatus = m['status'] ?? receipt?['status'];
  final rawResult = m['result_id'] ?? receipt?['result_id'];
  m.remove('proposal_id');
  m.remove('status');
  m.remove('result_id');
  return AiChatProposal(
    action: m,
    proposalId: (pid == null || pid.isEmpty) ? null : pid,
    status: rawStatus?.toString(),
    resultId: (rawResult == null || rawResult.toString().isEmpty)
        ? null
        : rawResult.toString(),
  );
}

/// 解析助手正文里的操作块：旧式 `:::action {...}:::` 与 1.4.7 的
/// `:::actions [{...},{...}]:::`，按在正文中出现的顺序返回。
List<Map<String, dynamic>> aiChatExtractActions(String raw) {
  final found = <(int, Map<String, dynamic>)>[];
  for (final m in RegExp(r':::action\s*(\{[\s\S]*?\})\s*:::').allMatches(raw)) {
    try {
      final decoded = jsonDecode(m.group(1)!);
      if (decoded is Map) {
        found.add((m.start, Map<String, dynamic>.from(decoded)));
      }
    } catch (_) {}
  }
  for (final m in RegExp(
    r':::actions\s*(\[[\s\S]*?\])\s*:::',
  ).allMatches(raw)) {
    try {
      final decoded = jsonDecode(m.group(1)!);
      if (decoded is List) {
        var offset = m.start;
        for (final item in decoded) {
          if (item is Map) {
            found.add((offset, Map<String, dynamic>.from(item)));
            offset++;
          }
        }
      }
    } catch (_) {}
  }
  found.sort((a, b) => a.$1.compareTo(b.$1));
  return found.map((e) => e.$2).toList();
}

/// 去掉正文中的 `:::action ...:::` / `:::actions [...]:::` 块，得到展示给用户的文本。
String aiChatStripActionBlocks(String raw) => raw
    .replaceAll(RegExp(r':::actions?\s*[\[{][\s\S]*?[\]}]\s*:::'), '')
    .trim();

/// 从一条助手消息还原全部提案与服务端回执。
/// 数据来源优先级：
/// 1) 流式 done.actions（或非流式/历史消息自带的 actions，元素可含 proposal_id）；
/// 2) 会话详情里的 action_receipts：带 proposal_id 的按 id 精确配对，
///    同类型多条按正文出现顺序与同类型回执一一配对；
/// 3) 旧服务端/旧本地缓存没有回执时仅凭正文块解析，回执为 null。
List<AiChatProposal> aiChatMessageProposals(Map<String, dynamic> message) {
  final receipts = <Map<String, dynamic>>[];
  final rawReceipts = message['action_receipts'];
  if (rawReceipts is List) {
    for (final e in rawReceipts) {
      if (e is Map) receipts.add(Map<String, dynamic>.from(e));
    }
  }
  final usedReceipts = <int>{};

  AiChatProposal? byId(String? pid) {
    if (pid == null || pid.isEmpty) return null;
    for (var k = 0; k < receipts.length; k++) {
      if (receipts[k]['proposal_id']?.toString() == pid) {
        usedReceipts.add(k);
        return _aiChatProposalFromAction({
          'type': receipts[k]['type'],
          'proposal_id': pid,
        }, receipt: receipts[k]);
      }
    }
    return null;
  }

  final rawActions = message['actions'];
  if (rawActions is List && rawActions.isNotEmpty) {
    final out = <AiChatProposal>[];
    for (final raw in rawActions) {
      if (raw is! Map) continue;
      final action = Map<String, dynamic>.from(raw);
      final pid = action['proposal_id']?.toString();
      final matched = byId(pid);
      if (matched != null) {
        action['type'] = matched.type.isNotEmpty
            ? matched.type
            : action['type'];
        out.add(
          _aiChatProposalFromAction(
            action,
            receipt: {
              'proposal_id': matched.proposalId,
              'status': matched.status,
              'result_id': matched.resultId,
            },
          ),
        );
      } else {
        // 旧服务端/旧缓存的 actions 不带 proposal_id：回执也没有 proposal_id，
        // 按「同类型 + 出现顺序」配对，避免同类型多条提案共享同一回执。
        Map<String, dynamic>? legacyReceipt;
        if (pid == null || pid.isEmpty) {
          final type = (action['type'] ?? '').toString();
          for (var k = 0; k < receipts.length; k++) {
            final r = receipts[k];
            final rpid = r['proposal_id']?.toString() ?? '';
            if (usedReceipts.contains(k) ||
                rpid.isNotEmpty ||
                (r['type'] ?? '').toString() != type) {
              continue;
            }
            legacyReceipt = r;
            usedReceipts.add(k);
            break;
          }
        }
        out.add(_aiChatProposalFromAction(action, receipt: legacyReceipt));
      }
    }
    if (out.isNotEmpty) return out;
  }

  final parsed = aiChatExtractActions((message['content'] ?? '').toString());
  final byTypeCursor = <String, int>{};
  final out = <AiChatProposal>[];
  for (final action in parsed) {
    final type = (action['type'] ?? '').toString();
    final directPid = action['proposal_id']?.toString();
    AiChatProposal? resolved;
    if (directPid != null && directPid.isNotEmpty) {
      final matched = byId(directPid);
      if (matched != null && matched.type.isNotEmpty) {
        action['type'] = matched.type;
      }
      resolved = _aiChatProposalFromAction(
        action,
        receipt: matched == null
            ? null
            : {
                'proposal_id': matched.proposalId,
                'status': matched.status,
                'result_id': matched.resultId,
              },
      );
    }
    if (resolved == null) {
      final sameType = <int>[];
      for (var k = 0; k < receipts.length; k++) {
        if (!usedReceipts.contains(k) &&
            receipts[k]['type']?.toString() == type) {
          sameType.add(k);
        }
      }
      final cursor = byTypeCursor[type] ?? 0;
      if (cursor < sameType.length) {
        final k = sameType[cursor];
        byTypeCursor[type] = cursor + 1;
        usedReceipts.add(k);
        resolved = _aiChatProposalFromAction(action, receipt: receipts[k]);
      } else {
        resolved = _aiChatProposalFromAction(action);
      }
    }
    out.add(resolved);
  }
  return out;
}

class AiChatPage extends StatefulWidget {
  final AppState state;

  /// 从首页自由查询框带入的问题（进入后自动发送）
  final String? initialQuery;

  /// 首页查询默认按原文新查询，不继承上一轮检索条件
  final bool freshQuery;

  /// 上下文报告 id（可选）：发送消息时随请求体透传 `context_report_id`，
  /// 服务端校验归属后把该报告的事实注入上下文。不传时行为与旧版完全一致。
  final String? contextReportId;

  /// 端侧图片 OCR 预处理（§6.2 隐私边界）；测试或嵌入方可注入替身，
  /// 默认使用 [VisionPreprocessService] 的本机 ML Kit 识别。
  final VisionPreprocessService? visionPreprocessService;
  const AiChatPage({
    super.key,
    required this.state,
    this.initialQuery,
    this.freshQuery = false,
    this.contextReportId,
    this.visionPreprocessService,
  });

  @override
  State<AiChatPage> createState() => _AiChatPageState();
}

class _AiChatPageState extends State<AiChatPage> with WidgetsBindingObserver {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  /// v1.8：消息定位 key。用户消息下标 → GlobalKey（右侧提问目录点击后用它 ensureVisible）。
  final Map<int, GlobalKey> _messageKeys = {};

  /// v1.8：底部锁定批次。每次 `_scrollToBottom()` 递增，旧的锁定循环据此退出。
  int _bottomLockEpoch = 0;
  int _bottomLockFrames = 0;
  bool _bottomLockScheduled = false;

  String? _conversationId;
  List<Map<String, dynamic>> _messages = [];
  List<Map<String, dynamic>> _conversations = [];
  int _windowHours = 5;
  int _windowUsed = 0;
  int _windowLimit = 5000000;
  bool _webSearch = true;
  bool _usePersonalData = true;
  String? _statusHint;
  bool _sending = false;
  http.Client? _transport;
  bool _stopped = false;
  bool _loading = false;
  bool _batching = false;

  /// 服务端是否已配置大模型（会话列表 llm_configured）；旧服务端无该字段时按已配置处理。
  bool _llmConfigured = true;
  String? _error;

  /// 当前错误是否可重试，以及重试动作（加载失败重拉 / 失败回复重发）。
  VoidCallback? _errorRetry;
  final ImagePicker _imagePicker = ImagePicker();
  late final VisionPreprocessService _visionPreprocess =
      widget.visionPreprocessService ?? VisionPreprocessService();
  final List<String> _pendingImages = [];
  // ---- A2：附件异步任务令牌（草稿代际 + 成员 + 会话 + 任务序号）----
  /// 新建 / 切换会话 / 切换成员 / 退出时递增；旧任务据此完全失效。
  int _draftEpoch = 0;
  int _docTaskSeq = 0;
  int _activeDocTaskId = 0;
  int _imageTaskSeq = 0;
  int _activeImageTaskId = 0;

  /// 当前页已确认的成员 id（观察 AppState.currentMember 变化；切成员即作废旧附件任务）。
  String _draftMemberId = '';
  bool get _uploadingImage => _activeImageTaskId != 0;

  /// 会话代际：切换/新建会话、退出、切成员时递增。在途的「读取会话 / 手动刷新」
  /// 回包只有在代际仍一致时才允许落到界面，防止旧会话（或旧成员）的数据覆盖新会话。
  int _conversationEpoch = 0;

  // ---- v1.8.1：模型选择 / 工作模式 / 待发送文档 / 思考过程与工具步骤展开态 ----
  /// 工作模式：direct / agent / web（默认 agent，保持旧行为）。
  String _mode = kAiChatModeAgent;

  /// 服务端可用模型 Profile（`GET /api/ai/models`）；为空时回退「默认模型」。
  List<Map<String, dynamic>> _models = [];
  String? _profileId;
  bool _memberByok = false;

  /// 本地持久化的上次选择（模型列表加载后校验仍然存在才采用）。
  String? _savedProfileId;

  /// 待发送文档：[{name, text}]（最多 3 份）。
  final List<Map<String, String>> _pendingDocs = [];
  bool get _extractingDoc => _activeDocTaskId != 0;

  /// A1：由模板/示例挂到草稿上的「AI 规划」场景；只产生草稿，点发送才随目标一起发出。
  String? _draftPlanScene;
  String? _draftPlanLabel;

  /// 展开「思考过程」的助手消息下标。
  final Set<int> _expandedReasoning = {};

  /// 展开「工具调用步骤」的助手消息下标。
  final Set<int> _expandedToolSteps = {};

  /// v1.8.1 会话参数（随请求透传给服务端）。
  double _temperature = kAiChatDefaultTemperature;
  int _historyRounds = kAiChatDefaultHistoryRounds;

  // ---- §10.3：三档约束 / 上下文档位 / 复合任务批次状态 ----
  /// 本轮约束档位（loose/standard/strict，默认 standard；纯模型强制 strict）。
  String _constraintLevel = kAiChatDefaultConstraint;

  /// 用户显式选择的上下文档位（short/medium/long/max）；null = 未显式选择（旧默认预算）。
  String? _contextTier;

  /// 是否展开复合任务「逐项选择」面板（按消息下标）。
  final Set<int> _batchSelectExpanded = <int>{};

  /// 复合任务中被取消勾选的提案（键：消息下标|提案键）。
  final Set<String> _batchDeselected = <String>{};

  /// 最近一次批量确认的批次信息（按消息下标）：{batch_id, status, failed_indexes, ...}。
  final Map<int, Map<String, dynamic>> _batchInfo =
      <int, Map<String, dynamic>>{};

  final Set<String> _handledActionKeys = {};

  /// 展开的来源列表（键为消息在 _messages 中的下标）
  final Set<int> _expandedSources = {};
  static const _handledActionsPrefsKey = 'ai_handled_actions';

  // ---- v1.6 纯前端增强（后端暂无对应接口的能力只做本地实现，见 docs/v16/chat-ui.md）----
  /// 本地会话标题覆盖：conversation_id → 标题。
  Map<String, String> _localTitles = {};

  /// 本地置顶顺序（靠前的排在最上面）。
  List<String> _pinnedConvs = [];

  /// 消息级赞/踩（键见 aiChatFeedbackKey），本地 SharedPreferences 持久化。
  Map<String, String> _feedback = {};

  /// 流式阶段状态（thinking / searching / generating / planning）。
  ChatPhase _phase = ChatPhase.thinking;

  /// 阶段状态条展开后的过程明细（状态文案、已参考的数据域、来源条数等）。
  final List<String> _stageDetails = [];

  /// 智能滚动：用户位于底部附近时跟随新内容；上滑后不抢滚动。
  bool _followAutoScroll = true;
  bool _showJumpToBottom = false;

  /// 回复样式：true = 文档模式（默认，AI 回复无气泡）；false = 气泡模式。
  bool _docMode = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollCtrl.addListener(_onScrollChanged);
    _inputCtrl.addListener(_onInputChanged);
    _draftMemberId = _currentMemberId();
    widget.state.addListener(_onAppStateChanged);
    _bootstrap();
  }

  String _currentMemberId() =>
      (widget.state.currentMember?['id'] ?? '').toString().trim();

  /// AppState 通知可能很频繁，只有成员真的变化时才清理旧成员的在途附件任务。
  void _onAppStateChanged() {
    if (!mounted) return;
    final id = _currentMemberId();
    if (id == _draftMemberId) return;
    setState(() {
      // 旧成员尚未发出的文字与附件都不能带入新成员，在途刷新回包也一并作废。
      _conversationEpoch++;
      _loading = false;
      _invalidateDraftAttachments();
      _clearDraftTextForScopeChange();
      _draftMemberId = id;
    });
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) return;
    // 键盘弹起/收起会改变视口高度：仍处于跟随底部状态时重新贴底，
    // 保证键盘弹起后仍能看到最后一条消息与发送按钮。
    if (_followAutoScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _followAutoScroll) _scrollToBottom();
      });
    }
  }

  Future<void> _bootstrap() async {
    await _loadLocalCache();
    await _loadConversations();
    await _loadModels();
    final q = widget.initialQuery?.trim() ?? '';
    if (q.isNotEmpty && mounted) {
      if (widget.freshQuery) _webSearch = true;
      await _send(text: q, contextMode: widget.freshQuery ? 'fresh' : 'auto');
    }
  }

  /// 拉取可用模型 Profile 列表；失败/旧服务端无该接口时保持「默认模型」旧行为。
  Future<void> _loadModels() async {
    if (!widget.state.isConfigured) return;
    try {
      final res = await widget.state.client.listAiModels();
      final profiles = aiChatParseModelProfiles(res['profiles']);
      if (!mounted) return;
      final ids = profiles
          .map((p) => (p['id'] ?? '').toString().trim())
          .where((e) => e.isNotEmpty)
          .toSet();
      String? selected = _profileId ?? _savedProfileId;
      if (selected == null || !ids.contains(selected)) {
        final def = (res['default_profile_id'] ?? '').toString().trim();
        if (def.isNotEmpty && ids.contains(def)) {
          selected = def;
        } else {
          String? flagged;
          for (final p in profiles) {
            if (p['is_default'] == true) {
              flagged = (p['id'] ?? '').toString().trim();
              break;
            }
          }
          if (flagged != null && flagged.isNotEmpty) {
            selected = flagged;
          } else if (ids.isNotEmpty) {
            for (final p in profiles) {
              final id = (p['id'] ?? '').toString().trim();
              if (id.isNotEmpty) {
                selected = id;
                break;
              }
            }
          } else {
            selected = null;
          }
        }
      }
      setState(() {
        _models = profiles;
        _profileId = selected;
        _memberByok = res['member_byok'] == true;
      });
    } catch (_) {
      // 旧服务端 / 网络异常：静默保持「默认模型」。
    }
  }

  @override
  void dispose() {
    // A2：退出页面后所有在途解析/上传回调立即失效（mounted 之外再加代际保险）。
    _draftEpoch++;
    _activeDocTaskId = 0;
    _activeImageTaskId = 0;
    widget.state.removeListener(_onAppStateChanged);
    WidgetsBinding.instance.removeObserver(this);
    _transport?.close();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  Future<void> _loadLocalCache() async {
    final prefs = await SharedPreferences.getInstance();
    final cachedConvId = prefs.getString('ai_last_conv_id');
    final rawMsgs = prefs.getString('ai_last_messages');
    final savedPersonalData =
        prefs.getBool(kAiChatPersonalDataPrefsKey) ?? true;
    final savedWebSearch = prefs.getBool(kAiChatWebSearchPrefsKey) ?? true;
    final savedDocMode = prefs.getBool(kAiChatDocModePrefsKey) ?? true;
    final savedMode = aiChatNormalizeMode(prefs.getString(kAiChatModePrefsKey));
    final savedProfile = prefs.getString(kAiChatProfilePrefsKey);
    final savedTemperature = prefs.getDouble(kAiChatTemperaturePrefsKey);
    final savedRounds = prefs.getInt(kAiChatHistoryRoundsPrefsKey);
    final savedConstraint = aiChatNormalizeConstraint(
      prefs.getString(kAiChatConstraintPrefsKey),
    );
    final savedTier = aiChatNormalizeContextTier(
      prefs.getString(kAiChatContextTierPrefsKey),
    );
    final titles = <String, String>{};
    final rawTitles = prefs.getString(kAiChatLocalTitlesPrefsKey);
    if (rawTitles != null && rawTitles.isNotEmpty) {
      try {
        (jsonDecode(rawTitles) as Map<String, dynamic>).forEach((k, v) {
          final title = v?.toString().trim() ?? '';
          if (title.isNotEmpty) titles[k] = title;
        });
      } catch (_) {}
    }
    final pinned = <String>[];
    final rawPinned = prefs.getString(kAiChatPinnedConvsPrefsKey);
    if (rawPinned != null && rawPinned.isNotEmpty) {
      try {
        for (final v in jsonDecode(rawPinned) as List<dynamic>) {
          final id = v?.toString() ?? '';
          if (id.isNotEmpty && !pinned.contains(id)) pinned.add(id);
        }
      } catch (_) {}
    }
    var feedback = <String, String>{};
    final rawFeedback = prefs.getString(kAiChatFeedbackPrefsKey);
    if (rawFeedback != null && rawFeedback.isNotEmpty) {
      try {
        feedback = aiChatNormalizeFeedback(jsonDecode(rawFeedback));
      } catch (_) {}
    }
    _handledActionKeys
      ..clear()
      ..addAll(prefs.getStringList(_handledActionsPrefsKey) ?? const []);
    List<Map<String, dynamic>>? decoded;
    if (rawMsgs != null && rawMsgs.isNotEmpty) {
      try {
        decoded = (jsonDecode(rawMsgs) as List<dynamic>)
            .cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    if (!mounted) return;
    // 本地缓存按原样 jsonDecode/jsonEncode，images / data_domains 等新字段自然保留。
    setState(() {
      _usePersonalData = savedPersonalData;
      _webSearch = savedWebSearch;
      _docMode = savedDocMode;
      _mode = savedMode;
      _temperature =
          (savedTemperature != null &&
              savedTemperature.isFinite &&
              savedTemperature >= 0 &&
              savedTemperature <= 2)
          ? savedTemperature
          : kAiChatDefaultTemperature;
      _historyRounds =
          (savedRounds != null && savedRounds >= 1 && savedRounds <= 50)
          ? savedRounds
          : kAiChatDefaultHistoryRounds;
      _constraintLevel = savedConstraint;
      _contextTier = savedTier;
      _savedProfileId = (savedProfile == null || savedProfile.trim().isEmpty)
          ? null
          : savedProfile.trim();
      _localTitles = titles;
      _pinnedConvs = pinned;
      _feedback = feedback;
      if (decoded != null) {
        _conversationId = cachedConvId;
        _messages = decoded;
      }
    });
    // v1.8：本地缓存恢复消息后立即定位到最新一条（等这一帧列表构建完成后贴底并持续校正）。
    if (decoded != null && decoded.isNotEmpty) {
      _scrollToBottom();
    }
  }

  Future<void> _saveLocalCache() async {
    final prefs = await SharedPreferences.getInstance();
    if (_conversationId != null) {
      await prefs.setString('ai_last_conv_id', _conversationId!);
    } else {
      await prefs.remove('ai_last_conv_id');
    }
    await prefs.setString('ai_last_messages', jsonEncode(_messages));
  }

  Future<void> _saveHandledActions() async {
    final prefs = await SharedPreferences.getInstance();
    final keys = _handledActionKeys.toList();
    if (keys.length > 300) keys.removeRange(0, keys.length - 300);
    await prefs.setStringList(_handledActionsPrefsKey, keys);
  }

  /// 每条提案的本地 handled 键：1.4.7 起带 proposal_id（同一消息同类型多提案互不影响）；
  /// 无 proposal_id 的旧消息/旧服务端退回旧的 `msg:$id` / `会话-序号` 键。
  String _proposalKey(int msgIdx, AiChatProposal p) {
    final id = _messages[msgIdx]['id']?.toString();
    final hasId = id != null && id.isNotEmpty;
    final pid = p.proposalId;
    if (pid != null && pid.isNotEmpty) {
      return hasId
          ? 'msg:$id|prop:$pid'
          : '${_conversationId ?? 'new'}-$msgIdx|prop:$pid';
    }
    return hasId ? 'msg:$id' : '${_conversationId ?? 'new'}-$msgIdx';
  }

  bool _hasLegacyHandledKey(int msgIdx) {
    final id = _messages[msgIdx]['id']?.toString();
    final legacyKey = '${_conversationId ?? 'new'}-$msgIdx';
    if (_handledActionKeys.contains(legacyKey)) return true;
    if (id != null && id.isNotEmpty && _handledActionKeys.contains('msg:$id')) {
      return true;
    }
    return false;
  }

  /// 是否已处理：服务端回执为准（committed/undone 均不可再提交）；
  /// 其次看本地 handled 键（服务端提交失败/离线时也会写本地）。
  bool _proposalHandled(int msgIdx, AiChatProposal p) {
    final status = p.status;
    if (status == 'committed' || status == 'undone') return true;
    if (_handledActionKeys.contains(_proposalKey(msgIdx, p))) return true;
    // 旧 prefs 键没有 proposal_id：仅在该消息只有这一个提案时才归属它，避免误伤多提案消息。
    final all = aiChatMessageProposals(_messages[msgIdx]);
    if (all.length <= 1 && _hasLegacyHandledKey(msgIdx)) return true;
    return false;
  }

  /// 提交/撤销成功后同步本地消息里的回执副本，使界面立刻按服务端状态切换（并写入本地缓存）。
  /// 有 proposal_id 时按 id 精确更新对应回执（同类型多提案不串扰）；无 proposal_id 时按旧的 type 匹配。
  void _setLocalReceipt(
    int msgIdx,
    String type,
    String status, {
    String? resultId,
    String? proposalId,
  }) {
    final msg = _messages[msgIdx];
    final list = <Map<String, dynamic>>[];
    final raw = msg['action_receipts'];
    if (raw is List) {
      for (final e in raw) {
        if (e is Map) list.add(Map<String, dynamic>.from(e));
      }
    }
    final hasPid = proposalId != null && proposalId.isNotEmpty;
    final existing = list.where((e) {
      if (hasPid) return e['proposal_id']?.toString() == proposalId;
      // 旧回执（无 proposal_id）按 type 匹配，仅用于兼容单提案旧消息。
      final eid = e['proposal_id']?.toString();
      return (eid == null || eid.isEmpty) && e['type']?.toString() == type;
    }).toList();
    if (existing.isNotEmpty) {
      existing.first['status'] = status;
      if (resultId != null && resultId.isNotEmpty) {
        existing.first['result_id'] = resultId;
      }
    } else {
      list.add({
        'proposal_id': proposalId,
        'type': type,
        'status': status,
        'result_id': resultId,
      });
    }
    msg['action_receipts'] = list;
  }

  Future<void> _loadConversations({bool clearError = true}) async {
    if (!widget.state.isConfigured) return;
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final res = await widget.state.client.listAiConversations();
      final list = (res['conversations'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>();
      final quota = res['quota'] as Map<String, dynamic>?;
      if (!mounted) return;
      setState(() {
        _conversations = list;
        _windowHours =
            (quota?['window_hours'] as num?)?.toInt() ?? _windowHours;
        _windowUsed =
            (quota?['window_used'] as num?)?.toInt() ??
            (quota?['daily_used'] as num?)?.toInt() ??
            _windowUsed;
        _windowLimit =
            (quota?['window_limit'] as num?)?.toInt() ??
            (quota?['daily_limit'] as num?)?.toInt() ??
            _windowLimit;
        // 1.4.7：服务端明确返回未配置大模型时，顶部显示「去设置」引导条；
        // 旧服务端没有该字段时保持已配置，不影响原有行为。
        _llmConfigured = res['llm_configured'] is bool
            ? res['llm_configured'] as bool
            : true;
        if (clearError) {
          _error = null;
          _errorRetry = null;
        }
      });
      // 若本地无消息但服务端有历史会话，自动恢复最近一条（换机不丢）
      if (_messages.isEmpty && list.isNotEmpty) {
        await _openConversation(list.first['conversation_id'].toString());
      }
    } catch (e) {
      if (mounted && clearError) {
        setState(() {
          _error = '加载历史会话失败：$e';
          _errorRetry = () => _loadConversations();
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openConversation(
    String convId, {
    bool clearDraft = true,
  }) async {
    final epoch = ++_conversationEpoch;
    // 只有「真的切到另一条会话」才丢弃旧草稿；重读当前会话 / 失败重试保留草稿。
    final switching = clearDraft && convId != _conversationId;
    setState(() => _loading = true);
    try {
      final msgs = await widget.state.client.getAiConversation(convId);
      // 等待期间用户又切了会话 / 新建会话 / 切成员 / 退出：旧回包直接丢弃。
      if (!mounted || epoch != _conversationEpoch) return;
      setState(() {
        _conversationId = convId;
        _messages = msgs;
        _error = null;
        _errorRetry = null;
        _invalidateDraftAttachments();
        if (switching) _clearDraftTextForScopeChange();
        _expandedReasoning.clear();
        _expandedToolSteps.clear();
        _stageDetails.clear();
        _statusHint = null;
        _followAutoScroll = true;
        _showJumpToBottom = false;
      });
      await _saveLocalCache();
      _scrollToBottom();
    } catch (e) {
      if (mounted && epoch == _conversationEpoch) {
        setState(() {
          _error = '读取会话失败：$e';
          // 只重拉会话内容，不触碰输入框草稿。
          _errorRetry = () => _openConversationKeepDraft(convId);
        });
      }
    } finally {
      if (mounted && epoch == _conversationEpoch) {
        setState(() => _loading = false);
      }
    }
  }

  void _startNewConversation() {
    _conversationEpoch++;
    setState(() {
      _loading = false;
      _conversationId = null;
      _messages = [];
      _error = null;
      _errorRetry = null;
      _invalidateDraftAttachments();
      _clearDraftTextForScopeChange();
      _expandedReasoning.clear();
      _expandedToolSteps.clear();
      _stageDetails.clear();
      _statusHint = null;
      _followAutoScroll = true;
      _showJumpToBottom = false;
    });
    _saveLocalCache();
  }

  /// 读取失败后的就地重试：保留输入框草稿，只重拉会话内容。
  Future<void> _openConversationKeepDraft(String convId) async {
    if (_sending || _batching) return;
    await _openConversation(convId, clearDraft: false);
  }

  // ---- A2：草稿附件代际 / 成员 / 会话隔离 ----

  /// 当前成员 + 模型 Profile 标识；切成员或切模型后旧任务令牌都不再匹配。
  String get _draftMemberKey => '$_draftMemberId|${(_profileId ?? '').trim()}';

  AiChatDraftToken _mintDraftToken(int taskId) => AiChatDraftToken(
    epoch: _draftEpoch,
    memberId: _draftMemberKey,
    conversationId: _conversationId,
    taskId: taskId,
  );

  AiChatDraftToken _activeDocToken() => AiChatDraftToken(
    epoch: _draftEpoch,
    memberId: _draftMemberKey,
    conversationId: _conversationId,
    taskId: _activeDocTaskId,
  );

  AiChatDraftToken _activeImageToken() => AiChatDraftToken(
    epoch: _draftEpoch,
    memberId: _draftMemberKey,
    conversationId: _conversationId,
    taskId: _activeImageTaskId,
  );

  bool _isDocTokenCurrent(AiChatDraftToken token) =>
      mounted && token.isCurrentOf(_activeDocToken());

  bool _isImageTokenCurrent(AiChatDraftToken token) =>
      mounted && token.isCurrentOf(_activeImageToken());

  /// 让所有在途附件任务失效并清空未发送附件（不含输入框文字草稿）。
  /// 调用方须处于 setState 内或之后自行刷新。
  void _invalidateDraftAttachments() {
    _draftEpoch++;
    _docTaskSeq++;
    _activeDocTaskId = 0;
    _imageTaskSeq++;
    _activeImageTaskId = 0;
    _pendingImages.clear();
    _pendingDocs.clear();
    _draftPlanScene = null;
    _draftPlanLabel = null;
  }

  /// 会话 / 成员范围变化时，旧范围里未发送的文字草稿也一并丢弃，避免带入新会话误发。
  /// 仅打开面板、弹层、键盘收放、切模式不会走到这里（这些操作仍完整保留草稿）。
  void _clearDraftTextForScopeChange() {
    if (_inputCtrl.text.isNotEmpty || _inputCtrl.selection.isValid) {
      _inputCtrl.clear();
    }
  }

  /// 取消正在进行的文档解析：令牌立即失效，旧回调不得再写入附件或清忙碌态。
  void _cancelDocExtraction() {
    if (!_extractingDoc) return;
    setState(() {
      _activeDocTaskId = 0;
    });
    _showSnack('已取消文档解析');
  }

  /// 取消正在进行的图片上传。
  void _cancelImageUpload() {
    if (!_uploadingImage) return;
    setState(() {
      _activeImageTaskId = 0;
    });
    _showSnack('已取消图片上传');
  }

  // ---- A1：模板 / 示例只生成草稿，绝不自动发送 ----

  void _requestInputFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
  }

  /// 写入草稿文字并聚焦（不触发发送）。
  void _setDraftText(String text, {TextSelection? selection}) {
    _inputCtrl.value = TextEditingValue(
      text: text,
      selection: selection ?? TextSelection.collapsed(offset: text.length),
    );
    _requestInputFocus();
  }

  /// 规划场景只能挂在没有附件的草稿上：规划流不接收图片/文档，避免附件被静默忽略。
  void _armPlanDraft(String? planScene, String? planLabel) {
    final canArm =
        planScene != null &&
        planScene.isNotEmpty &&
        _pendingImages.isEmpty &&
        _pendingDocs.isEmpty &&
        !_uploadingImage &&
        !_extractingDoc;
    setState(() {
      _draftPlanScene = canArm ? planScene : null;
      _draftPlanLabel = canArm ? (planLabel ?? planScene) : null;
    });
  }

  /// 场景 / 空态示例 / AI 规划模板的统一入口：
  /// - 输入框为空：直接填入草稿并聚焦，不发送、不动待发附件；
  /// - 已有文字：弹「插入光标处 / 替换 / 取消」，取消恢复原文与选区；
  /// - 模板只改草稿，点发送前不会产生任何请求。
  Future<void> _applyDraftTemplate(
    String prompt, {
    String? planScene,
    String? planLabel,
  }) async {
    if (_sending || _batching) return;
    final text = _inputCtrl.text;
    if (text.trim().isEmpty) {
      _setDraftText(prompt);
      _armPlanDraft(planScene, planLabel);
      return;
    }
    final liveSelection = _inputCtrl.selection;
    final originalSelection = (liveSelection.isValid)
        ? liveSelection
        : TextSelection.collapsed(offset: text.length);
    final action = await showChatSceneConflictDialog(
      context,
      currentText: text,
      templateText: prompt,
      hasAttachments:
          _pendingImages.isNotEmpty ||
          _pendingDocs.isNotEmpty ||
          _uploadingImage ||
          _extractingDoc,
    );
    if (!mounted) return;
    if (action == 'replace') {
      _setDraftText(prompt);
      _armPlanDraft(planScene, planLabel);
      return;
    }
    if (action == 'insert') {
      final start = originalSelection.start.clamp(0, text.length).toInt();
      final end = originalSelection.end.clamp(start, text.length).toInt();
      final before = text.substring(0, start);
      final after = text.substring(end);
      var insert = prompt;
      if (before.isNotEmpty &&
          !RegExp(r'\s$').hasMatch(before) &&
          !insert.startsWith('\n')) {
        insert = ' $insert';
      }
      final next = before + insert + after;
      _setDraftText(
        next,
        selection: TextSelection.collapsed(offset: (before + insert).length),
      );
      // 插入普通场景模板时，若草稿上还挂着「AI 规划」场景则一并撤销，避免误走规划流。
      _armPlanDraft(planScene, planLabel);
      return;
    }
    // 取消（含点遮罩关闭）：原文、光标/选区与待发附件全部保留，重新聚焦输入框。
    _inputCtrl.value = TextEditingValue(
      text: text,
      selection: originalSelection,
    );
    _requestInputFocus();
  }

  /// 手动刷新：重新拉取会话列表与当前会话内容，但绝不重置输入框草稿、光标、焦点或待发图片。
  Future<void> _refreshChat() async {
    if (_loading || _sending || _batching || _uploadingImage) return;
    if (!widget.state.isConfigured) {
      setState(() {
        _error = '请先在「我的」页面配置服务器地址与 API Key';
        _errorRetry = null;
      });
      return;
    }
    // 发起时记下会话代际与目标会话：等待期间切到别的会话后，旧刷新回包一律丢弃，
    // 既不能覆盖新会话的消息，也不能清掉新会话的忙碌态或把错误写进新会话。
    final epoch = _conversationEpoch;
    final convId = _conversationId;
    setState(() {
      _loading = true;
      _error = null;
      _errorRetry = null;
    });
    try {
      final res = await widget.state.client.listAiConversations();
      final list = (res['conversations'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>();
      final quota = res['quota'] as Map<String, dynamic>?;
      if (!mounted || epoch != _conversationEpoch) return;
      List<Map<String, dynamic>>? latest;
      if (convId != null && convId.isNotEmpty) {
        latest = await widget.state.client.getAiConversation(convId);
      }
      if (!mounted || epoch != _conversationEpoch) return;
      setState(() {
        _conversations = list;
        _windowHours =
            (quota?['window_hours'] as num?)?.toInt() ?? _windowHours;
        _windowUsed =
            (quota?['window_used'] as num?)?.toInt() ??
            (quota?['daily_used'] as num?)?.toInt() ??
            _windowUsed;
        _windowLimit =
            (quota?['window_limit'] as num?)?.toInt() ??
            (quota?['daily_limit'] as num?)?.toInt() ??
            _windowLimit;
        _llmConfigured = res['llm_configured'] is bool
            ? res['llm_configured'] as bool
            : true;
        if (latest != null) {
          _messages = List<Map<String, dynamic>>.from(latest);
          _expandedReasoning.clear();
          _expandedToolSteps.clear();
          _stageDetails.clear();
          _statusHint = null;
        }
        _error = null;
        _errorRetry = null;
      });
      await _saveLocalCache();
      _scrollToBottom();
    } catch (e) {
      if (mounted && epoch == _conversationEpoch) {
        setState(() {
          _error = '刷新失败：$e';
          _errorRetry = () => _refreshChat();
        });
      }
    } finally {
      if (mounted && epoch == _conversationEpoch) {
        setState(() => _loading = false);
      }
    }
  }

  // ---- v1.8：进入 / 切换会话 / 发送后 100% 定位到最新一条 ----

  /// 切会话/发送/刷新/恢复缓存后贴底并恢复自动跟随。
  ///
  /// 不再只等一帧：先递增锁定批次，再持续校验 `maxScrollExtent`。图片解码、
  /// Markdown 排版、流式阶段条出现、键盘弹出等导致内容或视口高度变化时，
  /// 只要用户仍在跟随模式且没有主动上滑，就把列表重新贴到最新一条，直到连续
  /// [kAiChatBottomStableFrames] 帧位置不再移动。
  void _scrollToBottom() {
    _followAutoScroll = true;
    _bottomLockFrames = 0;
    _bottomLockEpoch++;
    _scheduleBottomCheck();
    _ensureBottomLocked();
  }

  void _scheduleBottomCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _pinBottomOnce());
  }

  /// 单次贴底（帧末执行）：把列表滚到最新一条并收起「有新内容」浮钮。
  void _pinBottomOnce() {
    if (!mounted || !_followAutoScroll || !_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    if (pos.hasContentDimensions && pos.hasPixels) {
      final max = pos.maxScrollExtent;
      if (max.isFinite && (max - pos.pixels).abs() > 0.5) {
        pos.jumpTo(max);
      }
    }
    if (_showJumpToBottom) {
      setState(() => _showJumpToBottom = false);
    }
  }

  /// 底部锁定循环：每帧校验并贴底，直到连续若干帧不再移动；期间若有新的
  /// 贴底请求（epoch 变化）则按最新批次重新开始。
  void _ensureBottomLocked() {
    if (_bottomLockScheduled) return;
    _bottomLockScheduled = true;
    final epoch = _bottomLockEpoch;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomLockScheduled = false;
      if (!mounted || !_followAutoScroll) return;
      if (epoch != _bottomLockEpoch) {
        _keepBottomLoopAlive(_bottomLockEpoch);
        return;
      }
      if (!_scrollCtrl.hasClients) {
        if (_bottomLockFrames++ < kAiChatBottomAttachRetryFrames) {
          _keepBottomLoopAlive(epoch);
        }
        return;
      }
      final pos = _scrollCtrl.position;
      var moved = false;
      if (pos.hasContentDimensions && pos.hasPixels) {
        final max = pos.maxScrollExtent;
        if (max.isFinite && (max - pos.pixels).abs() > 0.5) {
          pos.jumpTo(max);
          moved = true;
        }
      }
      if (_showJumpToBottom) {
        setState(() => _showJumpToBottom = false);
      }
      _bottomLockFrames = moved ? 0 : _bottomLockFrames + 1;
      if (_bottomLockFrames < kAiChatBottomStableFrames) {
        _keepBottomLoopAlive(epoch);
      }
    });
  }

  /// 贴底循环要跨帧执行，必须显式请求下一帧；批次过期/用户接管时直接停止。
  void _keepBottomLoopAlive(int epoch) {
    if (!mounted || !_followAutoScroll || epoch != _bottomLockEpoch) return;
    WidgetsBinding.instance.scheduleFrame();
    _ensureBottomLocked();
  }

  /// 内容或视口尺寸变化（图片/Markdown 排版完成、键盘弹出/收起、阶段条展开等）：
  /// 跟随模式下重新锁定底部，保证最新一条始终在视口内。
  bool _onScrollMetricsNotification(ScrollMetricsNotification n) {
    if (!mounted || !_followAutoScroll) return false;
    // 只处理消息列表自身的指标（忽略嵌套横向列表等内部滚动视图）。
    if (n.depth != 0) return false;
    _bottomLockFrames = 0;
    _bottomLockEpoch++;
    _scheduleBottomCheck();
    _ensureBottomLocked();
    return false;
  }

  /// 流式追加时的智能滚动：在底部才跟随；用户上滑后只提示「有新内容」。
  void _maybeAutoScroll() {
    if (!_followAutoScroll) {
      if (!_showJumpToBottom) {
        setState(() => _showJumpToBottom = true);
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _pinBottomOnce());
  }

  /// 用户接管滚动（按下列表 / 向上翻看历史）：无条件立即释放贴底锁定。
  /// 不受距底阈值影响——用户哪怕只上提 10px 也必须停在松手位置。
  void _releaseAutoFollow() {
    if (!_followAutoScroll) return;
    _followAutoScroll = false;
    _bottomLockFrames = 0;
    _bottomLockEpoch++;
  }

  ScrollDirection? _userScrollDir;

  /// v1.8.1：手指按下消息列表的瞬间就无条件释放跟随并终止贴底循环
  /// （不受距底阈值拦截）。若只是原地轻点（位移 <= 8px，未拖动列表），
  /// 松手时仍在底部则恢复跟随——避免点开阶段/思考折叠等消息内按钮把
  /// 自动跟随意外关掉；任何拖动上翻都会保持释放，绝不把用户拉回底部。
  Offset? _listPointerDownAt;
  bool _listPointerMoved = false;

  void _onListPointerDown(PointerDownEvent e) {
    _listPointerDownAt = e.position;
    _listPointerMoved = false;
    _releaseAutoFollow();
  }

  void _onListPointerMove(PointerMoveEvent e) {
    final start = _listPointerDownAt;
    if (start == null) return;
    if ((e.position - start).distance > 8.0) {
      _listPointerMoved = true;
      _releaseAutoFollow();
    }
  }

  void _onListPointerUp(PointerUpEvent e) {
    final wasTap = _listPointerDownAt != null && !_listPointerMoved;
    _listPointerDownAt = null;
    _listPointerMoved = false;
    if (!wasTap || !mounted || !_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    if (!pos.hasContentDimensions || !pos.hasPixels) return;
    final max = pos.maxScrollExtent;
    // max <= 0 表示内容尚未超过一屏（天然处于底部），同样恢复跟随。
    if (max - pos.pixels <= kAiChatFollowResumeThreshold) {
      _followAutoScroll = true;
      _bottomLockFrames = 0;
      _bottomLockEpoch++;
      if (_showJumpToBottom) {
        setState(() => _showJumpToBottom = false);
      }
    }
  }

  void _onListPointerCancel(PointerCancelEvent e) {
    _listPointerDownAt = null;
    _listPointerMoved = false;
  }

  bool _onUserScroll(UserScrollNotification n) {
    if (!mounted || n.depth != 0) return false;
    _userScrollDir = n.direction;
    // forward = 朝历史消息方向滚动（向上翻看）；任何用户滚动都立即退出跟随。
    if (n.direction == ScrollDirection.forward) {
      _releaseAutoFollow();
    }
    return false;
  }

  /// 只有用户主动滑回距底 <= 16px 且松手静止时才恢复自动跟随。
  bool _onScrollEnd(ScrollEndNotification n) {
    if (!mounted || n.depth != 0) return false;
    if (n.dragDetails == null) return false;
    if (_userScrollDir != ScrollDirection.reverse) return false;
    final m = n.metrics;
    if (!m.hasContentDimensions || !m.hasPixels) return false;
    final max = m.maxScrollExtent;
    if (max <= 0) return false;
    if (max - m.pixels <= kAiChatFollowResumeThreshold) {
      _followAutoScroll = true;
      _bottomLockFrames = 0;
      _bottomLockEpoch++;
      if (_showJumpToBottom) {
        setState(() => _showJumpToBottom = false);
      }
    }
    return false;
  }

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients || !mounted) return;
    final pos = _scrollCtrl.position;
    if (pos.maxScrollExtent <= 0 || !pos.hasPixels) return;
    final dist = pos.maxScrollExtent - pos.pixels;
    // 用户主动拖动且离开底部：立即释放贴底锁定；程序化 jumpTo/animateTo 不会进入这里。
    if (pos.userScrollDirection != ScrollDirection.idle &&
        dist > kAiChatFollowResumeThreshold) {
      _releaseAutoFollow();
    }
  }

  void _jumpToBottom() {
    _followAutoScroll = true;
    _bottomLockFrames = 0;
    _bottomLockEpoch++;
    if (_scrollCtrl.hasClients && _scrollCtrl.position.hasContentDimensions) {
      _scrollCtrl
          .animateTo(
            _scrollCtrl.position.maxScrollExtent,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
          )
          .whenComplete(() {
            // 动画结束（或被打断）后再校正一次：期间可能有新内容/图片排版把底部推远。
            if (!mounted || !_followAutoScroll) return;
            _scheduleBottomCheck();
            _ensureBottomLocked();
          });
    } else {
      _ensureBottomLocked();
    }
    if (_showJumpToBottom) {
      setState(() => _showJumpToBottom = false);
    }
  }

  /// 目录「直达顶部」：回到本会话最早的一条。暂停自动跟随，避免图片/流式内容
  /// 又把视图拽回底部；之后发送消息或点「直达最新 / 回到底部」会重新跟随。
  void _jumpToTop() {
    final sc = _scaffoldKey.currentState;
    if (sc != null && sc.isEndDrawerOpen) sc.closeEndDrawer();
    _followAutoScroll = false;
    _bottomLockFrames = 0;
    _bottomLockEpoch++;
    if (_scrollCtrl.hasClients &&
        _scrollCtrl.position.hasContentDimensions &&
        _scrollCtrl.position.hasPixels) {
      _scrollCtrl.animateTo(
        _scrollCtrl.position.minScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
    if (_showJumpToBottom) {
      setState(() => _showJumpToBottom = false);
    }
  }

  /// 目录「直达最新」：收起目录并重新贴底跟随。
  void _jumpToLatest() {
    final sc = _scaffoldKey.currentState;
    if (sc != null && sc.isEndDrawerOpen) sc.closeEndDrawer();
    _scrollToBottom();
  }

  /// 提问目录点击：把下标为 [messageIndex] 的用户消息滚到视口上沿附近。
  ///
  /// 列表是懒加载的（非 reverse）：目标可能在已构建区域之外，此时拿不到它的
  /// BuildContext。先按条目占比估算偏移 jump 过去、等一帧让它构建，再用
  /// [Scrollable.ensureVisible] 精确对齐；反向列表同样由 Scrollable 换算偏移。
  Future<void> _jumpToMessage(int messageIndex) async {
    if (messageIndex < 0 || messageIndex >= _messages.length) return;
    // 目录定位属于用户主动跳转：暂停贴底跟随，避免图片排版/流式追加把视图拉回底部。
    _followAutoScroll = false;
    _bottomLockFrames = 0;
    _bottomLockEpoch++;
    if (_showJumpToBottom) {
      setState(() => _showJumpToBottom = false);
    }
    final sc = _scaffoldKey.currentState;
    if (sc != null && sc.isEndDrawerOpen) sc.closeEndDrawer();
    for (var attempt = 0; attempt < kAiChatJumpAttempts; attempt++) {
      if (!mounted) return;
      if (!_scrollCtrl.hasClients) {
        await WidgetsBinding.instance.endOfFrame;
        continue;
      }
      final pos = _scrollCtrl.position;
      if (!pos.hasContentDimensions || !pos.hasPixels) {
        await WidgetsBinding.instance.endOfFrame;
        continue;
      }
      final targetCtx = _messageKeys[messageIndex]?.currentContext;
      if (targetCtx != null && targetCtx.mounted) {
        try {
          await Scrollable.ensureVisible(
            targetCtx,
            alignment: 0.04,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          );
        } catch (_) {
          // 目标在动画期间被重建/移除时忽略：不打断用户，下一次点击会重新定位。
        }
        return;
      }
      // 目标尚未构建：按条目在列表中的比重估算偏移，先跳到附近让它进入构建范围。
      final max = pos.maxScrollExtent;
      final ratio = messageIndex / _messages.length;
      final approx = (max * ratio).clamp(pos.minScrollExtent, max).toDouble();
      pos.jumpTo(approx);
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  /// 打开右侧「提问目录」（仅用户消息 > 3 条时存在）。
  void _openOutline() {
    if (aiChatOutlineEntries(_messages).length <
        kAiChatOutlineMinUserMessages) {
      return;
    }
    final sc = _scaffoldKey.currentState;
    if (sc == null) return;
    if (sc.isDrawerOpen) sc.closeDrawer();
    sc.openEndDrawer();
  }

  void _onInputChanged() {
    // 让发送按钮的可用状态跟随输入内容刷新。
    if (mounted) setState(() {});
  }

  /// 取出一条消息的工具调用步骤列表（深拷贝为可变 Map 列表）。
  List<Map<String, dynamic>> _messageToolSteps(Map<String, dynamic> msg) {
    final raw = msg['tool_steps'];
    final out = <Map<String, dynamic>>[];
    if (raw is List) {
      for (final e in raw) {
        if (e is Map) out.add(Map<String, dynamic>.from(e));
      }
    }
    return out;
  }

  /// 记录一条阶段过程（去重、最多保留最近 6 条）。调用方需处于 setState 内或之后手动 setState。
  void _addStageDetail(String text) {
    final t = text.trim();
    if (t.isEmpty || _stageDetails.contains(t)) return;
    _stageDetails.add(t);
    if (_stageDetails.length > 6) {
      _stageDetails.removeRange(0, _stageDetails.length - 6);
    }
  }

  /// 解析 SSE 事件中追加的 sources 列表（研究进度/来源事件）；非法或空返回 match=false。
  ({bool match, List<Map<String, dynamic>> sources}) _progressSources(
    dynamic raw,
  ) {
    if (raw is! List) {
      return (match: false, sources: const <Map<String, dynamic>>[]);
    }
    final list = <Map<String, dynamic>>[];
    for (final e in raw) {
      if (e is Map) list.add(Map<String, dynamic>.from(e));
    }
    return (match: list.isNotEmpty, sources: list);
  }

  /// 找到某条助手回复之前最近的一条用户原文，用于「按原文重查」
  String? _previousUserQuery(int msgIndex) {
    for (int j = msgIndex - 1; j >= 0; j--) {
      if (_messages[j]['role'] == 'user')
        return (_messages[j]['content'] ?? '').toString();
    }
    return null;
  }

  Future<void> _send({
    String? text,
    String contextMode = 'auto',
    String? planScene,
    String? constraintOverride,
  }) async {
    final typed = (text ?? _inputCtrl.text).trim();
    if (!aiChatCanSend(
      typed,
      _pendingImages,
      sending: _sending || _batching,
      uploading: _uploadingImage || _extractingDoc,
      hasDocuments: _pendingDocs.isNotEmpty,
    )) {
      return;
    }
    if (!widget.state.isConfigured) {
      setState(() {
        _error = '请先在「我的」页面配置服务器地址与 API Key';
        _errorRetry = null;
      });
      _showErrorSnack(_error!);
      return;
    }
    // 「AI 规划」走独立 /api/ai/plan 流，只发文字目标、不带聊天图片；
    // 其余仍走原 streamAiChat，行为不变。
    // A1：AI 规划场景可能挂在草稿上（只填入了文字，点发送才真正发起请求）。
    final effectivePlanScene =
        planScene ?? (text == null ? _draftPlanScene : null);
    final planning =
        effectivePlanScene != null && effectivePlanScene.isNotEmpty;
    // 先快照再清空，避免请求过程中用户继续选图/移除导致请求内容与气泡不一致。
    final imgs = planning ? <String>[] : List<String>.of(_pendingImages);
    final docs = planning
        ? const <Map<String, dynamic>>[]
        : _pendingDocs
              .map(
                (e) => <String, dynamic>{
                  'name': e['name'] ?? '文档',
                  'text': e['text'] ?? '',
                },
              )
              .toList();
    // v1.8.1 / §10.3：工作模式决定联网/个人数据开关与约束（服务端也会强制校验）。
    final mode = aiChatNormalizeMode(_mode);
    final bool effectiveWebSearch = aiChatEffectiveWebSearch(mode, _webSearch);
    final bool effectivePersonalData = aiChatEffectivePersonalData(
      mode,
      _usePersonalData,
    );
    // 纯模型/直答强制 strict；其余按本轮选择（默认 standard）。
    final effectiveConstraint = aiChatEffectiveConstraint(
      mode,
      constraintOverride ?? _constraintLevel,
    );
    // 上下文档位：仅在用户显式选择且当前模型能力支持时下发；long/max 需用户主动选择。
    String? effectiveTier = aiChatNormalizeContextTier(_contextTier);
    String? tierFallbackHint;
    if (effectiveTier != null &&
        !aiChatContextTierSupported(effectiveTier, _currentModelMaxContext)) {
      // 模型切换后原档位不被支持：不静默改档，回退旧默认预算并在过程明细说明。
      tierFallbackHint = aiChatContextTierUnsupportedHint(
        _contextTier,
        _currentModelMaxContext,
      );
      effectiveTier = null;
    }
    final int? requestHistoryRounds = effectiveTier != null
        ? (aiChatContextTierRounds(effectiveTier) ?? _historyRounds)
        : _historyRounds;
    var content = aiChatMessageText(typed, imgs);
    if (content.isEmpty && docs.isNotEmpty) {
      content = kAiChatDocumentOnlyMessage;
    }

    // §6.2：发送前在设备端做最后一次文本边界检查（聊天文字、文档直读、AI 规划目标）。
    // 命中健康/用药、证件、敏感保单或证件号时直接拦截，不进入发送态、不打开 HTTP 请求。
    final boundaryText = planning
        ? content
        : <String>[
            content,
            ...docs.map((d) => '${d['name'] ?? ''}\n${d['text'] ?? ''}'),
          ].join('\n');
    final boundaryCheck = checkClientOutboundBoundary(boundaryText);
    if (boundaryCheck.blocked) {
      final reason = boundaryCheck.reason ?? '检测到受限内容，已在设备端拦截，不会发往云端模型。';
      setState(() {
        _error = reason;
        _errorRetry = null;
      });
      _showSnack(reason);
      return;
    }

    if (text == null) _inputCtrl.clear();
    setState(() {
      _sending = true;
      _error = null;
      _errorRetry = null;
      // v1.6：新一轮开始——恢复贴底跟随、清空上一轮阶段明细并进入初始阶段。
      _followAutoScroll = true;
      _showJumpToBottom = false;
      _stageDetails.clear();
      if (tierFallbackHint != null) _addStageDetail(tierFallbackHint);
      _phase = planning ? ChatPhase.planning : ChatPhase.thinking;
      _statusHint = planning
          ? '正在结合你的生活数据规划…'
          : (effectiveWebSearch ? '正在联网搜索实时信息…' : '正在思考…');
      // 发送即消费当前草稿的规划场景与附件；模板文本本身仍按普通消息携带可见附件。
      _draftPlanScene = null;
      _draftPlanLabel = null;
      if (!planning) {
        _pendingImages.clear();
        _pendingDocs.clear();
      }
      _messages.add({
        'role': 'user',
        'content': content,
        'images': imgs,
        if (docs.isNotEmpty) 'documents': docs,
        // §10.3：记录本轮请求的约束档位，切档重答与历史回看使用。
        'constraint_level': effectiveConstraint,
      });
      _messages.add({
        'role': 'assistant',
        'content': '',
        '_failed': false,
        'turn_meta': <String, dynamic>{
          'mode': mode,
          'constraint_level': effectiveConstraint,
          'constraint_forced': aiChatConstraintLockedByMode(mode),
        },
      });
    });
    _scrollToBottom();

    // 本轮流式是否失败：失败时保留错误提示并允许重试，不被会话列表刷新清掉。
    bool streamFailed = false;
    // 思考过程耗时：从首个 reasoning 事件计时，到首个正文 delta / done 结束。
    DateTime? reasoningStartedAt;
    int? measuredReasoningMs;
    try {
      _stopped = false;
      _transport = http.Client();
      final stream = planning
          ? widget.state.client.streamAiPlan(
              transport: _transport!,
              goal: content,
              scene: effectivePlanScene,
              conversationId: _conversationId,
            )
          : widget.state.client.streamAiChatWithTurn(
              transport: _transport!,
              conversationId: _conversationId,
              message: content,
              webSearch: effectiveWebSearch,
              usePersonalData: effectivePersonalData,
              contextMode: contextMode,
              images: imgs.isEmpty ? null : imgs,
              contextReportId: widget.contextReportId,
              profileId: _profileId,
              mode: mode,
              documents: docs.isEmpty ? null : docs,
              temperature: _temperature,
              historyRounds: requestHistoryRounds,
              constraintLevel: effectiveConstraint,
              contextTier: effectiveTier,
            );
      await for (final ev in stream) {
        if (!mounted) break;
        final type = ev['type']?.toString();
        if (type == 'meta') {
          _conversationId =
              ev['conversation_id']?.toString() ?? _conversationId;
          final metaDomains = aiChatParseDataDomains(ev['data_domains']);
          final metaPatch = aiTurnMetaPatch(ev);
          final metaSources = _progressSources(ev['sources']);
          if (_messages.isNotEmpty) {
            setState(() {
              if (metaDomains != null) {
                _messages.last['data_domains'] = metaDomains;
                final labels = aiChatDomainLabels(metaDomains);
                if (labels.isNotEmpty)
                  _addStageDetail('已参考：${labels.join(' · ')}');
              }
              if (metaPatch.isNotEmpty) {
                _messages.last['turn_meta'] = aiMergeTurnMeta(
                  _messages.last['turn_meta'],
                  ev,
                );
                final usage = metaPatch['context_usage'];
                if (usage is Map) {
                  // meta 中的用量是预估值；done 会用最终值覆盖。
                  _messages.last['context_usage'] = {
                    ...Map<String, dynamic>.from(usage),
                    'estimated': true,
                  };
                }
              }
              if (metaSources.match) {
                _messages.last['sources'] = metaSources.sources;
              }
            });
          }
        } else if (type == 'status') {
          final hint = ev['message']?.toString();
          final stage = ev['stage']?.toString() ?? '';
          final stagedSources = _progressSources(ev['sources']);
          setState(() {
            _statusHint = hint;
            _phase = aiChatPhaseFromStatus(hint);
            if (stage.startsWith('research_')) {
              // §10.3：深度研究阶段事件（沿用 status + stage 追加字段）。
              _phase = ChatPhase.searching;
            }
            if (hint != null) _addStageDetail(hint);
            if (stagedSources.match && _messages.isNotEmpty) {
              _messages.last['sources'] = stagedSources.sources;
            }
          });
        } else if (type == 'sources' || type == 'research_progress') {
          // 兼容服务端可能单独下发的检索来源/进度事件。
          final stagedSources = _progressSources(ev['sources'] ?? ev['items']);
          setState(() {
            if (stagedSources.match && _messages.isNotEmpty) {
              _messages.last['sources'] = stagedSources.sources;
              _addStageDetail('已检索到 ${stagedSources.sources.length} 条来源');
            }
            final hint = ev['message']?.toString();
            if (hint != null && hint.trim().isNotEmpty) {
              _statusHint = hint;
              _phase = ChatPhase.searching;
              _addStageDetail(hint);
            }
          });
        } else if (type == 'reasoning') {
          // v1.8.1：模型思考过程增量（独立于正文 content，展示在可折叠面板）。
          final delta =
              ev['delta']?.toString() ?? ev['content']?.toString() ?? '';
          if (delta.isNotEmpty) {
            reasoningStartedAt ??= DateTime.now();
            setState(() {
              _statusHint = null;
              _phase = ChatPhase.generating;
              final prev = (_messages.last['reasoning_content'] ?? '')
                  .toString();
              _messages.last['reasoning_content'] = '$prev$delta';
            });
            _maybeAutoScroll();
          }
        } else if (type == 'tool_call') {
          // v1.8.1：Agent 工具调用步骤开始。
          final name = (ev['name'] ?? '').toString().trim();
          setState(() {
            final steps = _messageToolSteps(_messages.last);
            steps.add({
              'name': name,
              'arguments': ev['arguments'],
              'status': 'running',
            });
            _messages.last['tool_steps'] = steps;
            if (name.isNotEmpty) _addStageDetail('调用工具：$name');
          });
          _maybeAutoScroll();
        } else if (type == 'tool_result') {
          // v1.8.1：工具返回结果（ok + summary），回填到对应的调用步骤。
          final name = (ev['name'] ?? '').toString().trim();
          final ok = ev['ok'] != false;
          final summary = (ev['summary'] ?? '').toString();
          setState(() {
            final steps = _messageToolSteps(_messages.last);
            var idx = -1;
            for (var k = steps.length - 1; k >= 0; k--) {
              if (steps[k]['status'] == 'running' &&
                  (steps[k]['name'] ?? '').toString() == name) {
                idx = k;
                break;
              }
            }
            if (idx < 0) {
              for (var k = steps.length - 1; k >= 0; k--) {
                if (steps[k]['status'] == 'running') {
                  idx = k;
                  break;
                }
              }
            }
            if (idx >= 0) {
              steps[idx]['ok'] = ok;
              steps[idx]['status'] = ok ? 'done' : 'error';
              steps[idx]['summary'] = summary;
            } else {
              steps.add({
                'name': name,
                'status': ok ? 'done' : 'error',
                'ok': ok,
                'summary': summary,
              });
            }
            _messages.last['tool_steps'] = steps;
          });
          _maybeAutoScroll();
        } else if (type == 'delta') {
          if (measuredReasoningMs == null && reasoningStartedAt != null) {
            measuredReasoningMs = DateTime.now()
                .difference(reasoningStartedAt)
                .inMilliseconds;
          }
          final delta = ev['content']?.toString() ?? '';
          setState(() {
            _statusHint = null;
            _phase = ChatPhase.generating;
            _messages.last['content'] = '${_messages.last['content']}$delta';
          });
          _maybeAutoScroll();
        } else if (type == 'replace') {
          // 服务端完成金额/日期归一或剥离非法 :::action 后，覆盖已流式显示的草稿
          final replaced = ev['content']?.toString() ?? '';
          setState(() {
            _statusHint = null;
            _phase = ChatPhase.generating;
            _messages.last['content'] = replaced;
          });
          _maybeAutoScroll();
        } else if (type == 'done') {
          _messages.last['id'] = ev['message_id'];
          // v1.8.1：思考过程与耗时（独立字段，不写入正文 content）。
          final doneReasoning = ev['reasoning_content'];
          if (doneReasoning is String && doneReasoning.trim().isNotEmpty) {
            _messages.last['reasoning_content'] = doneReasoning;
          }
          final rawReasoningMs = ev['reasoning_ms'];
          final doneReasoningMs = rawReasoningMs is num
              ? rawReasoningMs.toInt()
              : int.tryParse('${rawReasoningMs ?? ''}');
          final hasReasoning = (_messages.last['reasoning_content'] ?? '')
              .toString()
              .isNotEmpty;
          if (doneReasoningMs == null &&
              measuredReasoningMs == null &&
              reasoningStartedAt != null &&
              hasReasoning) {
            measuredReasoningMs = DateTime.now()
                .difference(reasoningStartedAt)
                .inMilliseconds;
          }
          final finalReasoningMs = doneReasoningMs ?? measuredReasoningMs;
          if (hasReasoning && finalReasoningMs != null) {
            _messages.last['reasoning_ms'] = finalReasoningMs;
          }
          final doneDomains = aiChatParseDataDomains(ev['data_domains']);
          if (doneDomains != null) {
            _messages.last['data_domains'] = doneDomains;
          }
          // 以服务端落库的最终正文为准（兼容旧服务端无 content 字段）
          final finalContent = ev['content']?.toString();
          if (finalContent != null && finalContent.isNotEmpty) {
            _messages.last['content'] = finalContent;
          }
          final rawSources = ev['sources'];
          _messages.last['sources'] = rawSources is List
              ? rawSources
                    .whereType<Map>()
                    .map((e) => Map<String, dynamic>.from(e))
                    .toList()
              : <Map<String, dynamic>>[];
          // §10.3：合并 done 的回合元数据与真实上下文用量（覆盖 meta 预估值）。
          final doneMetaPatch = aiTurnMetaPatch(ev);
          if (doneMetaPatch.isNotEmpty) {
            _messages.last['turn_meta'] = aiMergeTurnMeta(
              _messages.last['turn_meta'],
              ev,
            );
          }
          final doneUsage = doneMetaPatch['context_usage'];
          if (doneUsage is Map) {
            _messages.last['context_usage'] = Map<String, dynamic>.from(
              doneUsage,
            );
          }
          // §10.2 S5：来源卡 citations 与「如何核实」指引（旧服务端无该字段）。
          if (ev.containsKey('citations') && ev['citations'] != null) {
            _messages.last['citations'] = ev['citations'];
          }
          if (ev.containsKey('verification_guidance') &&
              ev['verification_guidance'] != null) {
            _messages.last['verification_guidance'] =
                ev['verification_guidance'];
          }
          // 1.4.7：done 事件带本回合全部操作提案（每条可带自己的 proposal_id）。
          // 兼容旧服务端无 actions 字段：保留正文块解析兜底。
          final rawActions = ev['actions'];
          if (rawActions is List) {
            _messages.last['actions'] = rawActions
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
          }
          // v1.6：服务端若返回结构化追问建议则记录下来（旧服务端无该字段）。
          final rawFollowups = ev['followups'];
          if (rawFollowups is List) {
            final followups = rawFollowups
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toList();
            if (followups.isNotEmpty) _messages.last['followups'] = followups;
          }
          setState(() {
            _statusHint = null;
            _phase = ChatPhase.generating;
            final doneSources = _messages.last['sources'];
            if (doneSources is List && doneSources.isNotEmpty) {
              _addStageDetail('已检索到 ${doneSources.length} 条来源');
            }
            _conversationId =
                ev['conversation_id']?.toString() ?? _conversationId;
            _windowHours =
                (ev['window_hours'] as num?)?.toInt() ?? _windowHours;
            _windowUsed =
                (ev['window_used'] as num?)?.toInt() ??
                (ev['daily_used'] as num?)?.toInt() ??
                _windowUsed;
            _windowLimit =
                (ev['window_limit'] as num?)?.toInt() ??
                (ev['daily_limit'] as num?)?.toInt() ??
                _windowLimit;
          });
          // 收尾时会新增操作行、追问建议、来源与额度提示：跟随模式下贴到最新底部。
          _maybeAutoScroll();
        } else if (type == 'error') {
          streamFailed = true;
          final failedIndex = _messages.length - 1;
          setState(() {
            _error = ev['message']?.toString() ?? 'AI 回复异常';
            _errorRetry = () => _retryFailedMessage(failedIndex);
            _statusHint = null;
            _phase = ChatPhase.thinking;
            _messages.last['_failed'] = true;
            _messages.last['_error'] = _error;
            if ((_messages.last['content'] ?? '').toString().isEmpty) {
              _messages.last['content'] = '（发送失败，请稍后重试）';
            }
          });
          _showErrorSnack(_error!);
        }
      }
      await _saveLocalCache();
      await _loadConversations(clearError: !streamFailed);
    } catch (e) {
      streamFailed = !_stopped;
      if (mounted) {
        final failedIndex = _messages.length - 1;
        setState(() {
          _error = _stopped ? '已停止生成' : e.toString();
          if (!_stopped && failedIndex >= 0) {
            _errorRetry = () => _retryFailedMessage(failedIndex);
          } else if (_stopped) {
            _errorRetry = null;
          }
          if (_messages.isNotEmpty &&
              (_messages.last['content'] ?? '').toString().isEmpty) {
            _messages.last['content'] = _stopped ? '已停止生成' : '（请求未完成：$e）';
          }
          if (!_stopped && _messages.isNotEmpty) {
            _messages.last['_failed'] = true;
            _messages.last['_error'] = e.toString();
          }
        });
        if (!_stopped) _showErrorSnack(_error!);
      }
    } finally {
      _transport?.close();
      _transport = null;
      if (mounted) {
        setState(() {
          _sending = false;
          _statusHint = null;
          _phase = ChatPhase.thinking;
        });
        // 完成后输入区恢复发送按钮、场景 chips 回归，布局会再变一次；贴底或给出新内容提示。
        _maybeAutoScroll();
      }
    }
  }

  void _showSnack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _savePersonalDataPref(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kAiChatPersonalDataPrefsKey, enabled);
    } catch (_) {}
  }

  /// v1.8.1：切换工作模式并持久化到本地偏好。
  Future<void> _setMode(String mode) async {
    if (_sending || _batching) return;
    final next = aiChatNormalizeMode(mode);
    if (next == _mode) return;
    setState(() => _mode = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kAiChatModePrefsKey, next);
    } catch (_) {}
  }

  /// v1.8.1：选中模型 Profile 并持久化（null = 跟随服务端默认模型）。
  Future<void> _selectProfile(String? id) async {
    final clean = (id ?? '').trim();
    final next = clean.isEmpty ? null : clean;
    setState(() {
      if (next != _profileId) {
        // A2：切换成员（模型 Profile）后旧成员的解析/上传回调全部失效，
        // 未发送的附件与文字属于旧成员草稿，不能带入新成员会话；
        // 在途的刷新/读会话回包也作废。
        _conversationEpoch++;
        _loading = false;
        _invalidateDraftAttachments();
        _clearDraftTextForScopeChange();
        _profileId = next;
      }
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      if (next == null) {
        await prefs.remove(kAiChatProfilePrefsKey);
      } else {
        await prefs.setString(kAiChatProfilePrefsKey, next);
      }
    } catch (_) {}
  }

  /// 当前模型 Profile 的展示名；未加载到列表时回退「默认模型」。
  String get _currentModelLabel {
    for (final p in _models) {
      if ((p['id'] ?? '').toString() == _profileId) {
        return aiChatModelProfileName(p);
      }
    }
    return '默认模型';
  }

  /// 当前模型 Profile 的上下文上限（tokens）；未知返回 null。
  int? get _currentModelMaxContext {
    for (final p in _models) {
      if ((p['id'] ?? '').toString() == _profileId) {
        return aiChatModelMaxContext(p);
      }
    }
    return null;
  }

  /// §10.3：切换本轮约束档位并持久化（纯模型锁定严格，不写入无效选择）。
  Future<void> _setConstraint(String level) async {
    if (_sending || _batching || _constraintLocked) return;
    final next = aiChatNormalizeConstraint(level);
    if (next == _constraintLevel) return;
    setState(() => _constraintLevel = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kAiChatConstraintPrefsKey, next);
    } catch (_) {}
  }

  /// 纯模型/直答时约束强制严格，选择器锁定。
  bool get _constraintLocked => aiChatConstraintLockedByMode(_mode);

  /// §10.3：切换上下文档位（需用户显式选择；当前模型不支持的档位不生效）。
  Future<void> _setContextTier(String? tier) async {
    final next = aiChatNormalizeContextTier(tier);
    if (next != null &&
        !aiChatContextTierSupported(next, _currentModelMaxContext)) {
      _showSnack(
        aiChatContextTierUnsupportedHint(next, _currentModelMaxContext),
      );
      return;
    }
    setState(() {
      _contextTier = next;
      if (next != null) {
        final rounds = aiChatContextTierRounds(next);
        if (rounds != null) _historyRounds = rounds;
      }
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      if (next == null) {
        await prefs.remove(kAiChatContextTierPrefsKey);
      } else {
        await prefs.setString(kAiChatContextTierPrefsKey, next);
        final rounds = aiChatContextTierRounds(next);
        if (rounds != null) {
          await prefs.setInt(kAiChatHistoryRoundsPrefsKey, rounds);
        }
      }
    } catch (_) {}
  }

  /// 模型选择底部面板：返回选中的 profile id；
  /// 空模型列表时返回 ''（表示跟随服务端默认模型）；取消返回 null。
  Future<String?> _showModelPicker() async {
    if (_sending || _batching) return null;
    final selected = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final sheetCs = Theme.of(ctx).colorScheme;
        final tt = Theme.of(ctx).textTheme;
        final hasModels = _models.isNotEmpty;
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.7,
            ),
            child: Column(
              key: const ValueKey('ai-model-sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                  child: Row(
                    children: [
                      Text(
                        '选择模型',
                        style: tt.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      if (_memberByok)
                        Text(
                          '使用个人模型配置',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: sheetCs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                if (!hasModels)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                    child: Column(
                      children: [
                        ListTile(
                          key: const ValueKey('ai-model-option-default'),
                          leading: Icon(
                            Icons.memory_rounded,
                            color: sheetCs.primary,
                          ),
                          title: const Text('默认模型'),
                          subtitle: const Text('跟随服务端配置（未获取到可用模型列表）'),
                          trailing: _profileId == null
                              ? Icon(
                                  Icons.check_rounded,
                                  color: sheetCs.primary,
                                )
                              : null,
                          onTap: () => Navigator.pop(ctx, ''),
                        ),
                      ],
                    ),
                  )
                else
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.only(bottom: 8),
                      children: [
                        for (final p in _models)
                          Builder(
                            builder: (_) {
                              final id = (p['id'] ?? '').toString().trim();
                              if (id.isEmpty) return const SizedBox.shrink();
                              final isSelected = id == _profileId;
                              final hint = aiChatModelCapabilityHint(p);
                              return ListTile(
                                key: ValueKey('ai-model-option-$id'),
                                leading: Icon(
                                  Icons.memory_rounded,
                                  color: isSelected
                                      ? sheetCs.primary
                                      : sheetCs.onSurfaceVariant,
                                ),
                                title: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        aiChatModelProfileName(p),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontWeight: isSelected
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                    if (p['is_default'] == true) ...[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: sheetCs.primaryContainer,
                                          borderRadius: BorderRadius.circular(
                                            6,
                                          ),
                                        ),
                                        child: Text(
                                          '默认',
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            color: sheetCs.onPrimaryContainer,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                subtitle: hint.isEmpty ? null : Text(hint),
                                trailing: isSelected
                                    ? Icon(
                                        Icons.check_rounded,
                                        color: sheetCs.primary,
                                      )
                                    : null,
                                onTap: () => Navigator.pop(ctx, id),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted || selected == null) return null;
    if (selected.isEmpty) {
      await _selectProfile(null);
    } else {
      await _selectProfile(selected);
    }
    return selected;
  }

  /// v1.8.1：换个模型重新生成——先选模型，再用选中的 profile_id 重发上一条用户原文
  /// （与普通重新生成一致，会在会话末尾追加新一轮）。
  Future<void> _regenerateWithModel(int msgIndex) async {
    if (_sending || _batching || _uploadingImage) return;
    final q = _previousUserQuery(msgIndex);
    if (q == null || q.trim().isEmpty) return;
    final picked = await _showModelPicker();
    if (picked == null || !mounted) return;
    await _send(text: q.trim());
  }

  /// §10.3.2：切档重答——用同一个问题按新约束档位重新发送，不清空输入框草稿。
  Future<void> _regenerateWithConstraint(int msgIndex) async {
    if (_sending || _batching || _uploadingImage) return;
    final q = _previousUserQuery(msgIndex);
    if (q == null || q.trim().isEmpty) return;
    final current = aiChatEffectiveConstraint(_mode, _constraintLevel);
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final tt = Theme.of(ctx).textTheme;
        return SafeArea(
          top: false,
          child: Column(
            key: const ValueKey('ai-reconstraint-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Text(
                  '按档位重答',
                  style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  kAiChatConstraintSafetyNote,
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ),
              for (final level in kAiChatConstraintLevels)
                ListTile(
                  key: ValueKey('ai-reconstraint-$level'),
                  dense: true,
                  leading: Icon(
                    level == current
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: level == current ? cs.primary : cs.onSurfaceVariant,
                  ),
                  title: Text(
                    '${aiChatConstraintLabel(level)}${level == current ? '（当前）' : ''}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    aiChatConstraintDescription(level),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  onTap: () => Navigator.of(ctx).pop(level),
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    if (picked == null || !mounted) return;
    if (aiChatConstraintLockedByMode(_mode) &&
        picked != kAiChatConstraintStrict) {
      _showSnack('纯模型模式约束固定为严格');
      return;
    }
    await _send(text: q.trim(), constraintOverride: picked);
  }

  /// 移除待发送文档。
  void _removePendingDoc(int index) {
    if (_sending || _extractingDoc) return;
    if (index < 0 || index >= _pendingDocs.length) return;
    setState(() => _pendingDocs.removeAt(index));
  }

  /// 解析文档输入并加入待发送列表：文本/链接都先经 `POST /api/ai/extract` 提取纯文本。
  Future<void> _addDocumentFromInput(_AiDocumentInput input) async {
    if (_pendingDocs.length >= kAiChatMaxDocuments) {
      _showSnack('最多添加 $kAiChatMaxDocuments 份文档');
      return;
    }
    if (!widget.state.isConfigured) {
      setState(() {
        _error = '请先在「我的」页面配置服务器地址与 API Key';
        _errorRetry = null;
      });
      return;
    }
    // A2：本次解析绑定草稿代际 + 成员 + 会话 + 任务序号；任何一项变化旧回调即失效。
    final taskId = ++_docTaskSeq;
    final token = _mintDraftToken(taskId);
    bool live() => _isDocTokenCurrent(token);
    setState(() => _activeDocTaskId = taskId);
    try {
      final res = await widget.state.client.extractAiDocument(
        url: input.url,
        text: input.text,
        filename: input.filename,
      );
      if (!live()) return;
      final title = (res['title'] ?? '').toString().trim();
      var text = (res['text'] ?? '').toString();
      final isUrl = input.url != null && input.url!.trim().isNotEmpty;
      if (!isUrl && text.trim().isEmpty) {
        // 旧服务端/解析失败兜底：直接使用用户粘贴的原文。
        text = input.text ?? '';
      }
      if (text.trim().isEmpty) {
        throw StateError(isUrl ? '未能从链接提取到正文' : '文档内容为空');
      }
      final fallbackName = isUrl
          ? input.url!.trim()
          : ((input.filename ?? '').trim().isNotEmpty
                ? input.filename!.trim()
                : '粘贴文本');
      var name = title.isNotEmpty ? title : fallbackName;
      if (name.length > 80) name = name.substring(0, 80);
      if (!live()) return;
      if (_pendingDocs.length >= kAiChatMaxDocuments) {
        _showSnack('最多添加 $kAiChatMaxDocuments 份文档');
        return;
      }
      setState(() {
        _pendingDocs.add({'name': name, 'text': text});
        // 规划流不接收附件：加入文档后回到普通对话草稿。
        _draftPlanScene = null;
        _draftPlanLabel = null;
      });
    } catch (e) {
      // 已取消 / 已切换 / 已新建后的旧失败不得再提示，更不能清掉新任务的忙碌态。
      if (live()) _showSnack('文档解析失败：$e');
    } finally {
      if (live()) setState(() => _activeDocTaskId = 0);
    }
  }

  /// 文档来源面板：粘贴文本 / 粘贴网页链接。
  Future<void> _showDocumentSourceSheet() async {
    if (_sending || _extractingDoc) return;
    if (_pendingDocs.length >= kAiChatMaxDocuments) {
      _showSnack('最多添加 $kAiChatMaxDocuments 份文档');
      return;
    }
    final kind = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const ValueKey('ai-doc-source-text'),
              leading: const Icon(Icons.text_snippet_outlined),
              title: const Text('粘贴文本'),
              subtitle: const Text('粘贴 PDF 提取文本 / TXT / CSV / Markdown 内容'),
              onTap: () => Navigator.pop(ctx, 'text'),
            ),
            ListTile(
              key: const ValueKey('ai-doc-source-url'),
              leading: const Icon(Icons.link_rounded),
              title: const Text('粘贴网页链接'),
              subtitle: const Text('抓取网页正文并提取纯文本'),
              onTap: () => Navigator.pop(ctx, 'url'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (kind == null || !mounted) return;
    final input = await showDialog<_AiDocumentInput>(
      context: context,
      builder: (_) => _AiDocumentInputDialog(isUrl: kind == 'url'),
    );
    if (input == null || !mounted) return;
    await _addDocumentFromInput(input);
  }

  /// 「＋」面板：带文字分组的附件入口、场景模板（只填草稿）与全局搜索单列入口。
  Future<void> _showPlusPanel() async {
    if (_sending || _uploadingImage || _extractingDoc) {
      return;
    }
    final canAddImage = aiChatRemainingImageSlots(_pendingImages.length) > 0;
    final canAddDoc = _pendingDocs.length < kAiChatMaxDocuments;
    if (!canAddImage && !canAddDoc) {
      _showSnack('最多添加 $kAiChatMaxImages 张图片、$kAiChatMaxDocuments 份文档');
      return;
    }
    if (!widget.state.isConfigured) {
      setState(() {
        _error = '请先在「我的」页面配置服务器地址与 API Key';
        _errorRetry = null;
      });
      return;
    }
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final tt = Theme.of(ctx).textTheme;
        Widget groupTitle(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 2),
          child: Text(
            text,
            style: tt.labelMedium?.copyWith(
              color: cs.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
        );
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              key: const ValueKey('ai-plus-panel'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                groupTitle('添加附件'),
                ListTile(
                  key: const ValueKey('ai-attach-camera'),
                  dense: true,
                  leading: const Icon(Icons.photo_camera_outlined),
                  title: const Text('拍照'),
                  enabled: canAddImage,
                  onTap: canAddImage
                      ? () => Navigator.pop(ctx, 'camera')
                      : null,
                ),
                ListTile(
                  key: const ValueKey('ai-attach-gallery'),
                  dense: true,
                  leading: const Icon(Icons.photo_library_outlined),
                  title: const Text('相册'),
                  enabled: canAddImage,
                  onTap: canAddImage
                      ? () => Navigator.pop(ctx, 'gallery')
                      : null,
                ),
                ListTile(
                  key: const ValueKey('ai-attach-doc'),
                  dense: true,
                  leading: const Icon(Icons.description_outlined),
                  title: const Text('链接或粘贴文档'),
                  subtitle: const Text('PDF / TXT / CSV / Markdown 文本或网页链接'),
                  enabled: canAddDoc,
                  onTap: canAddDoc ? () => Navigator.pop(ctx, 'doc') : null,
                ),
                const Divider(height: 12),
                groupTitle('场景 · 只填入草稿，点发送才发出'),
                Padding(
                  key: const ValueKey('ai-scene-chips'),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (int i = 0; i < kChatSceneChips.length; i++)
                        ActionChip(
                          key: ValueKey('ai-scene-chip-$i'),
                          avatar: Icon(
                            kChatSceneChips[i].icon,
                            size: 15,
                            color: cs.primary,
                          ),
                          label: Text(
                            kChatSceneChips[i].label,
                            style: const TextStyle(fontSize: 12.5),
                          ),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          onPressed: () => Navigator.pop(ctx, 'scene:$i'),
                        ),
                    ],
                  ),
                ),
                const Divider(height: 12),
                groupTitle('本地功能'),
                ListTile(
                  key: const ValueKey('ai-open-global-search'),
                  dense: true,
                  leading: const Icon(Icons.search_rounded),
                  title: const Text('全局搜索'),
                  subtitle: const Text('搜索本机已授权数据（账本、待办、备忘等）'),
                  trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                  onTap: () => Navigator.pop(ctx, 'search'),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    if (picked == null) {
      _requestInputFocus();
      return;
    }
    if (picked == 'camera') {
      await _pickAndUploadImage(ImageSource.camera);
    } else if (picked == 'gallery') {
      await _pickAndUploadImage(ImageSource.gallery);
    } else if (picked == 'doc') {
      await _showDocumentSourceSheet();
    } else if (picked == 'search') {
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => GlobalSearchPage(state: widget.state),
        ),
      );
    } else if (picked.startsWith('scene:')) {
      final i = int.tryParse(picked.substring(6));
      if (i != null && i >= 0 && i < kChatSceneChips.length) {
        await _applyDraftTemplate(kChatSceneChips[i].prompt);
      }
    }
    _requestInputFocus();
  }

  /// 选图 → 压缩约束下读取 → 大小校验 → 上传 → 写入待发送缩略图列表。
  Future<void> _pickAndUploadImage(ImageSource source) async {
    if (_sending || _uploadingImage) {
      return;
    }
    if (aiChatRemainingImageSlots(_pendingImages.length) <= 0) {
      _showSnack('最多添加 $kAiChatMaxImages 张图片');
      return;
    }
    if (!widget.state.isConfigured) {
      setState(() {
        _error = '请先在「我的」页面配置服务器地址与 API Key';
        _errorRetry = null;
      });
      return;
    }
    // A2：图片任务同样绑定草稿代际 + 成员 + 会话 + 任务序号。
    final taskId = ++_imageTaskSeq;
    final token = _mintDraftToken(taskId);
    bool live() => _isImageTokenCurrent(token);
    setState(() => _activeImageTaskId = taskId);
    try {
      XFile? file;
      try {
        file = await _imagePicker.pickImage(
          source: source,
          maxWidth: 1280,
          maxHeight: 1280,
          imageQuality: 70,
        );
      } catch (e) {
        if (live()) _showSnack('选择图片失败：$e');
        return;
      }
      if (file == null || !live()) {
        return;
      }
      if (aiChatRemainingImageSlots(_pendingImages.length) <= 0) {
        _showSnack('最多添加 $kAiChatMaxImages 张图片');
        return;
      }
      Uint8List bytes;
      try {
        bytes = await file.readAsBytes();
      } catch (e) {
        if (live()) _showSnack('读取图片失败：$e');
        return;
      }
      if (!live()) {
        return;
      }
      if (bytes.isEmpty) {
        _showSnack('图片内容为空，请换一张重试');
        return;
      }
      if (bytes.length > kAiChatMaxImageBytes) {
        _showSnack('图片超过 2MB，请换一张或裁剪后重试');
        return;
      }
      final name = file.name.isNotEmpty ? file.name : file.path;
      final mime = aiChatImageMime(name);
      // §6.2：聊天图片先在本机 OCR 判定；OCR 不可用 / 未识别到文字 / 命中敏感内容时
      // 一律不上传云端（fail-closed），提示用户移除图片后手动描述。
      VisionPreprocessResult pre;
      try {
        pre = await _visionPreprocess.processBytes(
          bytes,
          name: name,
          mimeType: mime,
          filePath: file.path,
          ocr: true,
        );
      } on VisionPreprocessException catch (e) {
        if (live()) _showSnack('读取图片失败：${e.message}');
        return;
      }
      if (!live()) {
        return;
      }
      final boundary = checkClientImageForCloud(
        ocrText: pre.ocrHint,
        localOcrError: pre.ocrError,
      );
      if (boundary.blocked) {
        _showSnack(boundary.reason ?? '图片未通过本机隐私检查，不会上传云端模型。');
        return;
      }
      final res = await widget.state.client.uploadImage(
        base64Encode(pre.bytes),
        mime: pre.mimeType,
      );
      if (!live()) {
        return;
      }
      final url = (res['url'] ?? '').toString().trim();
      if (url.isEmpty) {
        throw StateError('服务器未返回图片地址');
      }
      if (aiChatRemainingImageSlots(_pendingImages.length) <= 0) {
        _showSnack('最多添加 $kAiChatMaxImages 张图片');
        return;
      }
      // 只有通过本机 OCR 边界判定的图片地址才登记为可发送；未登记地址会被
      // streamAiChat 拒绝，防止任何绕过上传前门禁的图片进入模型请求。
      widget.state.client.markChatImageLocallyVerified(url);
      setState(() {
        _pendingImages.add(url);
        // 规划流不接收附件：加入图片后回到普通对话草稿。
        _draftPlanScene = null;
        _draftPlanLabel = null;
      });
    } catch (e) {
      if (live()) {
        _showSnack('图片上传失败：$e');
      }
    } finally {
      // 只有仍是当前活跃任务时才清忙碌态；取消/新建/切换后的旧回调不得覆盖新任务。
      if (live()) {
        setState(() => _activeImageTaskId = 0);
      }
    }
  }

  void _removePendingImage(int index) {
    if (_sending || _uploadingImage) {
      return;
    }
    if (index < 0 || index >= _pendingImages.length) {
      return;
    }
    setState(() => _pendingImages.removeAt(index));
  }

  /// 点击气泡缩略图/大图：全屏 InteractiveViewer 查看并支持双指缩放。
  void _openImagePreview(String relativeUrl) {
    final client = widget.state.client;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            title: const Text('图片预览'),
          ),
          body: Center(
            child: InteractiveViewer(
              minScale: 0.5,
              maxScale: 4,
              child: Image.network(
                client.absoluteUrl(relativeUrl),
                headers: client.assetHeaders,
                fit: BoxFit.contain,
                loadingBuilder: (ctx, child, progress) {
                  if (progress == null) {
                    return child;
                  }
                  return const SizedBox(
                    width: 32,
                    height: 32,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  );
                },
                errorBuilder: (context, error, stackTrace) => const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white54,
                      size: 48,
                    ),
                    SizedBox(height: 8),
                    Text('图片加载失败', style: TextStyle(color: Colors.white70)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  ChatHistorySnapshot _historySnapshot() => ChatHistorySnapshot(
    conversations: _conversations,
    localTitles: _localTitles,
    pinnedIds: _pinnedConvs,
  );

  Future<void> _persistLocalTitles() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        kAiChatLocalTitlesPrefsKey,
        jsonEncode(_localTitles),
      );
    } catch (_) {}
  }

  Future<void> _persistPinnedConvs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        kAiChatPinnedConvsPrefsKey,
        jsonEncode(_pinnedConvs),
      );
    } catch (_) {}
  }

  /// 本地重命名：后端暂无重命名接口，标题覆盖持久化在本机（仅影响本机展示）。
  Future<ChatHistorySnapshot> _renameConversationLocal(
    String id,
    String title,
  ) async {
    final t = title.trim();
    if (t.isNotEmpty) {
      _localTitles[id] = t;
      await _persistLocalTitles();
      if (mounted) setState(() {});
    }
    return _historySnapshot();
  }

  /// 本地置顶：最新置顶的排最上面；后端按时间倒序返回，本地再按置顶顺序优先展示。
  Future<ChatHistorySnapshot> _togglePinnedLocal(String id) async {
    if (_pinnedConvs.contains(id)) {
      _pinnedConvs.remove(id);
    } else {
      _pinnedConvs.insert(0, id);
    }
    await _persistPinnedConvs();
    if (mounted) setState(() {});
    return _historySnapshot();
  }

  /// 删除会话：调用已有 DELETE 接口，成功后同步本地列表/本地覆盖/置顶并返回新快照。
  Future<ChatHistorySnapshot> _deleteConversationLocal(String id) async {
    await widget.state.client.deleteAiConversation(id);
    if (!mounted) return _historySnapshot();
    setState(() {
      _conversations.removeWhere((c) => aiChatConversationId(c) == id);
      _localTitles.remove(id);
      _pinnedConvs.remove(id);
    });
    await _persistLocalTitles();
    await _persistPinnedConvs();
    if (id == _conversationId) _startNewConversation();
    return _historySnapshot();
  }

  void _showHistorySheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.72,
          child: ChatHistorySheet(
            initial: _historySnapshot(),
            currentConversationId: _conversationId,
            onNewConversation: _startNewConversation,
            onOpen: _openConversation,
            onDelete: _deleteConversationLocal,
            onRename: _renameConversationLocal,
            onTogglePin: _togglePinnedLocal,
          ),
        ),
      ),
    );
  }

  // ---- v1.6：额度设置 / 消息操作 / 场景输入 ----

  void _showChatSettingsSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ChatSettingsSheet(
        webSearch: _webSearch,
        usePersonalData: _usePersonalData,
        docMode: _docMode,
        onWebSearchChanged: (v) async {
          setState(() => _webSearch = v);
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setBool(kAiChatWebSearchPrefsKey, v);
          } catch (_) {}
        },
        onPersonalDataChanged: (v) {
          setState(() => _usePersonalData = v);
          _savePersonalDataPref(v);
        },
        onDocModeChanged: (v) async {
          setState(() => _docMode = v);
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setBool(kAiChatDocModePrefsKey, v);
          } catch (_) {}
        },
        onOpenModelSettings: () {
          Navigator.pop(ctx);
          _openSettings();
        },
        temperature: _temperature,
        historyRounds: _historyRounds,
        onTemperatureChanged: (v) async {
          setState(() => _temperature = v);
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setDouble(kAiChatTemperaturePrefsKey, v);
          } catch (_) {}
        },
        onHistoryRoundsChanged: (v) async {
          setState(() => _historyRounds = v);
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setInt(kAiChatHistoryRoundsPrefsKey, v);
          } catch (_) {}
        },
        onOpenPersona: () {
          Navigator.pop(ctx);
          _openPersonaSettings();
        },
      ),
    );
  }

  void _copyMessage(String text) {
    Clipboard.setData(ClipboardData(text: text));
    _showSnack('已复制消息内容');
  }

  /// 重新生成：取该条回复之前最近的一条用户原文重发（走现有 stream 契约）。
  void _regenerate(int msgIndex) {
    if (_sending || _batching) return;
    final q = _previousUserQuery(msgIndex);
    if (q == null || q.trim().isEmpty) return;
    _send(text: q.trim());
  }

  /// 重试一条失败的助手回复：移除失败气泡与其对应的用户气泡后用同一原文重发，
  /// 不重复添加用户消息、不清空/改写输入框草稿。
  Future<void> _retryFailedMessage(int msgIndex) async {
    if (_sending || _batching || _uploadingImage) return;
    if (msgIndex < 0 || msgIndex >= _messages.length) return;
    final failed = _messages[msgIndex];
    if (failed['role'] != 'assistant' || failed['_failed'] != true) return;
    int userIndex = -1;
    for (int j = msgIndex - 1; j >= 0; j--) {
      if (_messages[j]['role'] == 'user') {
        userIndex = j;
        break;
      }
    }
    if (userIndex < 0) return;
    final query = (_messages[userIndex]['content'] ?? '').toString().trim();
    if (query.isEmpty) return;
    // 先同步移除失败的一轮，再调用 _send；_sending 在 _send 同步段立即置位，
    // 因此连点重试也只会真正发送一次。
    setState(() {
      _messages.removeRange(userIndex, msgIndex + 1);
      _error = null;
      _errorRetry = null;
    });
    await _send(text: query);
  }

  /// 引用到输入框：把消息正文以 Markdown 引用块（> 前缀）带进输入框，光标移到末尾。
  void _quoteMessage(String text) {
    final clipped = text.length > 600 ? text.substring(0, 600) : text;
    final quoted = clipped
        .split('\n')
        .map((l) => l.trim().isEmpty ? '>' : '> $l')
        .join('\n');
    final existing = _inputCtrl.text;
    final prefix = existing.trim().isEmpty ? '' : '${existing.trimRight()}\n\n';
    _inputCtrl.text = '$prefix$quoted\n\n';
    _inputCtrl.selection = TextSelection.collapsed(
      offset: _inputCtrl.text.length,
    );
    _inputFocus.requestFocus();
    if (mounted) setState(() {});
    _showSnack('已引用到输入框');
  }

  String _feedbackKeyFor(int msgIndex) {
    if (msgIndex < 0 || msgIndex >= _messages.length) return '';
    return aiChatFeedbackKey(
      conversationId: _conversationId,
      message: _messages[msgIndex],
      index: msgIndex,
    );
  }

  /// 赞/踩：后端暂无反馈接口，仅本地记录（同键再点取消）。
  void _toggleFeedback(int msgIndex, String value) {
    final key = _feedbackKeyFor(msgIndex);
    if (key.isEmpty) return;
    setState(() {
      if (_feedback[key] == value) {
        _feedback.remove(key);
      } else {
        _feedback[key] = value;
      }
    });
    _saveFeedbackPref();
  }

  Future<void> _saveFeedbackPref() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kAiChatFeedbackPrefsKey, jsonEncode(_feedback));
    } catch (_) {}
  }

  String _stripActionBlock(String raw) {
    return aiChatStripActionBlocks(raw);
  }

  /// 与错误信息相关的「去设置」引导：仅当提示未配置大模型 / API Key 失效时出现。
  bool _errorNeedsSettingsGuide(String message) =>
      message.contains('未配置') || message.contains('API Key');

  void _showErrorSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        action: _errorNeedsSettingsGuide(message)
            ? SnackBarAction(label: '去设置', onPressed: _openSettings)
            : null,
      ),
    );
  }

  /// 打开 AI 助手设置页；返回后刷新会话列表（以拿到最新的 llm_configured / model）。
  Future<void> _openSettings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => AiSettingsPage(client: widget.state.client),
      ),
    );
    if (!mounted) return;
    await _loadConversations();
    await _loadModels();
  }

  /// 左侧会话抽屉底部「AI 人设与记忆」：打开人设与记忆设置页（仅本人可见）。
  Future<void> _openPersonaSettings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PersonaSettingsPage(client: widget.state.client),
      ),
    );
  }

  Future<void> _openSourceUrl(String raw) async {
    final uri = Uri.tryParse(raw);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('来源链接无效')));
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('无法打开来源链接')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('无法打开来源链接')));
      }
    }
  }

  /// 助手消息下方的证据来源列表：默认折叠，展开后显示「来源 [n] 标题 · 日期」，点击打开原文
  Widget _buildSourcesSection(int msgIdx) {
    final m = _messages[msgIdx];
    final cards = aiParseSourceCards(
      m['sources'],
      rawCitations: m['citations'],
    );
    final query = _previousUserQuery(msgIdx) ?? '';
    final guidance = aiResolveVerificationGuidance(
      query: query,
      cards: cards,
      serverGuidance: m['verification_guidance'],
    );
    final showGuidance = guidance != null && !guidance.isEmpty;
    if (cards.isEmpty && !showGuidance) return const SizedBox.shrink();
    final expanded = _expandedSources.contains(msgIdx);
    final cs = Theme.of(context).colorScheme;
    final crossNotes = aiSourceCrossNotes(cards);
    final reliableCount = cards.where((c) => c.isReliable).length;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (cards.isNotEmpty)
            InkWell(
              onTap: () => setState(() {
                if (expanded) {
                  _expandedSources.remove(msgIdx);
                } else {
                  _expandedSources.add(msgIdx);
                }
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.link, size: 15, color: cs.primary),
                    const SizedBox(width: 4),
                    Text(
                      '来源（${cards.length}${reliableCount > 0 ? ' · 已核实 $reliableCount' : ''}）',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: cs.primary,
                    ),
                  ],
                ),
              ),
            ),
          if (cards.isNotEmpty && expanded)
            Container(
              key: ValueKey('ai-sources-section-$msgIdx'),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final c in cards) _buildSourceCard(c),
                  if (crossNotes.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        crossNotes.join('；'),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          if (showGuidance)
            Container(
              key: ValueKey('ai-verification-guidance-$msgIdx'),
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: cs.tertiaryContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: cs.tertiary.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.fact_check_outlined,
                        size: 15,
                        color: cs.tertiary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        guidance.missingReliableEvidence
                            ? '缺少可靠证据 · 如何核实'
                            : '如何核实',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurface,
                        ),
                      ),
                    ],
                  ),
                  if (guidance.note.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        guidance.note,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ),
                  for (final step in guidance.steps)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        '· $step',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSourceCard(AiSourceCard c) {
    final cs = Theme.of(context).colorScheme;
    final status = c.verificationStatus;
    final verified = status == 'verified';
    final stale = status == 'stale' || status == 'expired';
    final color = verified ? cs.primary : (stale ? cs.error : cs.tertiary);
    final meta = <String>[
      if (c.source.isNotEmpty) c.source else if (c.domain.isNotEmpty) c.domain,
      aiSourceCategoryLabel(c.category),
      aiSourceDateText(c.publishedAt, withPrefix: false),
    ].where((e) => e.trim().isNotEmpty).toList();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: InkWell(
                  key: ValueKey('ai-source-card-${c.index}'),
                  onTap: c.url.isEmpty ? null : () => _openSourceUrl(c.url),
                  child: Text(
                    '[${c.index}] ${c.title.isEmpty ? c.url : c.title}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.url.isEmpty ? cs.onSurface : cs.primary,
                      decoration: c.url.isEmpty
                          ? null
                          : TextDecoration.underline,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                key: ValueKey('ai-source-verify-${c.index}'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  aiSourceVerificationLabel(status),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
          if (meta.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                meta.join(' · '),
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ),
          if (c.verificationNote.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                c.verificationNote,
                style: TextStyle(
                  fontSize: 11,
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// §10.3 回合元数据行：本轮模式/约束/工具/联网/个人数据 + 上下文用量 + 切档重答。
  Widget _buildTurnMetaRow(
    int i,
    Map<String, dynamic> m, {
    required bool streaming,
    required bool hasPrevQuery,
    required bool busy,
  }) {
    if (streaming) return const SizedBox.shrink();
    final rawMeta = m['turn_meta'];
    final meta = AiTurnMeta.fromPatch(rawMeta);
    final usageRaw = rawMeta is Map ? rawMeta['context_usage'] : null;
    final usage =
        aiParseContextUsage(usageRaw) ??
        aiEstimateContextUsage(
          _messages.take(i + 1).toList(),
          rounds: aiChatContextTierRounds(_contextTier) ?? _historyRounds,
          tier: _contextTier,
          maxContext: _currentModelMaxContext,
        );
    final summary = meta.isEmpty
        ? ''
        : aiTurnMetaSummary(meta, requestedMode: _mode);
    final usageText = aiContextUsageText(usage);
    final pureNotice = aiInputDisclosureNotice(meta.resolvedMode ?? meta.mode);
    if (summary.isEmpty && usageText.isEmpty && pureNotice.isEmpty) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('ai-turn-meta-$i'),
      padding: const EdgeInsets.only(top: 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                if (summary.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 0,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      summary,
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.25,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (usageText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: 5),
                    child: Text(
                      usageText,
                      key: ValueKey('ai-context-usage-$i'),
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.25,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (hasPrevQuery && !aiChatConstraintLockedByMode(_mode))
                  InkWell(
                    key: ValueKey('ai-reconstraint-$i'),
                    onTap: busy ? null : () => _regenerateWithConstraint(i),
                    child: Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text(
                        '切档重答',
                        style: TextStyle(
                          fontSize: 10.5,
                          height: 1.25,
                          fontWeight: FontWeight.w600,
                          color: busy ? cs.onSurfaceVariant : cs.primary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (pureNotice.isNotEmpty)
            Text(
              pureNotice,
              key: ValueKey('ai-pure-disclosure-$i'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                color: cs.onSurfaceVariant,
                height: 1.25,
              ),
            ),
        ],
      ),
    );
  }

  /// 助手消息下方的小胶囊：已参考：本月账本 · 待办 · 考试（全部 label 自动换行）。
  Widget _buildDataDomainsSection(Map<String, dynamic> msg) {
    final text = aiChatReferenceText(msg['data_domains']);
    if (text.isEmpty) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: cs.primary.withValues(alpha: 0.25)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(Icons.dataset_outlined, size: 13, color: cs.primary),
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                text,
                style: TextStyle(fontSize: 11, color: cs.primary, height: 1.35),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 用户气泡里的图片缩略图（约 120×120，点击全屏预览）。
  Widget _buildMessageImage(String relativeUrl) {
    final client = widget.state.client;
    return GestureDetector(
      onTap: () => _openImagePreview(relativeUrl),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.network(
          client.absoluteUrl(relativeUrl),
          headers: client.assetHeaders,
          width: 120,
          height: 120,
          fit: BoxFit.cover,
          loadingBuilder: (ctx, child, progress) {
            if (progress == null) {
              return child;
            }
            return Container(
              width: 120,
              height: 120,
              color: Colors.black12,
              alignment: Alignment.center,
              child: const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            );
          },
          errorBuilder: (context, error, stackTrace) => Container(
            width: 120,
            height: 120,
            color: Colors.black12,
            alignment: Alignment.center,
            child: const Icon(Icons.broken_image_outlined, size: 30),
          ),
        ),
      ),
    );
  }

  /// 输入框上方待发送图片缩略图（64×64，右上角 ✕ 移除）。
  Widget _buildPendingImageThumbnail(int index) {
    final client = widget.state.client;
    final url = _pendingImages[index];
    final canRemove = !_sending && !_uploadingImage;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: SizedBox(
        width: 64,
        height: 64,
        child: Stack(
          children: [
            Positioned.fill(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.network(
                  client.absoluteUrl(url),
                  headers: client.assetHeaders,
                  width: 64,
                  height: 64,
                  fit: BoxFit.cover,
                  loadingBuilder: (ctx, child, progress) {
                    if (progress == null) {
                      return child;
                    }
                    return Container(
                      color: Colors.black12,
                      alignment: Alignment.center,
                      child: const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    );
                  },
                  errorBuilder: (context, error, stackTrace) => Container(
                    color: Colors.black12,
                    alignment: Alignment.center,
                    child: const Icon(Icons.broken_image_outlined, size: 24),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 2,
              right: 2,
              child: Tooltip(
                message: '移除图片',
                child: Material(
                  color: Colors.black54,
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: canRemove ? () => _removePendingImage(index) : null,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close, size: 14, color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUploadingThumbnail() {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: SizedBox(
        width: 64,
        height: 64,
        child: Stack(
          children: [
            Positioned.fill(
              child: Container(
                decoration: BoxDecoration(
                  color: Colors.black12,
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
            // A2：上传中可取消；取消后旧上传回调不得写入缩略图或清掉新任务忙碌态。
            Positioned(
              top: 2,
              right: 2,
              child: Tooltip(
                message: '取消上传',
                child: Material(
                  color: Colors.black54,
                  shape: const CircleBorder(),
                  child: InkWell(
                    key: const ValueKey('ai-cancel-image-upload'),
                    customBorder: const CircleBorder(),
                    onTap: _cancelImageUpload,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close, size: 14, color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// v1.8.1：待发送文档胶囊（右上角 ✕ 移除）。
  Widget _buildPendingDocChip(int index) {
    final doc = _pendingDocs[index];
    final cs = Theme.of(context).colorScheme;
    final canRemove = !_sending && !_extractingDoc;
    return Padding(
      padding: const EdgeInsets.only(right: 8, top: 4),
      child: InputChip(
        key: ValueKey('ai-pending-doc-$index'),
        avatar: Icon(Icons.description_outlined, size: 16, color: cs.primary),
        label: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 150),
          child: Text(
            doc['name'] ?? '文档',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        ),
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onDeleted: canRemove ? () => _removePendingDoc(index) : null,
        deleteButtonTooltipMessage: '移除文档',
      ),
    );
  }

  Widget _buildExtractingDocChip() {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 8, top: 4),
      child: Material(
        key: const ValueKey('ai-pending-doc-loading'),
        color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 6),
              Text(
                '正在解析文档…',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(width: 2),
              // A2：解析中可取消；取消后旧解析回调完全失效。
              InkWell(
                key: const ValueKey('ai-cancel-doc-parse'),
                borderRadius: BorderRadius.circular(8),
                onTap: _cancelDocExtraction,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.close_rounded,
                        size: 14,
                        color: cs.onSurfaceVariant,
                      ),
                      Text(
                        '取消',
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
          ),
        ),
      ),
    );
  }

  /// 等待底部弹层退场后再执行后续动作（打开另一个弹层/抽屉/页面），避免路由叠加。
  Future<void> _afterSheetClosed(FutureOr<void> Function() action) async {
    await Future<void>.delayed(const Duration(milliseconds: 220));
    if (!mounted) return;
    await action();
  }

  /// 标题旁的当前模式标签（点击打开模式弹层）。窄屏优先省略副行文字，不挤掉操作按钮。
  Widget _buildModeTitle(ColorScheme cs) {
    final locked = _sending || _batching;
    final status = aiChatModeStatusText(
      _mode,
      webSearchPref: _webSearch,
      personalDataPref: _usePersonalData,
      constraint: _constraintLevel,
    );
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const ValueKey('ai-mode-selector'),
          borderRadius: BorderRadius.circular(10),
          onTap: locked ? null : _showModeSheet,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        '${aiChatModeLabel(_mode)}▾',
                        key: const ValueKey('ai-mode-title'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 1),
                Text(
                  status,
                  key: const ValueKey('ai-mode-status'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.2,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 模式弹层：五种模式各一句用途 + 高级设置（模型 / 三档约束 / 上下文，显示当前值）。
  Future<void> _showModeSheet() async {
    if (_sending || _batching) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final cs = Theme.of(ctx).colorScheme;
            final tt = Theme.of(ctx).textTheme;
            void refresh() {
              if (ctx.mounted) setSheetState(() {});
            }

            final locked = _sending || _batching;
            final effectiveConstraint = aiChatEffectiveConstraint(
              _mode,
              _constraintLevel,
            );
            final tier = aiChatNormalizeContextTier(_contextTier);
            final tierLabel = tier == null
                ? '默认'
                : (aiChatContextTierSpec(tier)?.label ?? tier);
            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.86,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    key: const ValueKey('ai-mode-sheet'),
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 2),
                        child: Text(
                          '对话模式',
                          style: tt.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                        child: Text(
                          '切换只影响下一轮请求，草稿、附件与滚动位置都会保留。',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      for (final mode in kAiChatPrimaryModes)
                        ListTile(
                          key: ValueKey('ai-mode-$mode'),
                          dense: true,
                          selected: _mode == mode,
                          enabled: !locked,
                          leading: Icon(
                            _modeIcon(mode),
                            size: 20,
                            color: _mode == mode
                                ? cs.primary
                                : cs.onSurfaceVariant,
                          ),
                          title: Row(
                            children: [
                              Text(
                                aiChatModeLabel(mode),
                                style: TextStyle(
                                  fontWeight: _mode == mode
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                              if (_mode == mode) ...[
                                const SizedBox(width: 6),
                                Text(
                                  '当前',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: cs.primary,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ],
                          ),
                          subtitle: Text(
                            aiChatModePurpose(mode),
                            style: const TextStyle(fontSize: 11.5, height: 1.3),
                          ),
                          trailing: _mode == mode
                              ? Icon(
                                  Icons.check_circle_rounded,
                                  size: 20,
                                  color: cs.primary,
                                )
                              : null,
                          onTap: locked
                              ? null
                              : () async {
                                  await _setMode(mode);
                                  refresh();
                                },
                        ),
                      const Divider(height: 8),
                      ExpansionTile(
                        key: const ValueKey('ai-mode-advanced'),
                        tilePadding: const EdgeInsets.symmetric(horizontal: 20),
                        childrenPadding: const EdgeInsets.only(bottom: 8),
                        leading: Icon(
                          Icons.tune_rounded,
                          size: 20,
                          color: cs.primary,
                        ),
                        title: const Text(
                          '高级设置',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: const Text(
                          '模型 · 约束 · 上下文',
                          style: TextStyle(fontSize: 11.5),
                        ),
                        children: [
                          ListTile(
                            key: const ValueKey('ai-model-picker'),
                            dense: true,
                            leading: const Icon(Icons.memory_rounded, size: 20),
                            title: const Text('模型'),
                            subtitle: Text(
                              '当前：$_currentModelLabel',
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: locked
                                ? null
                                : () async {
                                    await _showModelPicker();
                                    refresh();
                                  },
                          ),
                          ListTile(
                            key: const ValueKey('ai-constraint-chip'),
                            dense: true,
                            leading: Icon(
                              _constraintLocked
                                  ? Icons.lock_outline_rounded
                                  : Icons.tune_rounded,
                              size: 20,
                            ),
                            title: const Text('约束档位'),
                            subtitle: Text(
                              '当前：${aiChatConstraintLabel(effectiveConstraint)}'
                              '${_constraintLocked ? '（纯模型固定严格）' : ''}'
                              ' · ${aiChatConstraintDescription(effectiveConstraint)}',
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: locked
                                ? null
                                : () async {
                                    await _showConstraintPicker();
                                    refresh();
                                  },
                          ),
                          ListTile(
                            key: const ValueKey('ai-context-tier-chip'),
                            dense: true,
                            leading: const Icon(
                              Icons.layers_outlined,
                              size: 20,
                            ),
                            title: const Text('上下文'),
                            subtitle: Text(
                              '当前：$tierLabel',
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: locked
                                ? null
                                : () async {
                                    await _showContextTierPicker();
                                    refresh();
                                  },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// 更多菜单：目录（无内容时隐藏）、对话设置、手动刷新。刷新失败在消息区就地重试。
  Future<void> _showMoreMenu() async {
    final outlineEntries = aiChatOutlineEntries(_messages);
    final hasOutline = outlineEntries.length >= kAiChatOutlineMinUserMessages;
    final refreshEnabled =
        !(_loading ||
            _sending ||
            _batching ||
            _uploadingImage ||
            _extractingDoc);
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          key: const ValueKey('ai-chat-more-sheet'),
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasOutline)
              ListTile(
                key: const ValueKey('ai-chat-outline-btn'),
                leading: const Icon(Icons.toc_rounded),
                title: const Text('目录'),
                subtitle: const Text('定位本轮的提问'),
                onTap: () => Navigator.pop(ctx, 'outline'),
              ),
            ListTile(
              key: const ValueKey('ai-chat-chat-settings'),
              leading: const Icon(Icons.tune_rounded),
              title: const Text('对话设置'),
              subtitle: const Text('联网、个人数据与回复样式'),
              onTap: () => Navigator.pop(ctx, 'settings'),
            ),
            ListTile(
              key: const ValueKey('ai-chat-refresh'),
              enabled: refreshEnabled,
              leading: const Icon(Icons.refresh_rounded),
              title: const Text('手动刷新'),
              subtitle: Text(
                refreshEnabled ? '重新拉取会话内容，不清空草稿与附件' : '发送、加载或附件处理中，暂不可刷新',
              ),
              onTap: refreshEnabled
                  ? () => Navigator.pop(ctx, 'refresh')
                  : null,
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'outline') {
      await _afterSheetClosed(() async => _openOutline());
    } else if (action == 'settings') {
      await _afterSheetClosed(_showChatSettingsSheet);
    } else if (action == 'refresh') {
      await _afterSheetClosed(_refreshChat);
    }
  }

  IconData _modeIcon(String mode) {
    switch (aiChatNormalizeMode(mode)) {
      case kAiChatModeAuto:
        return Icons.auto_awesome_rounded;
      case kAiChatModeQuick:
        return Icons.bolt_rounded;
      case kAiChatModeResearch:
        return Icons.travel_explore_rounded;
      case kAiChatModeDirect:
      case kAiChatModePure:
        return Icons.psychology_alt_outlined;
      case kAiChatModeAgent:
      default:
        return Icons.smart_toy_outlined;
    }
  }

  Future<void> _showConstraintPicker() async {
    final current = aiChatEffectiveConstraint(_mode, _constraintLevel);
    final cs = Theme.of(context).colorScheme;
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          key: const ValueKey('ai-constraint-sheet'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
              child: Text(
                '本轮约束档位',
                style: Theme.of(ctx).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
              child: Text(
                kAiChatConstraintSafetyNote,
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ),
            for (final level in kAiChatConstraintLevels)
              ListTile(
                key: ValueKey('ai-constraint-$level'),
                dense: true,
                leading: Icon(
                  level == current
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: 20,
                  color: level == current ? cs.primary : cs.onSurfaceVariant,
                ),
                title: Text(
                  '${aiChatConstraintLabel(level)}${level == current ? '（当前）' : ''}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  aiChatConstraintDescription(level),
                  style: const TextStyle(fontSize: 11.5),
                ),
                onTap: () => Navigator.of(ctx).pop(level),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked != null && mounted) {
      await _setConstraint(picked);
    }
  }

  Future<void> _showContextTierPicker() async {
    final current = aiChatNormalizeContextTier(_contextTier);
    final maxCtx = _currentModelMaxContext;
    final cs = Theme.of(context).colorScheme;
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            key: const ValueKey('ai-context-tier-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Text(
                  '上下文档位',
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  '短/中档默认可用；长档与 1M 全量需主动选择，受当前模型上下文上限约束，超出时会提示裁剪与用量。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ),
              ListTile(
                key: const ValueKey('ai-context-tier-default'),
                dense: true,
                leading: Icon(
                  current == null
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: 20,
                  color: current == null ? cs.primary : cs.onSurfaceVariant,
                ),
                title: const Text('默认（沿用旧预算）'),
                onTap: () => Navigator.of(ctx).pop(''),
              ),
              for (final id in const ['short', 'medium', 'long', 'max'])
                Builder(
                  builder: (innerCtx) {
                    final spec = aiChatContextTierSpec(id);
                    final supported = aiChatContextTierSupported(id, maxCtx);
                    final label = id == 'max' ? '1M 全量' : (spec?.label ?? id);
                    final hint = aiChatContextTierUnsupportedHint(id, maxCtx);
                    return ListTile(
                      key: ValueKey('ai-context-tier-$id'),
                      dense: true,
                      enabled: supported,
                      leading: Icon(
                        current == id
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 20,
                        color: !supported
                            ? cs.onSurfaceVariant.withValues(alpha: 0.4)
                            : (current == id
                                  ? cs.primary
                                  : cs.onSurfaceVariant),
                      ),
                      title: Text(
                        '$label${current == id ? '（当前）' : ''}',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: supported ? null : cs.onSurfaceVariant,
                        ),
                      ),
                      subtitle: Text(
                        supported
                            ? '${spec?.note ?? ''}${spec != null ? ' · 约 ${spec.rounds} 轮' : ''}'
                            : hint,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      onTap: supported
                          ? () => Navigator.of(innerCtx).pop(id)
                          : null,
                    );
                  },
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _setContextTier(picked.trim().isEmpty ? null : picked);
  }

  /// v1.8.1：助手消息内的可折叠「思考过程」面板（与正文分离，默认折叠）。
  Widget _buildReasoningPanel(
    int i,
    Map<String, dynamic> m, {
    required bool streaming,
  }) {
    final reasoning = (m['reasoning_content'] ?? '').toString().trim();
    if (reasoning.isEmpty) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    final expanded = _expandedReasoning.contains(i);
    final duration = aiChatReasoningDurationLabel(m, streaming: streaming);
    final label = duration.isEmpty ? '思考过程' : '思考过程（$duration）';
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        key: ValueKey('ai-reasoning-$i'),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              key: ValueKey('ai-reasoning-toggle-$i'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => setState(() {
                if (expanded) {
                  _expandedReasoning.remove(i);
                } else {
                  _expandedReasoning.add(i);
                }
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.psychology_outlined,
                      size: 15,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: cs.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
            if (expanded)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 9),
                child: Text(
                  reasoning,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _toolArgsText(dynamic args) {
    if (args == null) return '';
    if (args is Map || args is List) {
      try {
        return jsonEncode(args);
      } catch (_) {
        return args.toString();
      }
    }
    return args.toString();
  }

  /// v1.8.1：Agent 工具调用步骤卡片（可展开，显示工具名/参数/状态/结果摘要）。
  Widget _buildToolStepsCard(int i, Map<String, dynamic> m) {
    final steps = _messageToolSteps(m);
    if (steps.isEmpty) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    final expanded = _expandedToolSteps.contains(i);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        key: ValueKey('ai-tool-steps-$i'),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              key: ValueKey('ai-tool-steps-toggle-$i'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => setState(() {
                if (expanded) {
                  _expandedToolSteps.remove(i);
                } else {
                  _expandedToolSteps.add(i);
                }
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.build_circle_outlined,
                      size: 15,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        '工具调用步骤（${steps.length} 步）',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: cs.primary,
                        ),
                      ),
                    ),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: cs.primary,
                    ),
                  ],
                ),
              ),
            ),
            if (expanded)
              for (var k = 0; k < steps.length; k++)
                _buildToolStepRow(i, k, steps[k], cs),
          ],
        ),
      ),
    );
  }

  Widget _buildToolStepRow(
    int msgIndex,
    int stepIndex,
    Map<String, dynamic> step,
    ColorScheme cs,
  ) {
    final name = (step['name'] ?? '').toString();
    final status = (step['status'] ?? '').toString();
    final args = _toolArgsText(step['arguments']);
    final summary = (step['summary'] ?? '').toString().trim();
    final running = status == 'running';
    final failed = step['ok'] == false || status == 'error';
    final statusText = running ? '进行中' : (failed ? '失败' : '完成');
    final statusColor = running
        ? cs.onSurfaceVariant
        : (failed ? cs.error : Colors.green);
    return Padding(
      key: ValueKey('ai-tool-step-$msgIndex-$stepIndex'),
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                running
                    ? Icons.hourglass_top_rounded
                    : (failed
                          ? Icons.error_outline_rounded
                          : Icons.check_circle_outline_rounded),
                size: 14,
                color: statusColor,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '${stepIndex + 1}. ${name.isEmpty ? '工具' : name}',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                statusText,
                style: TextStyle(fontSize: 11, color: statusColor),
              ),
            ],
          ),
          if (args.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3, left: 18),
              child: Text(
                '参数：$args',
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ),
          if (summary.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 18),
              child: Text(
                '结果：$summary',
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---- v1.8 §3.1：可编辑提案卡（ProposalEditCard）的提交 / 撤销 ----
  /// 提交用户就地编辑后的提案（金额/分类/日期/备注/标题已由卡片校验并规范化）。
  /// 失败时异常向上抛给 ProposalEditCard：卡片保留编辑值并展示错误，可重试。
  Future<void> _commitEditedProposal(
    int msgIdx,
    String id,
    String type,
    Map<String, dynamic> edited, {
    String? proposalId,
  }) async {
    final conv = _conversationId;
    final messenger = ScaffoldMessenger.of(context);
    // 与旧确认流程一致的本地 handled 键（`_proposalKey` 同构）：
    // 作为服务端回执之外的离线兜底；仅在提交成功后写入，失败时不留痕。
    final handledKey = (proposalId != null && proposalId.isNotEmpty)
        ? 'msg:$id|prop:$proposalId'
        : 'msg:$id';
    final result = await widget.state.client.commitAction({
      'kind': 'ai',
      'id': id,
      'conversation': conv,
      'action': edited,
      'proposal_id': ?proposalId,
    });
    if (!mounted) return;
    setState(() {
      _setLocalReceipt(
        msgIdx,
        type,
        'committed',
        resultId: result['id']?.toString(),
        proposalId: proposalId,
      );
      _handledActionKeys.add(handledKey);
    });
    await _saveHandledActions();
    await _saveLocalCache();
    await widget.state.syncAll();
    final repeated = result['repeated'] == true;
    messenger.showSnackBar(
      SnackBar(
        content: Text(repeated ? '此提案已处理，无需重复保存' : '已保存到 LifeOS'),
        action: repeated
            ? null
            : SnackBarAction(
                label: '撤销',
                onPressed: () async {
                  try {
                    await _undoEditedProposal(
                      msgIdx: msgIdx,
                      type: type,
                      resultId: result['id']?.toString(),
                      proposalId: proposalId,
                      messenger: messenger,
                    );
                  } catch (e) {
                    messenger.showSnackBar(
                      SnackBar(content: Text('撤销失败，请核对记录：$e')),
                    );
                  }
                },
              ),
      ),
    );
  }

  /// 撤销刚提交的提案：服务端事务撤销（软删创建物 + ai_actions 置 undone + 保留回执，重复撤销幂等）。
  Future<void> _undoEditedProposal({
    required int msgIdx,
    required String type,
    required String? resultId,
    String? proposalId,
    ScaffoldMessengerState? messenger,
  }) async {
    if (resultId == null || resultId.isEmpty) return;
    // 提前取好回退 messenger，避免在 await 之后再读 BuildContext。
    final fallbackMessenger = messenger ?? ScaffoldMessenger.of(context);
    await widget.state.client.undoAction(resultId);
    if (!mounted) return;
    setState(() {
      _setLocalReceipt(
        msgIdx,
        type,
        'undone',
        resultId: resultId,
        proposalId: proposalId,
      );
    });
    await _saveLocalCache();
    await widget.state.syncAll();
    (messenger ?? fallbackMessenger).showSnackBar(
      const SnackBar(content: Text('已撤销，回执已保留')),
    );
  }

  Widget _buildActionConfirmCard(
    BuildContext context,
    int msgIdx,
    AiChatProposal proposal,
  ) {
    final act = proposal.action;
    final id = _messages[msgIdx]['id']?.toString();
    final legacyKey = '${_conversationId ?? 'new'}-$msgIdx';
    final type = proposal.type;
    final proposalId = proposal.proposalId;
    final key = _proposalKey(msgIdx, proposal);
    // 旧 prefs 键（无 proposal_id 时代写入的 会话-序号）：仅单提案旧消息仍按「已处理」展示。
    if (_handledActionKeys.contains(legacyKey) &&
        aiChatMessageProposals(_messages[msgIdx]).length <= 1) {
      return const Text('已处理');
    }
    if (id == null) return Text(_sending ? '等待生成完成' : '请从历史会话重新打开提案');
    // 以服务端回执为准（跨设备/清缓存/离线重试后仍一致）：每条提案按自己的
    // proposal_id 定位，proposed 待处理、committed 已保存、undone 已撤销但仍保留
    // 回执（不可再次提交）；没有 proposal_id 的旧消息/旧服务端退回本地 handled 键。
    final undone = proposal.status == 'undone';
    final handled = _proposalHandled(msgIdx, proposal);
    final cs = Theme.of(context).colorScheme;

    // v1.8 §3.1：记账 / 待办提案改用可编辑提案卡（与旧流程互斥：进入此分支后不再走下方旧按钮）。
    // - 待处理（status == null 或 'proposed'）：可编辑表单，提交走 _commitEditedProposal；
    // - 已提交（status == 'committed'）：只读回执 + 撤销入口（onUndo 仅在有 result_id 时给）；
    // - 已撤销（status == 'undone'）：只读「已撤销 · 回执已保留」；
    // - 旧本地 handled 键（无服务端回执的历史消息）：按已提交只读回执展示。
    if (type == 'transaction' || type == 'todo') {
      final receiptStatus =
          (handled &&
              (proposal.status == null || proposal.status == 'proposed'))
          ? 'committed'
          : proposal.status;
      final canUndo =
          proposal.status == 'committed' &&
          (proposal.resultId ?? '').isNotEmpty;
      final pending = receiptStatus == null || receiptStatus == 'proposed';
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: ProposalEditCard(
          action: act,
          proposalId: proposalId,
          status: receiptStatus,
          resultId: proposal.resultId,
          onSubmit: pending
              ? (edited) => _commitEditedProposal(
                  msgIdx,
                  id,
                  type,
                  edited,
                  proposalId: proposalId,
                )
              : null,
          onUndo: canUndo
              ? () async {
                  await _undoEditedProposal(
                    msgIdx: msgIdx,
                    type: type,
                    resultId: proposal.resultId,
                    proposalId: proposalId,
                  );
                }
              : null,
        ),
      );
    }

    String title = 'AI 提议操作';
    String detail = '';
    if (type == 'transaction') {
      final amt = double.tryParse(act['amount'].toString()) ?? 0;
      final txType = (act['tx_type'] ?? 'expense').toString();
      final occurredAt = (act['occurred_at'] ?? '').toString();
      final today = DateTime.now().toIso8601String().substring(0, 10);
      title = 'AI 提议记一笔${txType == 'income' ? '收入' : '支出'}';
      detail =
          '金额：¥${amt.toStringAsFixed(2)} · 分类：${act['category'] ?? '其他'} · 备注：${act['note'] ?? ''}\n日期：${occurredAt.isEmpty ? today : occurredAt}${occurredAt.isEmpty ? '（今天）' : (occurredAt == today ? '（今天）' : '')}';
    } else if (type == 'todo') {
      final due = (act['due_date'] ?? '').toString();
      title = 'AI 提议新建待办';
      detail =
          '${act['title'] ?? ''}${due.isNotEmpty && due != 'null' ? '\n截止：$due' : ''}';
    } else if (type == 'wishlist') {
      title = 'AI 提议加入心愿单';
      detail =
          '${act['title'] ?? ''}（现价 ¥${act['current_price'] ?? '-'} / 目标价 ¥${act['target_price'] ?? '-'}）';
    } else if (type == 'shopping') {
      // 1.4.7：加入家庭共享购物清单（qty 可空）
      final rawQty = act['qty'];
      final qty = rawQty == null || rawQty.toString().trim().isEmpty
          ? ''
          : rawQty.toString().trim();
      title = '加入家庭购物清单';
      detail = '${act['title'] ?? ''}${qty.isEmpty ? '' : ' × $qty'}';
    } else if (type == 'pantry') {
      // 1.4.9：加入家庭共享的冰箱库存（qty/分类/位置/到期日可空）
      final qty = (act['qty'] ?? '').toString().trim();
      final expiry = (act['expiry_date'] ?? '').toString().trim();
      final meta = [
        (act['category'] ?? '').toString().trim(),
        (act['location'] ?? '').toString().trim(),
        expiry.isEmpty ? '' : '到期 $expiry',
      ].where((e) => e.isNotEmpty).join(' · ');
      title = '加入家庭库存';
      detail =
          '${act['name'] ?? ''}${qty.isEmpty ? '' : ' × $qty'}${meta.isEmpty ? '' : '\n$meta'}';
    } else if (type == 'recipe') {
      // 1.4.9：保存到家庭共享菜谱
      final category = (act['category'] ?? '').toString().trim();
      final stepLines = (act['steps'] ?? '')
          .toString()
          .split('\n')
          .where((e) => e.trim().isNotEmpty)
          .length;
      title = '保存到家庭菜谱';
      detail =
          '${act['name'] ?? ''}${category.isEmpty ? '' : '（$category）'}${stepLines == 0 ? '' : '\n做法步骤 $stepLines 步'}';
    } else {
      return const SizedBox.shrink();
    }
    final isJoinAction =
        type == 'shopping' || type == 'pantry' || type == 'recipe';

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.playlist_add_check, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Text(
                title,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: cs.primary,
                  fontSize: 13,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(detail, style: const TextStyle(fontSize: 13)),
          if (isJoinAction) ...[
            const SizedBox(height: 4),
            Text(
              type == 'shopping'
                  ? '确认后才会加入家庭共享的购物清单，可随时撤销'
                  : (type == 'pantry'
                        ? '确认后才会加入家庭共享的冰箱库存，可随时撤销'
                        : '确认后才会保存到家庭共享的菜谱，可随时撤销'),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 8),
          if (handled)
            Text(
              undone
                  ? '已撤销 · 回执已保留'
                  : (type == 'shopping'
                        ? '已加入购物清单（可随时撤销）'
                        : (type == 'pantry'
                              ? '已加入冰箱库存（可随时撤销）'
                              : (type == 'recipe' ? '已保存到菜谱（可随时撤销）' : '已处理'))),
              style: TextStyle(
                fontSize: 12,
                color: undone ? Colors.orange : Colors.green,
                fontWeight: FontWeight.w600,
              ),
            )
          else
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () async {
                    setState(() => _handledActionKeys.add(key));
                    await _saveHandledActions();
                  },
                  child: const Text('取消'),
                ),
                const SizedBox(width: 6),
                FilledButton(
                  onPressed: handled
                      ? null
                      : () async {
                          // 同一提案只允许一次进行中的提交（防连点及弹窗/网络等待期间重入）
                          if (_handledActionKeys.contains(key)) return;
                          final messenger = ScaffoldMessenger.of(context);
                          final action = Map<String, dynamic>.from(act);
                          final conv = _conversationId;
                          if (type == 'transaction') {
                            final form = GlobalKey<FormState>();
                            action['occurred_at'] ??= DateTime.now()
                                .toIso8601String()
                                .substring(0, 10);
                            action['category'] ??= '其他';
                            action['tx_type'] ??= 'expense';
                            final ok = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: const Text('核对账单'),
                                content: SingleChildScrollView(
                                  child: Form(
                                    key: form,
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        for (final field in const {
                                          'amount': '金额',
                                          'category': '分类',
                                          'occurred_at': '日期 YYYY-MM-DD',
                                          'note': '备注',
                                        }.entries)
                                          TextFormField(
                                            initialValue:
                                                action[field.key]?.toString() ??
                                                '',
                                            decoration: InputDecoration(
                                              labelText: field.value,
                                            ),
                                            onChanged: (v) =>
                                                action[field.key] = v.trim(),
                                            validator: (v) {
                                              final value = v?.trim() ?? '';
                                              if (field.key == 'note')
                                                return null;
                                              if (value.isEmpty) return '请填写';
                                              if (field.key == 'amount') {
                                                final n = double.tryParse(
                                                  value,
                                                );
                                                if (n == null ||
                                                    !n.isFinite ||
                                                    n <= 0)
                                                  return '金额必须大于零';
                                              }
                                              if (field.key == 'occurred_at' &&
                                                  DateTime.tryParse(value)
                                                          ?.toIso8601String()
                                                          .substring(0, 10) !=
                                                      value)
                                                return '日期无效';
                                              return null;
                                            },
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('返回'),
                                  ),
                                  FilledButton(
                                    onPressed: () {
                                      if (form.currentState!.validate())
                                        Navigator.pop(ctx, true);
                                    },
                                    child: const Text('确认记账'),
                                  ),
                                ],
                              ),
                            );
                            if (ok != true || !mounted) return;
                          }
                          setState(() => _handledActionKeys.add(key));
                          try {
                            final result = await widget.state.client
                                .commitAction({
                                  'kind': 'ai',
                                  'id': id,
                                  'conversation': conv,
                                  'action': action,
                                  'proposal_id': ?proposalId,
                                });
                            if (mounted) {
                              setState(() {
                                _setLocalReceipt(
                                  msgIdx,
                                  type,
                                  'committed',
                                  resultId: result['id']?.toString(),
                                  proposalId: proposalId,
                                );
                              });
                            }
                            await _saveHandledActions();
                            await _saveLocalCache();
                            await widget.state.syncAll();
                            final repeated = result['repeated'] == true;
                            messenger.showSnackBar(
                              SnackBar(
                                content: Text(
                                  repeated ? '此提案已处理，无需重复保存' : '已保存到 LifeOS',
                                ),
                                action: repeated
                                    ? null
                                    : SnackBarAction(
                                        label: '撤销',
                                        onPressed: () async {
                                          try {
                                            // 服务端事务撤销：软删创建物 + ai_actions 置 undone + 保留回执（重复撤销幂等）
                                            await widget.state.client
                                                .undoAction(
                                                  result['id'].toString(),
                                                );
                                            if (mounted) {
                                              setState(() {
                                                _setLocalReceipt(
                                                  msgIdx,
                                                  type,
                                                  'undone',
                                                  resultId: result['id']
                                                      ?.toString(),
                                                  proposalId: proposalId,
                                                );
                                              });
                                              await _saveLocalCache();
                                            }
                                            await widget.state.syncAll();
                                            messenger.showSnackBar(
                                              const SnackBar(
                                                content: Text('已撤销，回执已保留'),
                                              ),
                                            );
                                          } catch (e) {
                                            messenger.showSnackBar(
                                              SnackBar(
                                                content: Text('撤销失败，请核对记录：$e'),
                                              ),
                                            );
                                          }
                                        },
                                      ),
                              ),
                            );
                          } catch (e) {
                            if (mounted) {
                              setState(() => _handledActionKeys.remove(key));
                              await _saveHandledActions();
                            }
                            messenger.showSnackBar(
                              SnackBar(content: Text('保存失败，请重试：$e')),
                            );
                          }
                        },
                  child: Text(
                    type == 'transaction'
                        ? '核对并修改'
                        : (type == 'shopping' || type == 'pantry'
                              ? '确认加入'
                              : '确认保存'),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// 1.4.7：「全部确认（N）」一次提交本消息所有待处理提案。
  /// 走批量端点 POST /api/actions/commit {items:[...]}（单条失败不影响其它条），
  String _proposalSelectionKey(int msgIdx, AiChatProposal p) =>
      '$msgIdx|${_proposalKey(msgIdx, p)}';

  bool _isProposalDeselected(int msgIdx, AiChatProposal p) =>
      _batchDeselected.contains(_proposalSelectionKey(msgIdx, p));

  List<AiChatProposal> _dedupedProposals(
    int msgIdx,
    List<AiChatProposal> proposals,
  ) => aiDedupeProposals<AiChatProposal>(
    proposals,
    actionOf: (p) => p.action,
    handledOf: (p) => _proposalHandled(msgIdx, p),
    keyOf: (p) => _proposalKey(msgIdx, p),
  );

  Widget _buildProposalRowWithSelection(
    BuildContext context,
    int msgIdx,
    AiChatProposal p,
    List<AiChatProposal> all,
  ) {
    final card = _buildActionConfirmCard(context, msgIdx, p);
    if (all.length <= 1) return card;
    if (!_batchSelectExpanded.contains(msgIdx)) return card;
    if (_proposalHandled(msgIdx, p)) return card;
    final key = _proposalSelectionKey(msgIdx, p);
    final selected = !_batchDeselected.contains(key);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Checkbox(
          key: ValueKey('ai-batch-select-$msgIdx-${_proposalKey(msgIdx, p)}'),
          value: selected,
          onChanged: (_batching || _sending)
              ? null
              : (v) => setState(() {
                  if (v == true) {
                    _batchDeselected.remove(key);
                  } else {
                    _batchDeselected.add(key);
                  }
                }),
        ),
        Expanded(child: card),
      ],
    );
  }

  Widget _buildBatchControls(
    int msgIdx,
    List<AiChatProposal> proposals, {
    required bool busy,
  }) {
    if (proposals.length < 2) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final deduped = _dedupedProposals(msgIdx, proposals);
    final expanded = _batchSelectExpanded.contains(msgIdx);
    final group = aiProposalGroupId(proposals.first.action, _messages[msgIdx]);
    final pendingAll = proposals
        .where((p) => !_proposalHandled(msgIdx, p))
        .length;
    final selectedCount = proposals
        .where(
          (p) =>
              !_proposalHandled(msgIdx, p) && !_isProposalDeselected(msgIdx, p),
        )
        .length;
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '复合任务 · 去重后 ${deduped.length} 项'
              '${group != null ? ' · 分组 $group' : ''} · 已选 $selectedCount/$pendingAll',
              key: ValueKey('ai-batch-summary-$msgIdx'),
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
          ),
          TextButton(
            key: ValueKey('ai-batch-select-toggle-$msgIdx'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(0, 28),
            ),
            onPressed: busy
                ? null
                : () => setState(() {
                    if (expanded) {
                      _batchSelectExpanded.remove(msgIdx);
                    } else {
                      _batchSelectExpanded.add(msgIdx);
                    }
                  }),
            child: Text(
              expanded ? '收起逐项选择' : '逐项选择',
              style: const TextStyle(fontSize: 11.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBatchRetryRow(
    int msgIdx,
    List<AiChatProposal> proposals, {
    required bool busy,
  }) {
    final info = _batchInfo[msgIdx];
    if (info == null) return const SizedBox.shrink();
    final failedKeys = ((info['failed_keys'] as List?) ?? const <dynamic>[])
        .map((e) => e.toString())
        .toSet();
    if (failedKeys.isEmpty) return const SizedBox.shrink();
    final failed = proposals
        .where((p) => failedKeys.contains(_proposalKey(msgIdx, p)))
        .toList();
    if (failed.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: ValueKey('ai-batch-retry-$msgIdx'),
          onPressed: busy ? null : () => _retryFailedBatch(msgIdx, failed),
          icon: const Icon(Icons.replay_rounded, size: 16),
          label: Text('重试失败项（${failed.length}）'),
        ),
      ),
    );
  }

  Future<void> _retryFailedBatch(
    int msgIdx,
    List<AiChatProposal> failed,
  ) async {
    setState(() => _batchInfo.remove(msgIdx));
    await _confirmAllProposals(msgIdx, failed);
  }

  /// 按 results[].index 逐条更新本地回执：成功 committed + result_id，
  /// 失败恢复待确认并用 SnackBar 展示成功/失败数与第一条失败原因。
  Future<void> _confirmAllProposals(
    int msgIdx,
    List<AiChatProposal> proposals,
  ) async {
    if (_batching || _sending) return;
    final msg = _messages[msgIdx];
    final id = msg['id']?.toString();
    if (id == null || id.isEmpty) {
      _showSnack(_sending ? '等待生成完成' : '请从历史会话重新打开提案');
      return;
    }
    final deduped = _dedupedProposals(msgIdx, proposals);
    final pending = deduped
        .where(
          (p) =>
              !_proposalHandled(msgIdx, p) && !_isProposalDeselected(msgIdx, p),
        )
        .toList();
    if (pending.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    final conv = _conversationId;
    final items = <Map<String, dynamic>>[];
    final prepared = <_BatchProposal>[];
    for (final p in pending) {
      // 外层 proposal_id 是权威定位；动作内容保持原样（仅防御性地剔除内嵌字段）。
      final action = Map<String, dynamic>.from(p.action)..remove('proposal_id');
      final pid = p.proposalId;
      items.add({
        'kind': 'ai',
        'id': id,
        'conversation': conv,
        if (pid != null && pid.isNotEmpty) 'proposal_id': pid,
        'action': action,
      });
      prepared.add(
        _BatchProposal(
          key: _proposalKey(msgIdx, p),
          type: (action['type'] ?? p.type).toString(),
          proposalId: pid,
        ),
      );
    }
    setState(() {
      _batching = true;
      // 先乐观标记，防止等待期间重复点击/重复提交；失败的分条在下面回滚。
      for (final x in prepared) {
        _handledActionKeys.add(x.key);
      }
    });
    await _saveHandledActions();

    try {
      final res = await widget.state.client.commitActionsBatch(items);
      if (!mounted) return;
      final rawResults = res['results'];
      // §10.3.5：按 index 归一化（缺失 index 时按返回顺序回退）。
      final resultMap = aiParseBatchResults(rawResults);
      var succeeded = 0;
      var failed = 0;
      String? firstError;
      final succeededReceipts = <Map<String, String?>>[];
      final failedKeys = <String>[];
      for (var i = 0; i < prepared.length; i++) {
        final x = prepared[i];
        final r = resultMap[i];
        final ok = r != null && r['ok'] == true;
        if (ok) {
          succeeded++;
          setState(() {
            _setLocalReceipt(
              msgIdx,
              x.type,
              'committed',
              resultId: r['id']?.toString(),
              proposalId: x.proposalId,
            );
          });
          succeededReceipts.add({
            'type': x.type,
            'proposal_id': x.proposalId,
            'result_id': r['id']?.toString(),
          });
        } else {
          failed++;
          if (firstError == null) {
            final err = r?['error'];
            if (err is Map) {
              final em = err['message'] ?? err['code'];
              firstError = (em == null || em.toString().isEmpty)
                  ? '未知错误'
                  : em.toString();
            } else if (err != null && err.toString().isNotEmpty) {
              firstError = err.toString();
            } else if (r == null) {
              firstError = '服务端未返回该条结果';
            } else {
              firstError = '未知错误';
            }
          }
          failedKeys.add(x.key);
          setState(() => _handledActionKeys.remove(x.key));
        }
      }
      setState(() {
        _batchInfo[msgIdx] = <String, dynamic>{
          'batch_id': (res['batch_id'] ?? res['group_id'] ?? '').toString(),
          'failed_indexes': aiBatchFailedIndexes(resultMap),
          'failed_keys': failedKeys,
          'succeeded': succeeded,
          'failed': failed,
        };
      });
      await _saveHandledActions();
      await _saveLocalCache();
      if (succeeded > 0) {
        try {
          await widget.state.syncAll();
        } catch (_) {}
      }
      if (!mounted) return;
      if (failed == 0) {
        messenger.showSnackBar(
          SnackBar(
            content: Text('已确认 $succeeded 项'),
            action: SnackBarAction(
              label: '撤销',
              onPressed: () => _undoBatch(msgIdx, messenger, succeededReceipts),
            ),
          ),
        );
      } else {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              succeeded > 0
                  ? '已确认 $succeeded 项，$failed 项失败：${firstError ?? '请重试'}'
                  : '确认失败（$failed 项）：${firstError ?? '请重试'}',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          for (final x in prepared) {
            _handledActionKeys.remove(x.key);
          }
        });
        await _saveHandledActions();
      }
      messenger.showSnackBar(SnackBar(content: Text('批量确认失败，请重试：$e')));
    } finally {
      if (mounted) setState(() => _batching = false);
    }
  }

  /// 批量确认后的「撤销」：逐条调用既有 undoAction
  /// （服务端软删创建物 + 回执置 undone 并保留，重复撤销幂等）。
  Future<void> _undoBatch(
    int msgIdx,
    ScaffoldMessengerState messenger,
    List<Map<String, String?>> done,
  ) async {
    var undone = 0;
    String? firstError;
    for (final d in done) {
      final rid = d['result_id'];
      if (rid == null || rid.isEmpty) continue;
      try {
        await widget.state.client.undoAction(rid);
        undone++;
        if (mounted) {
          setState(() {
            _setLocalReceipt(
              msgIdx,
              d['type'] ?? '',
              'undone',
              resultId: rid,
              proposalId: d['proposal_id'],
            );
          });
        }
      } catch (e) {
        firstError ??= e.toString();
      }
    }
    try {
      await _saveLocalCache();
    } catch (_) {}
    try {
      await widget.state.syncAll();
    } catch (_) {}
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          firstError == null
              ? '已撤销 $undone 项，回执已保留'
              : '已撤销 $undone 项，部分撤销失败：$firstError',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // v1.8：右侧提问目录只在本会话用户消息 > 3 条时提供入口与 endDrawer。
    final outlineEntries = aiChatOutlineEntries(_messages);
    final showOutline = outlineEntries.length >= kAiChatOutlineMinUserMessages;

    return Scaffold(
      key: _scaffoldKey,
      // v1.8：标准左侧会话抽屉（支持左边缘右滑 / 左上角汉堡按钮打开）。
      drawer: ChatSessionDrawer(
        initial: _historySnapshot(),
        currentConversationId: _conversationId,
        onNewConversation: _startNewConversation,
        onOpen: _openConversation,
        onDelete: _deleteConversationLocal,
        onRename: _renameConversationLocal,
        onTogglePin: _togglePinnedLocal,
        onOpenPersona: _openPersonaSettings,
        onOpenModelSettings: _showChatSettingsSheet,
        onOpenHistorySheet: _showHistorySheet,
        busy: _sending || _batching,
      ),
      // v1.8：右侧提问定位目录（支持右边缘左滑呼出），≤3 条提问时不挂载。
      endDrawer: showOutline
          ? ChatOutlinePanel(
              entries: outlineEntries,
              onSelectMessage: _jumpToMessage,
              onJumpTop: _jumpToTop,
              onJumpLatest: _jumpToLatest,
              onClose: () => _scaffoldKey.currentState?.closeEndDrawer(),
            )
          : null,
      appBar: AppBar(
        titleSpacing: 0,
        leading: Builder(
          builder: (ctx) => IconButton(
            key: const ValueKey('ai-chat-menu-btn'),
            tooltip: '会话列表',
            icon: const Icon(Icons.menu_rounded),
            onPressed: () => Scaffold.of(ctx).openDrawer(),
          ),
        ),
        title: _buildModeTitle(Theme.of(context).colorScheme),
        actions: [
          if (MediaQuery.sizeOf(context).width >= 340)
            IconButton(
              tooltip: '上下文范围',
              icon: const Icon(Icons.layers_outlined),
              onPressed: _sending ? null : _showContextTierPicker,
            ),
          IconButton(
            key: const ValueKey('ai-chat-new'),
            tooltip: '新对话',
            icon: const Icon(Icons.add_comment_outlined),
            visualDensity: VisualDensity.compact,
            onPressed: (_sending || _batching) ? null : _startNewConversation,
          ),
          IconButton(
            key: const ValueKey('ai-chat-more-btn'),
            tooltip: '更多',
            icon: const Icon(Icons.more_horiz_rounded),
            visualDensity: VisualDensity.compact,
            onPressed: _showMoreMenu,
          ),
        ],
      ),
      body: Column(
        children: [
          // 额度条只在 >80% 时出现，不再常驻；模型/联网/个人数据开关移入「对话设置」面板。
          ChatQuotaBanner(
            windowHours: _windowHours,
            used: _windowUsed,
            limit: _windowLimit,
          ),
          if (!_llmConfigured)
            Material(
              color: cs.primaryContainer,
              child: InkWell(
                key: const ValueKey('ai-llm-not-configured-banner'),
                onTap: _openSettings,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.smart_toy_outlined,
                        size: 16,
                        color: cs.onPrimaryContainer,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '尚未配置大模型 · 去设置',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: cs.onPrimaryContainer,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: cs.onPrimaryContainer,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // 空会话时的错误（如首次加载失败）显示在消息区上方并就地重试。
          if (_error != null && _messages.isEmpty) _buildErrorBar(cs),
          Expanded(
            child: _loading && _messages.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                ? ChatEmptyState(
                    enabled: !(_sending || _batching),
                    onSendPrompt: (text) => _applyDraftTemplate(text),
                    onSendPlan: (goal, scene) {
                      String? label;
                      for (final p in kChatPlanPrompts) {
                        if (p.scene == scene) {
                          label = p.label;
                          break;
                        }
                      }
                      _applyDraftTemplate(
                        goal,
                        planScene: scene,
                        planLabel: label ?? goal,
                      );
                    },
                  )
                : Stack(
                    children: [
                      // v1.8：监听消息列表自身的滚动指标变化（图片/Markdown 排版、
                      // 键盘弹出收起、阶段条出现等），仅在仍处于跟随模式时贴底。
                      // 用户一旦按下列表或上翻历史（PointerDown / UserScrollNotification），
                      // 立即释放跟随并终止贴底循环，绝不把用户拉回底部。
                      NotificationListener<ScrollMetricsNotification>(
                        onNotification: _onScrollMetricsNotification,
                        child: NotificationListener<UserScrollNotification>(
                          onNotification: _onUserScroll,
                          child: NotificationListener<ScrollEndNotification>(
                            onNotification: _onScrollEnd,
                            child: Listener(
                              onPointerDown: _onListPointerDown,
                              onPointerMove: _onListPointerMove,
                              onPointerUp: _onListPointerUp,
                              onPointerCancel: _onListPointerCancel,
                              child: ListView.builder(
                                key: const ValueKey('ai-chat-message-list'),
                                controller: _scrollCtrl,
                                // v1.9 O6：顶部留出缓冲间距，长回复首行不再贴住标题栏被裁。
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  16,
                                  14,
                                  24,
                                ),
                                itemCount: _messages.length,
                                itemBuilder: (_, i) => _buildMessageItem(i),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (_showJumpToBottom)
                        Positioned(
                          right: 12,
                          bottom: 10,
                          child: _buildJumpToBottomButton(),
                        ),
                    ],
                  ),
          ),
          // 有消息时的错误/刷新失败：贴近消息区底部就地重试，不打断阅读位置。
          if (_error != null && _messages.isNotEmpty) _buildErrorBar(cs),
          _buildComposer(),
        ],
      ),
    );
  }

  Widget _buildErrorBar(ColorScheme cs) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      color: cs.primaryContainer,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.info_outline_rounded,
              size: 15,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _error!,
              style: TextStyle(
                color: cs.onPrimaryContainer,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
          if (_errorRetry != null) ...[
            const SizedBox(width: 4),
            TextButton(
              key: const ValueKey('ai-error-retry'),
              style: TextButton.styleFrom(
                foregroundColor: cs.onPrimaryContainer,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: (_sending || _batching || _loading)
                  ? null
                  : _errorRetry,
              child: const Text('重试'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildJumpToBottomButton() {
    final cs = Theme.of(context).colorScheme;
    return Material(
      elevation: 2,
      shadowColor: Colors.black26,
      color: cs.secondaryContainer,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        key: const ValueKey('ai-jump-bottom'),
        borderRadius: BorderRadius.circular(18),
        onTap: _jumpToBottom,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.arrow_downward_rounded,
                size: 15,
                color: cs.onSecondaryContainer,
              ),
              const SizedBox(width: 4),
              Text(
                '有新内容 · 回到底部',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: cs.onSecondaryContainer,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildComposer() {
    final hasImages = _pendingImages.isNotEmpty || _uploadingImage;
    final hasDocs = _pendingDocs.isNotEmpty || _extractingDoc;
    final hasPlan = _draftPlanScene != null;
    final composer = ChatComposer(
      controller: _inputCtrl,
      focusNode: _inputFocus,
      sending: _sending,
      uploadingImage: _uploadingImage || _extractingDoc,
      hasPendingImages: _pendingImages.isNotEmpty,
      canSend: aiChatCanSend(
        _inputCtrl.text,
        _pendingImages,
        sending: _sending || _batching,
        uploading: _uploadingImage || _extractingDoc,
        hasDocuments: _pendingDocs.isNotEmpty,
      ),
      // 常态只保留一行输入工具：场景入口收进「＋」面板，不再常驻在输入区上方。
      showSceneChips: false,
      // 只有附件 / 解析中 / 规划草稿时才出现预览条，且仅在用户点发送后才会发出。
      pendingImagesStrip: (hasImages || hasDocs || hasPlan)
          ? Padding(
              padding: const EdgeInsets.only(top: 6, left: 10, right: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hasPlan)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: InputChip(
                        key: const ValueKey('ai-draft-plan-chip'),
                        avatar: Icon(
                          Icons.auto_awesome_outlined,
                          size: 16,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        label: Text(
                          'AI 规划 · ${_draftPlanLabel ?? _draftPlanScene}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onDeleted: _sending
                            ? null
                            : () => setState(() {
                                _draftPlanScene = null;
                                _draftPlanLabel = null;
                              }),
                        deleteButtonTooltipMessage: '移除规划场景',
                      ),
                    ),
                  if (hasImages)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (int i = 0; i < _pendingImages.length; i++)
                            _buildPendingImageThumbnail(i),
                          if (_uploadingImage) _buildUploadingThumbnail(),
                        ],
                      ),
                    ),
                  if (hasDocs)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (int i = 0; i < _pendingDocs.length; i++)
                            _buildPendingDocChip(i),
                          if (_extractingDoc) _buildExtractingDocChip(),
                        ],
                      ),
                    ),
                  if (_extractingDoc)
                    Padding(
                      padding: const EdgeInsets.only(top: 6, right: 8),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: const LinearProgressIndicator(
                          key: ValueKey('ai-doc-parse-progress'),
                          minHeight: 2,
                        ),
                      ),
                    ),
                  const SizedBox(height: 4),
                ],
              ),
            )
          : null,
      // v1.8 §3.1：实时听写（speech_to_text）。平台不支持/无权限/无引擎时按钮自身弹 SnackBar
      // 并保持键盘输入可用；听写文本写入 _inputCtrl（已有 addListener(_onInputChanged)，
      // 会自动 setState 刷新 canSend）。VoiceInputButton 未传 service 时自建并负责 dispose。
      voiceButton: VoiceInputButton(controller: _inputCtrl),
      onAttach: _showPlusPanel,
      onVoice: () => _showSnack('语音输入暂未开放，可以先用键盘输入或发图片'),
      onSend: () => _send(),
      onStop: () {
        _stopped = true;
        _transport?.close();
      },
      // A1 兜底：即使旧路径触发场景回调，也只会把模板填入草稿并聚焦，绝不发送。
      onScenePrompt: (prompt) {
        _applyDraftTemplate(prompt);
      },
    );
    // 模式/模型/约束/上下文/全局搜索均收进标题旁的「模式▾」与「＋」，输入区只剩一行工具。
    return composer;
  }

  Widget _buildUserMessage(Map<String, dynamic> m, {int? index}) {
    final cs = Theme.of(context).colorScheme;
    final content = (m['content'] ?? '').toString();
    final userImages = aiChatMessageImages(m['images']);
    final userDocs = aiChatMessageDocuments(m['documents']);
    return Align(
      key: index == null ? null : ValueKey('ai-user-msg-$index'),
      alignment: Alignment.centerRight,
      child: GestureDetector(
        onLongPress: () => _copyMessage(content),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 5),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.78,
          ),
          decoration: BoxDecoration(
            color: cs.primary,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.circular(16),
              bottomRight: Radius.circular(4),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (userImages.isNotEmpty)
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final url in userImages) _buildMessageImage(url),
                  ],
                ),
              if (userImages.isNotEmpty && content.isNotEmpty)
                const SizedBox(height: 6),
              if (userDocs.isNotEmpty)
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final name in userDocs)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: cs.onPrimary.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.description_outlined,
                              size: 13,
                              color: cs.onPrimary,
                            ),
                            const SizedBox(width: 4),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 150),
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: cs.onPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              if (userDocs.isNotEmpty && content.isNotEmpty)
                const SizedBox(height: 6),
              if (content.isNotEmpty)
                Text(
                  content,
                  style: TextStyle(color: cs.onPrimary, height: 1.45),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAssistantMessage(int i, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final content = (m['content'] ?? '').toString();
    final proposals = aiChatMessageProposals(m);
    final rawVisible = proposals.isNotEmpty
        ? _stripActionBlock(content)
        : content;
    final serverFollowups = m['followups'] is List
        ? (m['followups'] as List).map((e) => e.toString()).toList()
        : null;
    final split = aiChatSplitFollowups(
      rawVisible,
      serverFollowups: serverFollowups,
    );
    final visible = split.visible;
    final followups = split.followups;
    final streamingThis = _sending && i == _messages.length - 1;
    final pendingCount = proposals.where((p) => !_proposalHandled(i, p)).length;
    final prevQuery = _previousUserQuery(i);
    final hasPrevQuery = prevQuery != null && prevQuery.trim().isNotEmpty;
    final showActions = visible.isNotEmpty && !streamingThis;
    final busy = _sending || _batching;

    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 28,
            height: 28,
            margin: const EdgeInsets.only(top: 1),
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              Icons.auto_awesome_rounded,
              size: 15,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // v1.8.1：思考过程（可折叠）与 Agent 工具调用步骤卡。
                _buildReasoningPanel(i, m, streaming: streamingThis),
                _buildToolStepsCard(i, m),
                if (visible.isEmpty) ...[
                  if (streamingThis)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: ChatStageBar(
                        phase: _phase,
                        details: List<String>.unmodifiable(_stageDetails),
                        message: _statusHint,
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        _statusHint ?? '思考中...',
                        style: TextStyle(color: cs.onSurface, fontSize: 14),
                      ),
                    ),
                  _buildDataDomainsSection(m),
                ] else ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      key: ValueKey('ai-msg-bubble-$i'),
                      constraints: _docMode
                          ? null
                          : BoxConstraints(
                              maxWidth: MediaQuery.sizeOf(context).width * 0.82,
                            ),
                      padding: _docMode
                          ? EdgeInsets.zero
                          : const EdgeInsets.fromLTRB(12, 7, 12, 7),
                      decoration: _docMode
                          ? null
                          : BoxDecoration(
                              color: cs.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(14),
                            ),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onLongPress: () => _copyMessage(visible),
                        child: MarkdownMessageView(
                          text: visible,
                          textColor: cs.onSurface,
                        ),
                      ),
                    ),
                  ),
                  if (streamingThis)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '▊',
                        key: const ValueKey('ai-stream-cursor'),
                        style: TextStyle(
                          color: cs.primary,
                          fontSize: 13,
                          height: 1.0,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  if (!streamingThis && m['_failed'] == true)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 4,
                        runSpacing: 2,
                        children: [
                          Icon(
                            Icons.error_outline_rounded,
                            size: 15,
                            color: cs.error,
                          ),
                          Text(
                            '回复未完成',
                            style: TextStyle(fontSize: 12, color: cs.error),
                          ),
                          TextButton.icon(
                            key: ValueKey('ai-msg-retry-$i'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              minimumSize: const Size(0, 32),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: (busy || _uploadingImage)
                                ? null
                                : () => _retryFailedMessage(i),
                            icon: const Icon(Icons.refresh_rounded, size: 16),
                            label: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  _buildDataDomainsSection(m),
                  _buildTurnMetaRow(
                    i,
                    m,
                    streaming: streamingThis,
                    hasPrevQuery: hasPrevQuery,
                    busy: busy,
                  ),
                  if (showActions)
                    ChatMessageActions(
                      index: i,
                      feedback: _feedback[_feedbackKeyFor(i)] ?? '',
                      showRegenerate: hasPrevQuery,
                      showRequery: hasPrevQuery,
                      enabled: !busy,
                      onCopy: () => _copyMessage(visible),
                      onRegenerate: () => _regenerate(i),
                      onRegenerateWithModel: hasPrevQuery
                          ? () => _regenerateWithModel(i)
                          : null,
                      onQuote: () => _quoteMessage(visible),
                      onLike: () => _toggleFeedback(i, 'up'),
                      onDislike: () => _toggleFeedback(i, 'down'),
                      onRequery: () {
                        if (prevQuery != null && prevQuery.trim().isNotEmpty) {
                          _send(text: prevQuery, contextMode: 'fresh');
                        }
                      },
                    ),
                  if (showActions && followups.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2, bottom: 2),
                      child: ChatFollowupChips(
                        messageIndex: i,
                        items: followups,
                        enabled: !busy,
                        onTap: (q) => _send(text: q),
                      ),
                    ),
                ],
                _buildBatchControls(i, proposals, busy: busy),
                for (final proposal in proposals)
                  _buildProposalRowWithSelection(
                    context,
                    i,
                    proposal,
                    proposals,
                  ),
                if (pendingCount >= 2)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        key: ValueKey('ai-batch-confirm-$i'),
                        onPressed: busy
                            ? null
                            : () => _confirmAllProposals(i, proposals),
                        icon: _batching
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.done_all, size: 18),
                        label: Text('全部确认（$pendingCount）'),
                      ),
                    ),
                  ),
                _buildBatchRetryRow(i, proposals, busy: busy),
                _buildSourcesSection(i),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageItem(int i) {
    final m = _messages[i];
    if (m['role'] == 'user') {
      // v1.8：用户消息挂 GlobalKey，供右侧提问目录点击后 Scrollable.ensureVisible 精确定位；
      // 外层 KeyedSubtree 同时保证流式重排时该条 Element 不被回收。
      return KeyedSubtree(
        key: _messageKeys.putIfAbsent(i, GlobalKey.new),
        child: _buildUserMessage(m, index: i),
      );
    }
    // 用 Key 让流式过程中追加的文本保留 Element 状态（展开来源/提案回执不闪）。
    return KeyedSubtree(
      key: ValueKey('ai-message-$i'),
      child: _buildAssistantMessage(i, m),
    );
  }
}

/// v1.8.1：文档附件输入结果（粘贴文本 或 网页链接）。
class _AiDocumentInput {
  final String? url;
  final String? text;
  final String? filename;

  const _AiDocumentInput({this.url, this.text, this.filename});
}

/// v1.8.1：粘贴文档文本 / 网页链接弹窗。控制器随弹窗路由自身销毁，
/// 避免退出动画期间被外部提前 dispose。
class _AiDocumentInputDialog extends StatefulWidget {
  final bool isUrl;

  const _AiDocumentInputDialog({required this.isUrl});

  @override
  State<_AiDocumentInputDialog> createState() => _AiDocumentInputDialogState();
}

class _AiDocumentInputDialogState extends State<_AiDocumentInputDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _bodyCtrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    if (widget.isUrl) {
      final url = _bodyCtrl.text.trim();
      final uri = Uri.tryParse(url);
      if (url.isEmpty ||
          uri == null ||
          !(uri.scheme == 'http' || uri.scheme == 'https')) {
        setState(() => _error = '请输入有效的 http(s) 链接');
        return;
      }
      Navigator.pop(context, _AiDocumentInput(url: url));
    } else {
      final text = _bodyCtrl.text;
      if (text.trim().isEmpty) {
        setState(() => _error = '请粘贴文档内容');
        return;
      }
      final name = _nameCtrl.text.trim();
      Navigator.pop(
        context,
        _AiDocumentInput(text: text, filename: name.isEmpty ? '粘贴文本' : name),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isUrl = widget.isUrl;
    return AlertDialog(
      key: const ValueKey('ai-doc-dialog'),
      title: Text(isUrl ? '粘贴网页链接' : '粘贴文档内容'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isUrl) ...[
              TextField(
                key: const ValueKey('ai-doc-name-input'),
                controller: _nameCtrl,
                decoration: const InputDecoration(
                  labelText: '文件名（可选，如 账单.pdf）',
                ),
              ),
              const SizedBox(height: 8),
            ],
            TextField(
              key: ValueKey(isUrl ? 'ai-doc-url-input' : 'ai-doc-text-input'),
              controller: _bodyCtrl,
              minLines: 1,
              maxLines: isUrl ? 2 : 8,
              keyboardType: isUrl ? TextInputType.url : TextInputType.multiline,
              decoration: InputDecoration(
                labelText: isUrl ? 'https://...' : '文档文本内容',
                errorText: _error,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('ai-doc-add-confirm'),
          onPressed: _submit,
          child: const Text('添加'),
        ),
      ],
    );
  }
}
