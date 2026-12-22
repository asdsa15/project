import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_client.dart';

/// LifeOS v1.6 A.6：AI 人设与记忆（`/api/persona*`）的客户端。
///
/// 该服务独立于 [LifeOsApiClient]（不改动公共 API 客户端），复用其 `baseUrl` 与
/// `apiKey`，统一走 `X-API-Key` 鉴权；所有接口只操作当前成员本人的数据。
/// 可注入 [httpClient] 便于单元测试（`package:http/testing.dart` 的 MockClient）。
class PersonaService {
  PersonaService(
    this.client, {
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
  }) : _http = httpClient ?? http.Client();

  final LifeOsApiClient client;
  final http.Client _http;
  final Duration timeout;

  String get _base => client.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> get _headers {
    final key = client.apiKey.trim();
    return <String, String>{
      'Content-Type': 'application/json',
      if (key.isNotEmpty) 'X-API-Key': key,
    };
  }

  Map<String, String> get _authHeaders {
    final key = client.apiKey.trim();
    return <String, String>{if (key.isNotEmpty) 'X-API-Key': key};
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final uri = Uri.parse('$_base$path');
    late http.Response res;
    switch (method) {
      case 'GET':
        res = await _http.get(uri, headers: _headers).timeout(timeout);
        break;
      case 'PUT':
        res = await _http
            .put(
              uri,
              headers: _headers,
              body: jsonEncode(body ?? const <String, dynamic>{}),
            )
            .timeout(timeout);
        break;
      case 'POST':
        res = await _http
            .post(
              uri,
              headers: _headers,
              body: jsonEncode(body ?? const <String, dynamic>{}),
            )
            .timeout(timeout);
        break;
      case 'PATCH':
        res = await _http
            .patch(
              uri,
              headers: _headers,
              body: jsonEncode(body ?? const <String, dynamic>{}),
            )
            .timeout(timeout);
        break;
      case 'DELETE':
        // 与 api_client 保持一致：DELETE 不携带空 JSON 请求体，避免 Fastify 报 400。
        res = await _http.delete(uri, headers: _authHeaders).timeout(timeout);
        break;
      default:
        throw ArgumentError('Unsupported method: $method');
    }

    dynamic rawDecoded;
    if (res.bodyBytes.isNotEmpty) {
      try {
        rawDecoded = jsonDecode(utf8.decode(res.bodyBytes));
      } catch (_) {
        rawDecoded = null;
      }
    }
    final decoded = rawDecoded is Map
        ? Map<String, dynamic>.from(rawDecoded)
        : <String, dynamic>{};

    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = (decoded['message'] ?? decoded['error'] ?? '请求失败').toString();
      throw ApiException(res.statusCode, msg.trim().isEmpty ? '请求失败' : msg);
    }
    if (rawDecoded is! Map) {
      throw ApiException(res.statusCode, '响应格式异常');
    }
    return decoded;
  }

  /// GET /api/persona：预设 + 当前人设 + 画像（已剔除过期约束）+ 有效记忆 + 内置能力开关。
  Future<PersonaSettingsView> fetch() async {
    final json = await _send('GET', '/api/persona');
    return PersonaSettingsView.fromJson(json);
  }

  /// PUT /api/persona：persona / human / capabilities 均可选；传 [preset] 表示整份套用该预设。
  Future<PersonaSettingsView> save({
    Map<String, dynamic>? persona,
    Map<String, dynamic>? human,
    Map<String, dynamic>? capabilities,
    String? preset,
  }) async {
    final body = <String, dynamic>{};
    if (preset != null) body['preset'] = preset;
    if (persona != null) body['persona'] = persona;
    if (human != null) body['human'] = human;
    if (capabilities != null) body['capabilities'] = capabilities;
    final json = await _send('PUT', '/api/persona', body: body);
    return PersonaSettingsView.fromJson(json);
  }

  /// POST /api/persona/memories：显式写入一条记忆（201）。
  Future<PersonaMemory> addMemory({
    required String content,
    String category = 'preference',
    String? expiresAt,
  }) async {
    final body = <String, dynamic>{
      'content': content,
      'category': category,
      if (expiresAt != null && expiresAt.trim().isNotEmpty) 'expires_at': expiresAt,
    };
    final json = await _send('POST', '/api/persona/memories', body: body);
    final raw = json['memory'];
    return PersonaMemory.fromJson(
      raw is Map ? Map<String, dynamic>.from(raw) : const <String, dynamic>{},
    );
  }

  /// DELETE /api/persona/memories/:id：撤销本人一条记忆（服务端软撤销）。
  Future<void> revokeMemory(String id) async {
    await _send('DELETE', '/api/persona/memories/${Uri.encodeComponent(id)}');
  }

  /// POST /api/persona/reset：scope=settings（人设/画像/能力回默认，记忆保留）、
  /// memories（清空记忆）、all（全部重置）。
  Future<PersonaSettingsView> reset({String scope = 'settings'}) async {
    final json = await _send(
      'POST',
      '/api/persona/reset',
      body: <String, dynamic>{'scope': scope},
    );
    return PersonaSettingsView.fromJson(json);
  }

  /// §10.3.4 PATCH /api/persona/memories/:id：纠正一条记忆（内容/分类/过期时间）。
  Future<PersonaMemory> updateMemory(
    String id, {
    String? content,
    String? category,
    String? expiresAt,
    bool clearExpiresAt = false,
  }) async {
    final body = <String, dynamic>{
      if (content != null) 'content': content,
      if (category != null) 'category': category,
      if (clearExpiresAt) 'expires_at': null,
      if (expiresAt != null && expiresAt.trim().isNotEmpty) 'expires_at': expiresAt,
    };
    final json = await _send(
      'PATCH',
      '/api/persona/memories/${Uri.encodeComponent(id)}',
      body: body,
    );
    final raw = json['memory'];
    return PersonaMemory.fromJson(
      raw is Map ? Map<String, dynamic>.from(raw) : const <String, dynamic>{},
    );
  }

  /// §10.3.4 PUT /api/persona/bindings：按角色/场景绑定人设预设（仅映射，不改权限）。
  /// [roleBindings] 值传空字符串表示解除该角色绑定。
  Future<PersonaSettingsView> updateBindings(
    Map<String, String?> roleBindings,
  ) async {
    final body = <String, dynamic>{
      'role_bindings': roleBindings.map(
        (k, v) => MapEntry(k, (v == null || v.isEmpty) ? '' : v),
      ),
    };
    final json = await _send('PUT', '/api/persona/bindings', body: body);
    final view = json['view'];
    if (view is Map) {
      return PersonaSettingsView.fromJson(Map<String, dynamic>.from(view));
    }
    return PersonaSettingsView.fromJson(json);
  }

  /// §10.3.4 GET /api/persona/export：导出人设/画像/能力/有效记忆 JSON（不含硬边界）。
  Future<Map<String, dynamic>> exportJson() async {
    return await _send('GET', '/api/persona/export');
  }

  /// §10.3.4 POST /api/persona/import：默认只预览（confirm=false），confirm=true 才写入。
  Future<PersonaImportResult> importJson(
    Map<String, dynamic> data, {
    bool confirm = false,
  }) async {
    final json = await _send(
      'POST',
      '/api/persona/import',
      body: <String, dynamic>{'data': data, 'confirm': confirm},
    );
    return PersonaImportResult.fromJson(json);
  }

  /// §10.3.4 POST /api/persona/adjust：对话调整人设，先生成提案（两句预览）。
  Future<PersonaAdjustProposal> proposeAdjust({
    String? instruction,
    Map<String, dynamic>? patch,
    Map<String, dynamic>? human,
  }) async {
    final body = <String, dynamic>{
      if (instruction != null && instruction.trim().isNotEmpty)
        'instruction': instruction.trim(),
      if (patch != null && patch.isNotEmpty) 'patch': patch,
      if (human != null && human.isNotEmpty) 'human': human,
    };
    final json = await _send('POST', '/api/persona/adjust', body: body);
    return PersonaAdjustProposal.fromJson(json);
  }

  /// §10.3.4 POST /api/persona/adjust/:id/confirm：确认应用调整提案。
  Future<PersonaSettingsView> confirmAdjust(String proposalId) async {
    final json = await _send(
      'POST',
      '/api/persona/adjust/${Uri.encodeComponent(proposalId)}/confirm',
      body: const <String, dynamic>{},
    );
    final view = json['view'];
    if (view is Map) {
      return PersonaSettingsView.fromJson(Map<String, dynamic>.from(view));
    }
    return fetch();
  }

  /// §10.3.4 POST /api/persona/adjust/:id/cancel：取消调整提案。
  Future<void> cancelAdjust(String proposalId) async {
    await _send(
      'POST',
      '/api/persona/adjust/${Uri.encodeComponent(proposalId)}/cancel',
      body: const <String, dynamic>{},
    );
  }
}

/* ------------------------------------------------------------------ */
/* 视图模型                                                             */
/* ------------------------------------------------------------------ */

String _s(dynamic v) => v == null ? '' : v.toString();

int _i(dynamic v, int fallback) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

bool _b(dynamic v, bool fallback) {
  if (v is bool) return v;
  return fallback;
}

Map<String, dynamic> _m(dynamic v) =>
    v is Map ? v.map((k, val) => MapEntry(k.toString(), val)) : <String, dynamic>{};

List<String> _strList(dynamic v) =>
    v is List ? v.map((e) => _s(e)).where((e) => e.isNotEmpty).toList() : <String>[];

class PersonaCustomBlock {
  const PersonaCustomBlock({
    this.label = '',
    this.description = '',
    this.value = '',
    this.limit = 300,
  });

  final String label;
  final String description;
  final String value;
  final int limit;

  factory PersonaCustomBlock.fromJson(Map<String, dynamic> j) => PersonaCustomBlock(
        label: _s(j['label']),
        description: _s(j['description']),
        value: _s(j['value']),
        limit: _i(j['limit'], 300),
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'label': label.trim(),
        if (description.trim().isNotEmpty) 'description': description.trim(),
        'value': value.trim(),
        'limit': limit.clamp(1, 300),
      };
}

class PersonaConfig {
  const PersonaConfig({
    this.preset = 'butler',
    this.name = '',
    this.identity = '',
    this.tone = 'calm',
    this.verbosity = 'short',
    this.address = '你',
    this.emoji = false,
    this.catchphrase = '',
    this.focus = const <String>[],
    this.adviceStyle = 'action',
    this.avoidWords = const <String>[],
    this.customBlocks = const <PersonaCustomBlock>[],
    this.customText = '',
    this.roleBindings = const <String, String>{},
  });

  final String preset;
  final String name;
  final String identity;
  final String tone;
  final String verbosity;
  final String address;
  final bool emoji;
  final String catchphrase;
  final List<String> focus;
  final String adviceStyle;
  final List<String> avoidWords;
  final List<PersonaCustomBlock> customBlocks;

  /// §10.3.4 用户自定义人设补充文本（≤1200 字，试验值）。
  final String customText;

  /// §10.3.4 角色/场景 → 预设 id 映射（仅表达风格，不改变权限）。
  final Map<String, String> roleBindings;

  factory PersonaConfig.fromJson(Map<String, dynamic> j) {
    final rawBlocks = j['custom_blocks'];
    final rawBindings = j['role_bindings'] ?? j['roleBindings'];
    final bindings = <String, String>{};
    if (rawBindings is Map) {
      rawBindings.forEach((k, v) {
        final value = _s(v).trim();
        if (value.isNotEmpty) bindings[k.toString()] = value;
      });
    }
    return PersonaConfig(
      preset: _s(j['preset']).isEmpty ? 'butler' : _s(j['preset']),
      name: _s(j['name']),
      identity: _s(j['identity']),
      tone: _s(j['tone']).isEmpty ? 'calm' : _s(j['tone']),
      verbosity: _s(j['verbosity']).isEmpty ? 'short' : _s(j['verbosity']),
      address: _s(j['address']).isEmpty ? '你' : _s(j['address']),
      emoji: _b(j['emoji'], false),
      catchphrase: _s(j['catchphrase']),
      focus: _strList(j['focus']),
      adviceStyle: _s(j['advice_style']).isEmpty ? 'action' : _s(j['advice_style']),
      avoidWords: _strList(j['avoid_words']),
      customBlocks: rawBlocks is List
          ? rawBlocks
              .whereType<Map>()
              .map((e) => PersonaCustomBlock.fromJson(Map<String, dynamic>.from(e)))
              .toList()
          : const <PersonaCustomBlock>[],
      customText: _s(j['custom_text'] ?? j['customText']),
      roleBindings: bindings,
    );
  }

  /// 用于 PUT /api/persona 的 `persona` 补丁体（不携带 preset，避免误触发整份重置）。
  Map<String, dynamic> toPatchJson() => <String, dynamic>{
        'name': name.trim(),
        'identity': identity.trim(),
        'tone': tone,
        'verbosity': verbosity,
        'address': address,
        'emoji': emoji,
        'catchphrase': catchphrase.trim(),
        'focus': focus,
        'advice_style': adviceStyle,
        'avoid_words': avoidWords,
        'custom_blocks': customBlocks.map((b) => b.toJson()).toList(),
        'custom_text': customText.trim(),
        'role_bindings': roleBindings,
      };
}

class HumanConstraint {
  const HumanConstraint({required this.text, this.expiresOn});

  final String text;

  /// YYYY-MM-DD（北京时间自然日，含当日有效）；null 表示长期有效。
  final String? expiresOn;

  factory HumanConstraint.fromJson(Map<String, dynamic> j) {
    final exp = j['expires_on'];
    return HumanConstraint(
      text: _s(j['text']),
      expiresOn: exp == null || _s(exp).trim().isEmpty ? null : _s(exp),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'text': text.trim(),
        'expires_on': (expiresOn == null || expiresOn!.trim().isEmpty) ? null : expiresOn,
      };
}

class HumanProfile {
  const HumanProfile({
    this.nickname = '',
    this.city = '',
    this.occupation = '',
    this.financeGoal = '',
    this.sleepTarget = '',
    this.allergies = const <String>[],
    this.constraints = const <HumanConstraint>[],
  });

  final String nickname;
  final String city;
  final String occupation;
  final String financeGoal;
  final String sleepTarget;
  final List<String> allergies;
  final List<HumanConstraint> constraints;

  factory HumanProfile.fromJson(Map<String, dynamic> j) {
    final rawConstraints = j['constraints'];
    return HumanProfile(
      nickname: _s(j['nickname']),
      city: _s(j['city']),
      occupation: _s(j['occupation']),
      financeGoal: _s(j['finance_goal']),
      sleepTarget: _s(j['sleep_target']),
      allergies: _strList(j['allergies']),
      constraints: rawConstraints is List
          ? rawConstraints
              .whereType<Map>()
              .map((e) => HumanConstraint.fromJson(Map<String, dynamic>.from(e)))
              .where((e) => e.text.trim().isNotEmpty)
              .toList()
          : const <HumanConstraint>[],
    );
  }

  Map<String, dynamic> toPatchJson() => <String, dynamic>{
        'nickname': nickname.trim(),
        'city': city.trim(),
        'occupation': occupation.trim(),
        'finance_goal': financeGoal.trim(),
        'sleep_target': sleepTarget.trim(),
        'allergies': allergies,
        'constraints': constraints.map((c) => c.toJson()).toList(),
      };
}

class AiCapabilities {
  const AiCapabilities({this.webSearch = true, this.personalData = true});

  final bool webSearch;
  final bool personalData;

  factory AiCapabilities.fromJson(Map<String, dynamic> j) => AiCapabilities(
        webSearch: _b(j['web_search'], true),
        personalData: _b(j['personal_data'], true),
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'web_search': webSearch,
        'personal_data': personalData,
      };
}

class PersonaMemory {
  const PersonaMemory({
    required this.id,
    required this.content,
    this.category = 'preference',
    this.source = 'explicit',
    this.active = true,
    this.expired = false,
    this.expiresAt,
    this.createdAt = '',
  });

  final String id;
  final String content;
  final String category;
  final String source;
  final bool active;
  final bool expired;
  final String? expiresAt;
  final String createdAt;

  factory PersonaMemory.fromJson(Map<String, dynamic> j) {
    final exp = j['expires_at'];
    return PersonaMemory(
      id: _s(j['id']),
      content: _s(j['content']),
      category: _s(j['category']).isEmpty ? 'preference' : _s(j['category']),
      source: _s(j['source']).isEmpty ? 'explicit' : _s(j['source']),
      active: _b(j['active'], true),
      expired: _b(j['expired'], false),
      expiresAt: exp == null || _s(exp).trim().isEmpty ? null : _s(exp),
      createdAt: _s(j['created_at']),
    );
  }
}

class PersonaPreset {
  const PersonaPreset({
    required this.id,
    required this.name,
    required this.tagline,
    required this.example,
    required this.persona,
  });

  final String id;
  final String name;
  final String tagline;
  final String example;
  final PersonaConfig persona;

  factory PersonaPreset.fromJson(Map<String, dynamic> j) => PersonaPreset(
        id: _s(j['id']),
        name: _s(j['name']),
        tagline: _s(j['tagline']),
        example: _s(j['example']),
        persona: PersonaConfig.fromJson(_m(j['persona'])),
      );
}

/// §10.3.4 对话调整提案的两句预览。
class PersonaAdjustPreview {
  const PersonaAdjustPreview({
    this.sentences = const <String>[],
    this.text = '',
    this.changedKeys = const <String>[],
  });

  final List<String> sentences;
  final String text;
  final List<String> changedKeys;

  factory PersonaAdjustPreview.fromJson(Map<String, dynamic> j) {
    final raw = j['sentences'];
    final list = raw is List
        ? raw.map((e) => _s(e).trim()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    return PersonaAdjustPreview(
      sentences: list,
      text: _s(j['text']),
      changedKeys: _strList(j['changed_keys']),
    );
  }

  /// 预览展示文案：优先两句 sentences，其次 text，最后兜底一句。
  List<String> get displayLines {
    if (sentences.isNotEmpty) return sentences;
    if (text.trim().isNotEmpty) {
      return text
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return const <String>[];
  }
}

/// §10.3.4 对话调整提案（pending → applied / cancelled / expired）。
class PersonaAdjustProposal {
  const PersonaAdjustProposal({
    required this.proposalId,
    this.status = 'pending',
    this.patch = const <String, dynamic>{},
    this.preview = const PersonaAdjustPreview(),
    this.createdAt = '',
    this.expiresAt = '',
  });

  final String proposalId;
  final String status;
  final Map<String, dynamic> patch;
  final PersonaAdjustPreview preview;
  final String createdAt;
  final String expiresAt;

  factory PersonaAdjustProposal.fromJson(Map<String, dynamic> j) {
    final rawPatch = j['patch'];
    final rawPreview = j['preview'];
    return PersonaAdjustProposal(
      proposalId: _s(j['proposal_id'] ?? j['id']),
      status: _s(j['status']).isEmpty ? 'pending' : _s(j['status']),
      patch: rawPatch is Map
          ? rawPatch.map((k, v) => MapEntry(k.toString(), v))
          : const <String, dynamic>{},
      preview: PersonaAdjustPreview.fromJson(_m(rawPreview)),
      createdAt: _s(j['created_at']),
      expiresAt: _s(j['expires_at']),
    );
  }
}

/// §10.3.4 导入人设 JSON 的结果（默认预览，confirm 后 applied=true）。
class PersonaImportResult {
  const PersonaImportResult({
    this.applied = false,
    this.preview = true,
    this.changedKeys = const <String>[],
    this.wouldImport = 0,
    this.imported = 0,
    this.skipped = const <String>[],
    this.totalCharsAfter = 0,
    this.memoryTotalLimit = 2000,
  });

  final bool applied;
  final bool preview;
  final List<String> changedKeys;
  final int wouldImport;
  final int imported;
  final List<String> skipped;
  final int totalCharsAfter;
  final int memoryTotalLimit;

  factory PersonaImportResult.fromJson(Map<String, dynamic> j) {
    final rawMem = _m(j['memories']);
    final rawLimits = _m(j['limits']);
    final skipped = <String>[];
    final rawSkipped = rawMem['skipped'];
    if (rawSkipped is List) {
      for (final e in rawSkipped) {
        if (e is Map) {
          final idx = e['index'];
          final reason = _s(e['reason']);
          skipped.add('第 ${idx ?? '?'} 条：${reason.isEmpty ? '跳过' : reason}');
        } else if (_s(e).trim().isNotEmpty) {
          skipped.add(_s(e).trim());
        }
      }
    }
    return PersonaImportResult(
      applied: _b(j['applied'], false),
      preview: _b(j['preview'], true),
      changedKeys: _strList(j['changed_keys']),
      wouldImport: _i(rawMem['would_import'], 0),
      imported: _i(rawMem['imported'], 0),
      skipped: skipped,
      totalCharsAfter: _i(rawMem['total_chars_after'], 0),
      memoryTotalLimit: _i(rawLimits['memory_total_chars'], 2000),
    );
  }
}

class PersonaSettingsView {
  const PersonaSettingsView({
    this.presets = const <PersonaPreset>[],
    this.persona = const PersonaConfig(),
    this.human = const HumanProfile(),
    this.capabilities = const AiCapabilities(),
    this.memories = const <PersonaMemory>[],
    this.memoryLimit = 100,
    this.today = '',
    this.limits = const <String, dynamic>{},
    this.usage = const <String, dynamic>{},
    this.roleBindingKeys = const <String>[],
  });

  final List<PersonaPreset> presets;
  final PersonaConfig persona;
  final HumanProfile human;
  final AiCapabilities capabilities;
  final List<PersonaMemory> memories;
  final int memoryLimit;

  /// 服务端给出的北京时间今天（YYYY-MM-DD），用于日期选择器的初始值。
  final String today;

  /// §10.3.4 限额/用量/角色绑定键（旧服务端缺失时用本地默认值兜底）。
  final Map<String, dynamic> limits;
  final Map<String, dynamic> usage;
  final List<String> roleBindingKeys;

  /// 人设自定义补充文本上限（试验值 1200 字）。
  int get customTextLimit {
    final n = _i(limits['persona_custom_text_chars'], 0);
    return n > 0 ? n : 1200;
  }

  /// 有效记忆总字数上限（试验值 2000 字）。
  int get memoryTotalLimit {
    final n = _i(limits['memory_total_chars'], 0);
    return n > 0 ? n : 2000;
  }

  int get memoryContentLimit {
    final n = _i(limits['memory_content_chars'], 0);
    return n > 0 ? n : 200;
  }

  /// 当前有效记忆总字数：优先服务端 usage，其次本地求和。
  int get memoryTotalChars {
    if (usage.containsKey('memory_total_chars')) {
      return _i(usage['memory_total_chars'], 0);
    }
    return memories.fold<int>(0, (sum, m) => sum + m.content.length);
  }

  /// 当前自定义文本字数：优先服务端 usage，其次本地。
  int get customTextChars {
    if (usage.containsKey('custom_text_chars')) {
      return _i(usage['custom_text_chars'], 0);
    }
    return persona.customText.length;
  }

  factory PersonaSettingsView.fromJson(Map<String, dynamic> j) {
    final rawPresets = j['presets'];
    final rawMemories = j['memories'];
    final rawLimits = j['limits'];
    final rawUsage = j['usage'];
    return PersonaSettingsView(
      presets: rawPresets is List
          ? rawPresets
              .whereType<Map>()
              .map((e) => PersonaPreset.fromJson(Map<String, dynamic>.from(e)))
              .toList()
          : const <PersonaPreset>[],
      persona: PersonaConfig.fromJson(_m(j['persona'])),
      human: HumanProfile.fromJson(_m(j['human'])),
      capabilities: AiCapabilities.fromJson(_m(j['capabilities'])),
      memories: rawMemories is List
          ? rawMemories
              .whereType<Map>()
              .map((e) => PersonaMemory.fromJson(Map<String, dynamic>.from(e)))
              .toList()
          : const <PersonaMemory>[],
      memoryLimit: _i(j['memory_limit'], 100),
      today: _s(j['today']),
      limits: rawLimits is Map
          ? rawLimits.map((k, v) => MapEntry(k.toString(), v))
          : const <String, dynamic>{},
      usage: rawUsage is Map
          ? rawUsage.map((k, v) => MapEntry(k.toString(), v))
          : const <String, dynamic>{},
      roleBindingKeys: _strList(j['role_binding_keys']),
    );
  }
}
