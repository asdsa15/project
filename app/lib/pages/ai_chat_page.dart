import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_state.dart';
import '../widgets/markdown_message_view.dart';
import 'ai_settings_page.dart';

/// AI 对话图片约束（服务端契约：单条消息最多 3 张，单张不超过 2MB）。
const int kAiChatMaxImages = 3;
const int kAiChatMaxImageBytes = 2 * 1024 * 1024;
const String kAiChatImageOnlyMessage = '请看看这张图片';
const String kAiChatPersonalDataPrefsKey = 'ai_use_personal_data';

/// 是否满足发送条件：有文字或有待发送图片，且当前未在发送/上传图片。
bool aiChatCanSend(
  String text,
  List<String> pendingImages, {
  bool sending = false,
  bool uploading = false,
}) {
  if (sending || uploading) {
    return false;
  }
  return text.trim().isNotEmpty || pendingImages.isNotEmpty;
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
  for (final m in RegExp(
    r':::action\s*(\{[\s\S]*?\})\s*:::',
  ).allMatches(raw)) {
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
String aiChatStripActionBlocks(String raw) =>
    raw.replaceAll(RegExp(r':::actions?\s*[\[{][\s\S]*?[\]}]\s*:::'), '').trim();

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
        action['type'] = matched.type.isNotEmpty ? matched.type : action['type'];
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
  const AiChatPage({
    super.key,
    required this.state,
    this.initialQuery,
    this.freshQuery = false,
  });

  @override
  State<AiChatPage> createState() => _AiChatPageState();
}

class _AiChatPageState extends State<AiChatPage> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();

  String? _conversationId;
  List<Map<String, dynamic>> _messages = [];
  List<Map<String, dynamic>> _conversations = [];
  int _windowHours = 5;
  int _windowUsed = 0;
  int _windowLimit = 5000000;
  bool _webSearch = false;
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
  final ImagePicker _imagePicker = ImagePicker();
  final List<String> _pendingImages = [];
  bool _uploadingImage = false;

  /// 新建/切换对话时递增，避免旧对话发起的上传结果落到新对话的待发送列表。
  int _imageUploadEpoch = 0;
  final Set<String> _handledActionKeys = {};
  /// 展开的来源列表（键为消息在 _messages 中的下标）
  final Set<int> _expandedSources = {};
  static const _handledActionsPrefsKey = 'ai_handled_actions';

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    await _loadLocalCache();
    await _loadConversations();
    final q = widget.initialQuery?.trim() ?? '';
    if (q.isNotEmpty && mounted) {
      if (widget.freshQuery) _webSearch = true;
      await _send(text: q, contextMode: widget.freshQuery ? 'fresh' : 'auto');
    }
  }

  @override
  void dispose() {
    _transport?.close();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadLocalCache() async {
    final prefs = await SharedPreferences.getInstance();
    final cachedConvId = prefs.getString('ai_last_conv_id');
    final rawMsgs = prefs.getString('ai_last_messages');
    final savedPersonalData =
        prefs.getBool(kAiChatPersonalDataPrefsKey) ?? true;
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
      if (decoded != null) {
        _conversationId = cachedConvId;
        _messages = decoded;
      }
    });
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

  Future<void> _loadConversations() async {
    if (!widget.state.isConfigured) return;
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
        _error = null;
      });
      // 若本地无消息但服务端有历史会话，自动恢复最近一条（换机不丢）
      if (_messages.isEmpty && list.isNotEmpty) {
        await _openConversation(list.first['conversation_id'].toString());
      }
    } catch (e) {
      if (mounted) setState(() => _error = '加载历史会话失败：$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openConversation(String convId) async {
    setState(() => _loading = true);
    try {
      final msgs = await widget.state.client.getAiConversation(convId);
      if (!mounted) return;
      setState(() {
        _conversationId = convId;
        _messages = msgs;
        _error = null;
        _pendingImages.clear();
        _imageUploadEpoch++;
      });
      await _saveLocalCache();
      _scrollToBottom();
    } catch (e) {
      if (mounted) setState(() => _error = '读取会话失败：$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _startNewConversation() {
    setState(() {
      _conversationId = null;
      _messages = [];
      _error = null;
      _pendingImages.clear();
      _imageUploadEpoch++;
    });
    _saveLocalCache();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent + 120,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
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
  }) async {
    final typed = (text ?? _inputCtrl.text).trim();
    if (!aiChatCanSend(
      typed,
      _pendingImages,
      sending: _sending || _batching,
      uploading: _uploadingImage,
    )) {
      return;
    }
    if (!widget.state.isConfigured) {
      setState(() => _error = '请先在「我的」页面配置服务器地址与 API Key');
      _showErrorSnack(_error!);
      return;
    }
    // 「AI 规划」走独立 /api/ai/plan 流，只发文字目标、不带聊天图片；
    // 其余仍走原 streamAiChat，行为不变。
    final planning = planScene != null && planScene.isNotEmpty;
    // 先快照再清空，避免请求过程中用户继续选图/移除导致请求内容与气泡不一致。
    final imgs = planning ? <String>[] : List<String>.of(_pendingImages);
    final content = aiChatMessageText(typed, imgs);

    if (text == null) _inputCtrl.clear();
    setState(() {
      _sending = true;
      _error = null;
      _statusHint = planning
          ? '正在结合你的生活数据规划…'
          : (_webSearch ? '正在联网搜索实时信息…' : '正在思考…');
      if (!planning) _pendingImages.clear();
      _messages.add({
        'role': 'user',
        'content': content,
        'images': imgs,
      });
      _messages.add({'role': 'assistant', 'content': ''});
    });
    _scrollToBottom();

    try {
      _stopped = false;
      _transport = http.Client();
      final stream = planning
          ? widget.state.client.streamAiPlan(
              transport: _transport!,
              goal: content,
              scene: planScene,
              conversationId: _conversationId,
            )
          : widget.state.client.streamAiChat(
              transport: _transport!,
              conversationId: _conversationId,
              message: content,
              webSearch: _webSearch,
              usePersonalData: _usePersonalData,
              contextMode: contextMode,
              images: imgs.isEmpty ? null : imgs,
            );
      await for (final ev in stream) {
        if (!mounted) break;
        final type = ev['type']?.toString();
        if (type == 'meta') {
          _conversationId =
              ev['conversation_id']?.toString() ?? _conversationId;
          final metaDomains = aiChatParseDataDomains(ev['data_domains']);
          if (metaDomains != null && _messages.isNotEmpty) {
            setState(() => _messages.last['data_domains'] = metaDomains);
          }
        } else if (type == 'status') {
          setState(() => _statusHint = ev['message']?.toString());
        } else if (type == 'delta') {
          final delta = ev['content']?.toString() ?? '';
          setState(() {
            _statusHint = null;
            _messages.last['content'] = '${_messages.last['content']}$delta';
          });
          _scrollToBottom();
        } else if (type == 'replace') {
          // 服务端完成金额/日期归一或剥离非法 :::action 后，覆盖已流式显示的草稿
          final replaced = ev['content']?.toString() ?? '';
          setState(() {
            _statusHint = null;
            _messages.last['content'] = replaced;
          });
        } else if (type == 'done') {
          _messages.last['id'] = ev['message_id'];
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
          // 1.4.7：done 事件带本回合全部操作提案（每条可带自己的 proposal_id）。
          // 兼容旧服务端无 actions 字段：保留正文块解析兜底。
          final rawActions = ev['actions'];
          if (rawActions is List) {
            _messages.last['actions'] = rawActions
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
          }
          setState(() {
            _statusHint = null;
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
        } else if (type == 'error') {
          setState(() {
            _error = ev['message']?.toString() ?? 'AI 回复异常';
            if ((_messages.last['content'] ?? '').toString().isEmpty) {
              _messages.last['content'] = '（发送失败，请稍后重试）';
            }
          });
          _showErrorSnack(_error!);
        }
      }
      await _saveLocalCache();
      await _loadConversations();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = _stopped ? '已停止生成' : e.toString();
          if (_messages.isNotEmpty &&
              (_messages.last['content'] ?? '').toString().isEmpty) {
            _messages.last['content'] = _stopped ? '已停止生成' : '（请求未完成：$e）';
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
        });
      }
    }
  }

  void _showSnack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _savePersonalDataPref(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kAiChatPersonalDataPrefsKey, enabled);
    } catch (_) {}
  }

  /// 点击图片按钮：底部选择拍照 / 从相册选择。
  Future<void> _showImageSourceSheet() async {
    if (_sending || _uploadingImage) {
      return;
    }
    if (aiChatRemainingImageSlots(_pendingImages.length) <= 0) {
      _showSnack('最多添加 $kAiChatMaxImages 张图片');
      return;
    }
    if (!widget.state.isConfigured) {
      setState(() => _error = '请先在「我的」页面配置服务器地址与 API Key');
      return;
    }
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍照'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选择'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (source == null || !mounted) {
      return;
    }
    await _pickAndUploadImage(source);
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
      setState(() => _error = '请先在「我的」页面配置服务器地址与 API Key');
      return;
    }
    final epoch = _imageUploadEpoch;
    XFile? file;
    try {
      file = await _imagePicker.pickImage(
        source: source,
        maxWidth: 1280,
        maxHeight: 1280,
        imageQuality: 70,
      );
    } catch (e) {
      if (mounted) {
        _showSnack('选择图片失败：$e');
      }
      return;
    }
    if (file == null || !mounted || epoch != _imageUploadEpoch) {
      return;
    }
    if (aiChatRemainingImageSlots(_pendingImages.length) <= 0) {
      _showSnack('最多添加 $kAiChatMaxImages 张图片');
      return;
    }
    List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (e) {
      if (mounted) {
        _showSnack('读取图片失败：$e');
      }
      return;
    }
    if (!mounted || epoch != _imageUploadEpoch) {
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
    setState(() => _uploadingImage = true);
    try {
      final res = await widget.state.client.uploadImage(
        base64Encode(bytes),
        mime: mime,
      );
      if (!mounted) {
        return;
      }
      final url = (res['url'] ?? '').toString().trim();
      if (url.isEmpty) {
        throw StateError('服务器未返回图片地址');
      }
      if (epoch != _imageUploadEpoch) {
        return;
      }
      if (aiChatRemainingImageSlots(_pendingImages.length) <= 0) {
        _showSnack('最多添加 $kAiChatMaxImages 张图片');
        return;
      }
      setState(() => _pendingImages.add(url));
    } catch (e) {
      if (mounted && epoch == _imageUploadEpoch) {
        _showSnack('图片上传失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _uploadingImage = false);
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
                    Text(
                      '图片加载失败',
                      style: TextStyle(color: Colors.white70),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showHistorySheet() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.add_comment_outlined),
              title: const Text('开启新对话'),
              onTap: () {
                Navigator.pop(ctx);
                _startNewConversation();
              },
            ),
            const Divider(height: 1),
            if (_conversations.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text('暂无历史会话', style: TextStyle(color: Colors.grey)),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _conversations.length,
                  itemBuilder: (_, i) {
                    final c = _conversations[i];
                    final id = c['conversation_id'].toString();
                    final selected = id == _conversationId;
                    return ListTile(
                      leading: Icon(
                        selected ? Icons.chat : Icons.chat_bubble_outline,
                      ),
                      title: Text(
                        (c['title'] ?? '新对话').toString(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text('${c['message_count']} 条消息'),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline, size: 20),
                        onPressed: () async {
                          await widget.state.client.deleteAiConversation(id);
                          if (id == _conversationId) _startNewConversation();
                          if (ctx.mounted) Navigator.pop(ctx);
                          await _loadConversations();
                        },
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        _openConversation(id);
                      },
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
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
  }

  /// 来源日期展示：纯日期原样显示；带时刻的 ISO 转成北京时间日期，避免跨时区显示成前一天
  String _sourceDateText(Map<String, dynamic> s) {
    final raw = (s['published_at'] ?? '').toString().trim();
    if (raw.isEmpty) return '';
    if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(raw)) return ' · $raw';
    final dt = DateTime.tryParse(raw);
    if (dt == null) return ' · ${raw.length > 10 ? raw.substring(0, 10) : raw}';
    final bj = dt.toUtc().add(const Duration(hours: 8));
    final ymd =
        '${bj.year.toString().padLeft(4, '0')}-${bj.month.toString().padLeft(2, '0')}-${bj.day.toString().padLeft(2, '0')}';
    return ' · $ymd';
  }

  Future<void> _openSourceUrl(String raw) async {
    final uri = Uri.tryParse(raw);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('来源链接无效')));
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开来源链接')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开来源链接')));
      }
    }
  }

  /// 助手消息下方的证据来源列表：默认折叠，展开后显示「来源 [n] 标题 · 日期」，点击打开原文
  Widget _buildSourcesSection(int msgIdx) {
    final raw = _messages[msgIdx]['sources'];
    if (raw is! List) return const SizedBox.shrink();
    final sources = raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    if (sources.isEmpty) return const SizedBox.shrink();
    final expanded = _expandedSources.contains(msgIdx);
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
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
                    '来源（${sources.length}）',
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
          if (expanded)
            for (final s in sources)
              InkWell(
                onTap: () => _openSourceUrl((s['url'] ?? '').toString()),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                    '来源 [${s['index'] ?? '?'}] ${s['title'] ?? ''}${_sourceDateText(s)}',
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.primary,
                      decoration: TextDecoration.underline,
                    ),
                  ),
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
                style: TextStyle(
                  fontSize: 11,
                  color: cs.primary,
                  height: 1.35,
                ),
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
                    onTap: canRemove
                        ? () => _removePendingImage(index)
                        : null,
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
    return Container(
      width: 64,
      height: 64,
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
                              : (type == 'recipe'
                                    ? '已保存到菜谱（可随时撤销）'
                                    : '已处理'))),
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
    final pending = proposals
        .where((p) => !_proposalHandled(msgIdx, p))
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
      final results = <Map<String, dynamic>>[];
      if (rawResults is List) {
        for (final r in rawResults) {
          if (r is Map) results.add(Map<String, dynamic>.from(r));
        }
      }
      // 按 index 匹配；若实现未带 index 则按返回顺序回退。
      final byIndex = <int, Map<String, dynamic>>{};
      final fallback = <Map<String, dynamic>>[];
      for (final r in results) {
        final idx = (r['index'] as num?)?.toInt();
        if (idx == null) {
          fallback.add(r);
        } else {
          byIndex[idx] = r;
        }
      }
      var succeeded = 0;
      var failed = 0;
      String? firstError;
      final succeededReceipts = <Map<String, String?>>[];
      for (var i = 0; i < prepared.length; i++) {
        final x = prepared[i];
        final r = byIndex[i] ?? (i < fallback.length ? fallback[i] : null);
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
          setState(() => _handledActionKeys.remove(x.key));
        }
      }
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
              onPressed: () =>
                  _undoBatch(msgIdx, messenger, succeededReceipts),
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
      messenger.showSnackBar(
        SnackBar(content: Text('批量确认失败，请重试：$e')),
      );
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

  String _fmtTokens(int n) {
    if (n >= 10000)
      return '${(n / 10000).toStringAsFixed(n % 10000 == 0 ? 0 : 1)}万';
    return '$n';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ratio = _windowLimit > 0
        ? (_windowUsed / _windowLimit).clamp(0.0, 1.0)
        : 0.0;

    return Scaffold(
      appBar: AppBar(
        title: const Text('AI 助手'),
        actions: [
          IconButton(
            key: const ValueKey('ai-chat-settings'),
            tooltip: 'AI 助手设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
          IconButton(
            tooltip: '历史会话',
            icon: const Icon(Icons.history),
            onPressed: _showHistorySheet,
          ),
          IconButton(
            tooltip: '新对话',
            icon: const Icon(Icons.add_comment_outlined),
            onPressed: _sending ? null : _startNewConversation,
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
            child: Column(
              children: [
                Row(
                  children: [
                    const Icon(Icons.bolt, size: 16),
                    const SizedBox(width: 6),
                    Text(
                      '近$_windowHours小时额度：${_fmtTokens(_windowUsed)} / ${_fmtTokens(_windowLimit)} tokens',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: ratio,
                          minHeight: 6,
                          color: ratio > 0.85 ? Colors.red : cs.primary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Tooltip(
                      message: '联网搜索只是增强：优先参考实时结果并标注来源；搜索失败或没有结果时，仍由大模型用自身知识回答并提示核实',
                      child: FilterChip(
                        avatar: const Icon(Icons.public, size: 15),
                        label: const Text('联网搜索', style: TextStyle(fontSize: 12)),
                        selected: _webSearch,
                        visualDensity: VisualDensity.compact,
                        onSelected: (v) => setState(() => _webSearch = v),
                      ),
                    ),
                    Tooltip(
                      message: '允许读取你的账本/待办/课表等生成回答，数据不进入搜索词',
                      child: FilterChip(
                        avatar: const Icon(Icons.person_search, size: 15),
                        label: const Text(
                          '个人数据感知',
                          style: TextStyle(fontSize: 12),
                        ),
                        selected: _usePersonalData,
                        visualDensity: VisualDensity.compact,
                        onSelected: (v) {
                          // 默认开启；用户可随时关闭，选择持久化到本地，关闭后请求带 false。
                          setState(() => _usePersonalData = v);
                          _savePersonalDataPref(v);
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (!_llmConfigured)
            Material(
              color: cs.tertiaryContainer,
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
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: cs.onTertiaryContainer,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '尚未配置大模型 · 去设置',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: cs.onTertiaryContainer,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: cs.onTertiaryContainer,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (_error != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              color: cs.errorContainer,
              child: Text(
                _error!,
                style: TextStyle(color: cs.onErrorContainer, fontSize: 12),
              ),
            ),
          Expanded(
            child: _loading && _messages.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                ? SingleChildScrollView(
                    padding: const EdgeInsets.all(24),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.smart_toy_outlined,
                            size: 48,
                            color: cs.primary,
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            'LifeOS AI 助手（流式对话）',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 6),
                          const Text(
                            '历史对话加密同步在你的私有服务器上，换机登录自动恢复。',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.grey, fontSize: 13),
                          ),
                          const SizedBox(height: 14),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              for (final hint in [
                                '今天网上有什么科技大新闻？',
                                '我本月花了多少钱？预算还剩多少？',
                                '帮我制定一周高数复习计划',
                              ])
                                ActionChip(
                                  label: Text(hint),
                                  onPressed: () {
                                    _inputCtrl.text = hint;
                                    _send();
                                  },
                                ),
                            ],
                          ),
                          const SizedBox(height: 18),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.auto_awesome,
                                size: 15,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'AI 规划',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: cs.primary,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              // 1.4.7：规划入口走独立 /api/ai/plan 流（scene: week/budget/meal）
                              for (final entry in const [
                                (
                                  Icons.event_note_outlined,
                                  '这周怎么安排',
                                  'week',
                                ),
                                (
                                  Icons.savings_outlined,
                                  '这个月为什么超支',
                                  'budget',
                                ),
                                (
                                  Icons.restaurant_menu_outlined,
                                  '今晚吃什么',
                                  'meal',
                                ),
                              ])
                                ActionChip(
                                  key: ValueKey('ai-plan-${entry.$3}'),
                                  avatar: Icon(entry.$1, size: 16),
                                  label: Text(entry.$2),
                                  onPressed: (_sending || _batching)
                                      ? null
                                      : () => _send(
                                          text: entry.$2,
                                          planScene: entry.$3,
                                        ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.all(12),
                    itemCount: _messages.length,
                    itemBuilder: (_, i) {
                      final m = _messages[i];
                      final isUser = m['role'] == 'user';
                      final content = (m['content'] ?? '').toString();
                      final userImages = isUser
                          ? aiChatMessageImages(m['images'])
                          : const <String>[];
                      return Align(
                        alignment: isUser
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: GestureDetector(
                          onLongPress: () {
                            Clipboard.setData(ClipboardData(text: content));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已复制消息内容')),
                            );
                          },
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 5),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            constraints: BoxConstraints(
                              maxWidth:
                                  MediaQuery.of(context).size.width * 0.82,
                            ),
                            decoration: BoxDecoration(
                              color: isUser
                                  ? cs.primary
                                  : cs.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: isUser
                                ? Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      if (userImages.isNotEmpty)
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 6,
                                          children: [
                                            for (final url in userImages)
                                              _buildMessageImage(url),
                                          ],
                                        ),
                                      if (userImages.isNotEmpty &&
                                          content.isNotEmpty)
                                        const SizedBox(height: 6),
                                      if (content.isNotEmpty)
                                        Text(
                                          content,
                                          style: TextStyle(
                                            color: cs.onPrimary,
                                            height: 1.45,
                                          ),
                                        ),
                                    ],
                                  )
                                : content.isEmpty
                                ? Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _statusHint ?? '思考中...',
                                        style: TextStyle(color: cs.onSurface),
                                      ),
                                      _buildDataDomainsSection(m),
                                    ],
                                  )
                                : Builder(
                                    builder: (bCtx) {
                                      // 1.4.7：一条助手回复可含 0..8 个提案，逐个按
                                      // proposal_id + 自己的回执渲染独立卡片。
                                      final proposals = aiChatMessageProposals(
                                        m,
                                      );
                                      final visible = proposals.isNotEmpty
                                          ? _stripActionBlock(content)
                                          : content;
                                      final pendingCount = proposals
                                          .where(
                                            (p) => !_proposalHandled(i, p),
                                          )
                                          .length;
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (visible.isNotEmpty)
                                            MarkdownMessageView(
                                              text: visible,
                                              textColor: cs.onSurface,
                                            ),
                                          _buildDataDomainsSection(m),
                                          if (visible.isNotEmpty && !_sending)
                                            Builder(
                                              builder: (_) {
                                                final q = _previousUserQuery(i);
                                                if (q == null || q.isEmpty)
                                                  return const SizedBox.shrink();
                                                return Align(
                                                  alignment:
                                                      Alignment.centerLeft,
                                                  child: TextButton.icon(
                                                    style: TextButton.styleFrom(
                                                      visualDensity:
                                                          VisualDensity.compact,
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 6,
                                                          ),
                                                      minimumSize: const Size(
                                                        0,
                                                        30,
                                                      ),
                                                      tapTargetSize:
                                                          MaterialTapTargetSize
                                                              .shrinkWrap,
                                                    ),
                                                    icon: const Icon(
                                                      Icons.replay,
                                                      size: 15,
                                                    ),
                                                    label: const Text(
                                                      '按原文重查',
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                      ),
                                                    ),
                                                    onPressed: () => _send(
                                                      text: q,
                                                      contextMode: 'fresh',
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                          for (final proposal in proposals)
                                            _buildActionConfirmCard(
                                              bCtx,
                                              i,
                                              proposal,
                                            ),
                                          if (pendingCount >= 2)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                top: 8,
                                              ),
                                              child: SizedBox(
                                                width: double.infinity,
                                                child: FilledButton.tonalIcon(
                                                  key: ValueKey(
                                                    'ai-batch-confirm-$i',
                                                  ),
                                                  onPressed:
                                                      (_batching || _sending)
                                                      ? null
                                                      : () =>
                                                            _confirmAllProposals(
                                                              i,
                                                              proposals,
                                                            ),
                                                  icon: _batching
                                                      ? const SizedBox(
                                                          width: 16,
                                                          height: 16,
                                                          child:
                                                              CircularProgressIndicator(
                                                                strokeWidth: 2,
                                                              ),
                                                        )
                                                      : const Icon(
                                                          Icons.done_all,
                                                          size: 18,
                                                        ),
                                                  label: Text(
                                                    '全部确认（$pendingCount）',
                                                  ),
                                                ),
                                              ),
                                            ),
                                          if (!isUser)
                                            _buildSourcesSection(i),
                                        ],
                                      );
                                    },
                                  ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          Material(
            color: cs.surface,
            elevation: 2,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_pendingImages.isNotEmpty || _uploadingImage)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8, left: 2),
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              for (
                                int i = 0;
                                i < _pendingImages.length;
                                i++
                              )
                                _buildPendingImageThumbnail(i),
                              if (_uploadingImage) _buildUploadingThumbnail(),
                            ],
                          ),
                        ),
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        IconButton(
                          tooltip: _pendingImages.length >= kAiChatMaxImages
                              ? '最多添加 $kAiChatMaxImages 张图片'
                              : '添加图片（拍照/从相册选择）',
                          icon: _uploadingImage
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.add_photo_alternate_outlined),
                          onPressed: (_sending || _uploadingImage)
                              ? null
                              : _showImageSourceSheet,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(8),
                          constraints: const BoxConstraints(
                            minWidth: 42,
                            minHeight: 42,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: TextField(
                            controller: _inputCtrl,
                            minLines: 1,
                            maxLines: 4,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _send(),
                            decoration: InputDecoration(
                              hintText: '问点什么…（长按气泡可复制）',
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: _uploadingImage
                              ? null
                              : _sending
                              ? () {
                                  _stopped = true;
                                  _transport?.close();
                                }
                              : _send,
                          style: FilledButton.styleFrom(
                            shape: const CircleBorder(),
                            padding: const EdgeInsets.all(14),
                          ),
                          child: _sending
                              ? const Icon(
                                  Icons.stop,
                                  semanticLabel: '停止生成',
                                )
                              : const Icon(Icons.send),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
