import 'dart:convert';

import 'package:http/http.dart' as http;

class ApiException implements Exception {
  final int statusCode;
  final String message;
  ApiException(this.statusCode, this.message);

  @override
  String toString() => 'HTTP $statusCode: $message';
}

/// 构造 `POST /api/briefings/generate` 的请求体（1.4.8）。
///
/// `city / province / district` 为空或纯空白时不发送该字段：旧版在定位只拿到坐标
/// （逆地理失败）时会把 `city: ""`、`province: ""` 发出去，服务端返回 400。
/// 省略后服务端回退到成员设置的 weather_*，省份仍缺再由城市离线推导。
Map<String, dynamic> buildBriefingGenerateBody({
  String? city,
  String? province,
  String? district,
  bool includeAiDeals = true,
  List<String>? customTopics,
  List<String>? customUrls,
  int? newsCount,
  bool force = true,
}) {
  String? nonBlank(String? v) {
    final t = v?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  final c = nonBlank(city);
  final p = nonBlank(province);
  final d = nonBlank(district);
  return {
    'city': ?c,
    'province': ?p,
    'district': ?d,
    'include_ai_deals': includeAiDeals,
    if (customTopics != null && customTopics.isNotEmpty)
      'custom_topics': customTopics,
    if (customUrls != null && customUrls.isNotEmpty) 'custom_urls': customUrls,
    'news_count': ?newsCount,
    'force': force,
  };
}

class LifeOsApiClient {
  /// 全局复用单个 HTTP Keep-Alive 连接池，避免 Tailscale 高延迟下并发短连接握手超时
  static final http.Client _http = http.Client();
  static final _pages = <String, (String, Map<String, dynamic>)>{};
  static String _account = '';
  static void resetPages() {
    _pages.clear();
    _account = '';
  }

  final String baseUrl;
  final String apiKey;

  LifeOsApiClient({required this.baseUrl, required this.apiKey});

  String get _cleanBase => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  String fullUrl(String path) =>
      path.startsWith('http') ? path : '$_cleanBase$path';

  /// 供 Image.network 等资源加载使用的绝对地址（相对路径自动拼上服务器根地址）。
  String absoluteUrl(String path) => fullUrl(path);

  Map<String, String> get authHeaders => {
    if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
  };

  /// 加载受保护的图片资源时附带的鉴权头。
  Map<String, String> get assetHeaders => authHeaders;

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    ...authHeaders,
  };

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final uri = Uri.parse('$_cleanBase$path');
    final account = '$_cleanBase\n$apiKey';
    if (account != _account) {
      resetPages();
      _account = account;
    }
    final cached = _pages[path];
    late http.Response res;
    switch (method) {
      case 'GET':
        res = await _http
            .get(
              uri,
              headers: {
                ...authHeaders,
                if (cached != null) 'If-None-Match': cached.$1,
              },
            )
            .timeout(timeout);
        if (res.statusCode == 304 && cached != null) return cached.$2;
        break;
      case 'POST':
        res = await _http
            .post(
              uri,
              headers: _headers,
              body: body != null ? jsonEncode(body) : '{}',
            )
            .timeout(timeout);
        break;
      case 'PUT':
        res = await _http
            .put(uri, headers: _headers, body: jsonEncode(body ?? {}))
            .timeout(timeout);
        break;
      case 'PATCH':
        res = await _http
            .patch(uri, headers: _headers, body: jsonEncode(body ?? {}))
            .timeout(timeout);
        break;
      case 'DELETE':
        // Fastify 收到空请求体但带 Content-Type: application/json 会直接报 400，因此 DELETE 仅传鉴权头
        res = await _http.delete(uri, headers: authHeaders).timeout(timeout);
        break;
      default:
        throw ArgumentError('Unsupported method: $method');
    }

    final dynamic rawDecoded = res.body.isNotEmpty
        ? jsonDecode(utf8.decode(res.bodyBytes))
        : <String, dynamic>{};
    final decoded = rawDecoded is Map
        ? Map<String, dynamic>.from(rawDecoded)
        : <String, dynamic>{};

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ApiException(
        res.statusCode,
        (decoded['message'] ?? decoded['error'] ?? '请求失败').toString(),
      );
    }
    // 1.4.7：AI 设置等接口按契约必须返回 JSON 对象；非对象响应统一视为接口异常。
    if (rawDecoded is! Map) {
      throw ApiException(res.statusCode, '响应格式异常');
    }
    final tag = res.headers['etag'];
    if (method == 'GET' &&
        tag != null &&
        path.contains('?limit=2000&offset=') &&
        _account == account) {
      if (_pages.length >= 48) _pages.remove(_pages.keys.first);
      _pages[path] = (tag, decoded);
    }
    return decoded;
  }

  Future<Map<String, dynamic>> healthz() => _request('GET', '/healthz');

  Future<Map<String, dynamic>> me() => _request('GET', '/api/me');

  Future<Map<String, dynamic>> getTodayBriefing() =>
      _request('GET', '/api/briefings/today');

  Future<Map<String, dynamic>> generateBriefing({
    String? city,
    String? province,
    String? district,
    bool includeAiDeals = true,
    List<String>? customTopics,
    List<String>? customUrls,
    int? newsCount,
    bool force = true,
  }) => _request(
    'POST',
    '/api/briefings/generate',
    body: buildBriefingGenerateBody(
      city: city,
      province: province,
      district: district,
      includeAiDeals: includeAiDeals,
      customTopics: customTopics,
      customUrls: customUrls,
      newsCount: newsCount,
      force: force,
    ),
    timeout: const Duration(seconds: 95),
  );

  /// 解析资源列表响应：新协议键名为 `items`，旧协议为 `rows`。
  static List<Map<String, dynamic>> _extractRows(Map<String, dynamic> res) {
    final raw = res['items'] ?? res['rows'];
    if (raw is! List) return <Map<String, dynamic>>[];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  /// 拉取单个资源的完整列表（向后兼容：默认仍走旧 offset 协议，传入 cursor 时
  /// 走键集游标分页直到 has_more=false）。
  Future<List<Map<String, dynamic>>> listResource(
    String resource, {
    int pageSize = 2000,
    String? cursor,
  }) async {
    if (pageSize < 1) throw ArgumentError.value(pageSize, 'pageSize');
    if (cursor != null && cursor.isNotEmpty) {
      final all = <Map<String, dynamic>>[];
      var next = cursor;
      while (true) {
        final res = await _request(
          'GET',
          '/api/$resource?limit=$pageSize&cursor=${Uri.encodeQueryComponent(next)}',
        );
        final rows = _extractRows(res);
        all.addAll(rows);
        final nextCursor = res['next_cursor']?.toString();
        if (res['has_more'] != true ||
            nextCursor == null ||
            nextCursor.isEmpty ||
            nextCursor == next) {
          return all;
        }
        next = nextCursor;
      }
    }
    final all = <Map<String, dynamic>>[];
    final ids = <String>{};
    while (true) {
      final res = await _request(
        'GET',
        '/api/$resource?limit=$pageSize&offset=${all.length}',
      );
      final rows = _extractRows(res);
      for (final row in rows) {
        if (row['id'] != null && !ids.add(row['id'].toString())) {
          throw StateError('分页时数据已变化，请刷新');
        }
      }
      all.addAll(rows);
      final next = res['next_offset'];
      if (next == null) {
        if (!res.containsKey('next_offset') && rows.length >= pageSize) {
          throw StateError('服务器尚未支持完整分页，请更新服务端');
        }
        return all;
      }
      if (rows.isEmpty || next != all.length) throw StateError('分页响应无效');
    }
  }

  /// 单资源增量分页：`GET /api/:resource?after_seq=<afterSeq>&limit=<limit>`。
  ///
  /// 统一返回 `{items: List<Map<String,dynamic>>, has_more: bool,
  /// next_cursor: String?, next_seq: int?}`。若服务端仍是旧 offset 协议
  /// （响应不含 items/has_more/next_cursor/next_seq，仅 rows/next_offset），
  /// 回退到 [listResource] 拉全量并返回 `has_more:false, next_seq:null`，
  /// 保证旧服务端与旧测试桩仍可完整同步。
  Future<Map<String, dynamic>> listResourceAfter(
    String resource,
    int afterSeq, {
    int limit = 500,
  }) async {
    final res = await _request(
      'GET',
      '/api/$resource?after_seq=$afterSeq&limit=$limit',
    );
    final isKeySetProtocol =
        res.containsKey('has_more') ||
        res.containsKey('next_cursor') ||
        res.containsKey('next_seq') ||
        res.containsKey('items');
    if (!isKeySetProtocol) {
      final rows = await listResource(resource);
      return <String, dynamic>{
        'items': rows,
        'has_more': false,
        'next_cursor': null,
        'next_seq': null,
        // 标记这是旧协议返回的「全量列表」，调用方应整表替换而不是增量合并。
        'legacy': true,
      };
    }
    final items = _extractRows(res);
    final rawNextCursor = res['next_cursor'];
    final nextCursor = rawNextCursor == null ? null : rawNextCursor.toString();
    final rawNextSeq = res['next_seq'];
    final nextSeq = rawNextSeq is num ? rawNextSeq.toInt() : null;
    return <String, dynamic>{
      'items': items,
      'has_more': res['has_more'] == true,
      'next_cursor': (nextCursor == null || nextCursor.isEmpty)
          ? null
          : nextCursor,
      'next_seq': nextSeq,
    };
  }

  /// 回收站列表：`GET /api/recycle`（自动跟随 next_cursor 翻完所有页）。
  /// 返回 `{items: [{resource,id,title,summary,deleted_at,updated_at}],
  /// has_more:false, next_cursor:null}`；服务端若用 deletedAt 也会补成 deleted_at。
  Future<Map<String, dynamic>> listRecycleBin() async {
    final all = <Map<String, dynamic>>[];
    String? cursor;
    var guard = 0;
    while (true) {
      if (++guard > 200) break;
      final path = (cursor == null || cursor.isEmpty)
          ? '/api/recycle'
          : '/api/recycle?cursor=${Uri.encodeQueryComponent(cursor)}';
      final res = await _request('GET', path);
      final raw = res['items'] ?? res['rows'];
      final items = raw is List
          ? raw.whereType<Map>().map((e) {
              final m = Map<String, dynamic>.from(e);
              if (m['deleted_at'] == null && m['deletedAt'] != null) {
                m['deleted_at'] = m['deletedAt'];
              }
              return m;
            }).toList()
          : <Map<String, dynamic>>[];
      all.addAll(items);
      final next = res['next_cursor']?.toString();
      if (res['has_more'] != true || next == null || next.isEmpty) {
        return <String, dynamic>{
          'items': all,
          'has_more': false,
          'next_cursor': null,
        };
      }
      cursor = next;
    }
    return <String, dynamic>{
      'items': all,
      'has_more': false,
      'next_cursor': null,
    };
  }

  Future<Map<String, dynamic>> commitAction(Map<String, dynamic> body) =>
      _request('POST', '/api/actions/commit', body: body);

  /// 撤销一次已提交动作（传 commit 返回的 result id）；服务端保留回执，重复撤销幂等
  Future<Map<String, dynamic>> undoAction(String id) =>
      _request('POST', '/api/actions/undo', body: {'id': id});

  Future<Map<String, dynamic>> upsertResource(
    String resource,
    Map<String, dynamic> row,
  ) => _request('PUT', '/api/$resource', body: row);

  Future<Map<String, dynamic>> deleteResource(String resource, String id) =>
      _request('DELETE', '/api/$resource/${Uri.encodeComponent(id)}');

  /// 恢复回收站中的一条记录：`POST /api/:resource/:id/restore`。
  Future<void> restoreResource(String resource, String id) async {
    await _request('POST', '/api/$resource/${Uri.encodeComponent(id)}/restore');
  }

  Future<List<Map<String, dynamic>>> listMembers() async {
    final res = await _request('GET', '/api/members');
    return (res['members'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createMember(
    String name, {
    String role = 'member',
  }) => _request('POST', '/api/members', body: {'name': name, 'role': role});

  Future<Map<String, dynamic>> revokeMember(String id) =>
      _request('DELETE', '/api/members/${Uri.encodeComponent(id)}');

  Future<Map<String, dynamic>> updateMember(
    String id, {
    String? name,
    String? role,
    bool? isActive,
  }) => _request(
    'PATCH',
    '/api/members/${Uri.encodeComponent(id)}',
    body: {'name': ?name, 'role': ?role, 'is_active': ?isActive},
  );

  Future<Map<String, dynamic>> rotateMemberKey(String id) =>
      _request('POST', '/api/members/${Uri.encodeComponent(id)}/rotate-key');

  Future<Map<String, dynamic>> runRules() => _request('POST', '/api/rules/run');

  Future<Map<String, dynamic>> generateWeeklyReport({bool force = true}) =>
      _request(
        'POST',
        '/api/reports/generate',
        // 「生成本周」是显式动作：force=true 按本周最新数据重算并覆盖当周快照；
        // 历史周报仍由服务端保留原文（仅显式传 week_start 时才会重算那周）。
        body: {'force': force},
        timeout: const Duration(seconds: 90),
      );

  Future<Map<String, dynamic>> generateMonthlyInsight() => _request(
    'POST',
    '/api/reports/monthly',
    timeout: const Duration(seconds: 90),
  );

  Future<Map<String, dynamic>> getAppVersion() =>
      _request('GET', '/api/app/version');

  Future<Map<String, dynamic>> trackPackage(
    String trackingNo, {
    String? packageId,
  }) => _request(
    'POST',
    '/api/packages/track',
    body: {'tracking_no': trackingNo.trim(), 'package_id': ?packageId},
    timeout: const Duration(seconds: 20),
  );

  Future<Map<String, dynamic>> getAdminFamilyTransactions() =>
      _request('GET', '/api/admin/family-transactions');

  Future<Map<String, dynamic>> uploadImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/uploads',
    body: {'image_base64': base64Data, 'mime': mime},
    timeout: const Duration(seconds: 30),
  );

  Future<Map<String, dynamic>> recognizeTransactionImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/transactions/recognize-image',
    body: {'image_base64': base64Data, 'mime': mime},
    timeout: const Duration(seconds: 60),
  );

  // ===== v3 P0/P1：AI 对话流式接口 & 导出 / 备份 =====

  Future<Map<String, dynamic>> listAiConversations() =>
      _request('GET', '/api/ai/conversations');

  Future<List<Map<String, dynamic>>> getAiConversation(
    String conversationId,
  ) async {
    final res = await _request(
      'GET',
      '/api/ai/conversations/${Uri.encodeComponent(conversationId)}',
    );
    return (res['messages'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> deleteAiConversation(String conversationId) =>
      _request(
        'DELETE',
        '/api/ai/conversations/${Uri.encodeComponent(conversationId)}',
      );

  /// SSE 流式对话，逐条 yield 解析后的 JSON 事件：meta / status / delta / done / error
  Stream<Map<String, dynamic>> streamAiChat({
    required http.Client transport,
    String? conversationId,
    required String message,
    bool webSearch = true,
    bool usePersonalData = true,
    String contextMode = 'auto',
    List<String>? images,
  }) {
    return _streamAiSse(
      transport: transport,
      path: '/api/ai/chat',
      fallbackErrorMessage: 'AI 请求失败',
      body: {
        if (conversationId != null && conversationId.isNotEmpty)
          'conversation_id': conversationId,
        'message': message,
        'stream': true,
        'web_search': webSearch,
        'use_personal_data': usePersonalData,
        'context_mode': contextMode,
        if (images != null && images.isNotEmpty) 'images': images,
      },
    );
  }

  /// 1.4.7：AI 场景规划（plan）SSE 流式接口。
  /// [scene] 取值 auto / meal / budget / week；事件结构与 streamAiChat 相同，
  /// meta / done 额外带 feature:'plan' 与 scene，调用方忽略未知字段即可。
  Stream<Map<String, dynamic>> streamAiPlan({
    required http.Client transport,
    required String goal,
    String scene = 'auto',
    String? conversationId,
  }) {
    return _streamAiSse(
      transport: transport,
      path: '/api/ai/plan',
      fallbackErrorMessage: 'AI 规划请求失败',
      body: {
        'goal': goal,
        'scene': scene,
        'stream': true,
        if (conversationId != null && conversationId.isNotEmpty)
          'conversation_id': conversationId,
      },
    );
  }

  /// 公共 SSE 实现：POST JSON 请求，逐条 yield 解析后的 JSON 事件。
  /// 非 2xx 时尽量取服务端 message/error 文本抛出 ApiException；忽略心跳与非 JSON 行。
  Stream<Map<String, dynamic>> _streamAiSse({
    required http.Client transport,
    required String path,
    required Map<String, dynamic> body,
    required String fallbackErrorMessage,
  }) async* {
    final uri = Uri.parse('$_cleanBase$path');
    final req = http.Request('POST', uri)
      ..headers.addAll(_headers)
      ..body = jsonEncode(body);

    final streamed = await transport
        .send(req)
        .timeout(const Duration(seconds: 90));
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      final raw = await streamed.stream.bytesToString();
      String msg = fallbackErrorMessage;
      try {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        msg = (decoded['message'] ?? decoded['error'] ?? msg).toString();
      } catch (_) {
        if (raw.isNotEmpty) msg = raw.substring(0, raw.length.clamp(0, 200));
      }
      throw ApiException(streamed.statusCode, msg);
    }

    final lines = streamed.stream
        .timeout(const Duration(seconds: 90))
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lines) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('data:')) continue;
      final dataStr = trimmed.substring(5).trim();
      if (dataStr.isEmpty || dataStr == '[DONE]') continue;
      try {
        final ev = jsonDecode(dataStr) as Map<String, dynamic>;
        yield ev;
      } catch (_) {
        // 忽略非 JSON 心跳行
      }
    }
  }

  // ===== 1.4.7：AI 助手增强（个人大模型设置 / 批量动作回执） =====

  /// 读取当前成员生效的 AI 配置视图（不含明文 Key，只返回 key_masked）。
  Future<Map<String, dynamic>> getAiSettings() =>
      _request('GET', '/api/ai/settings');

  /// 保存个人 AI 配置。[apiKey] 为空时不下发，表示保持已保存的 Key 不变。
  Future<Map<String, dynamic>> saveAiSettings({
    String? apiKey,
    String? baseUrl,
    String? model,
    bool clearApiKey = false,
  }) => _request(
    'PUT',
    '/api/ai/settings',
    body: {
      if (apiKey != null && apiKey.trim().isNotEmpty) 'api_key': apiKey.trim(),
      if (baseUrl != null) 'base_url': baseUrl.trim(),
      if (model != null) 'model': model.trim(),
      if (clearApiKey) 'clear_api_key': true,
    },
  );

  /// 清除个人 AI 配置（回落到服务端默认 Key / 未配置）。
  Future<Map<String, dynamic>> clearAiSettings() =>
      _request('DELETE', '/api/ai/settings');

  /// 用当前生效配置发起一次真实模型调用做连通性测试；
  /// 服务端 HTTP 200 返回 {ok, model, latency_ms, reply|error}。
  Future<Map<String, dynamic>> testAiSettings() => _request(
    'POST',
    '/api/ai/settings/test',
    body: const <String, dynamic>{},
    timeout: const Duration(seconds: 60),
  );

  /// 批量提交动作（1..20 条），返回 {results:[{index, ok, repeated?, id? , error?}], succeeded, failed}。
  Future<Map<String, dynamic>> commitActionsBatch(
    List<Map<String, dynamic>> items,
  ) => _request(
    'POST',
    '/api/actions/commit',
    body: {'items': items},
    timeout: const Duration(seconds: 45),
  );

  Future<String> exportData({String format = 'json', String? resource}) async {
    final q = resource != null
        ? '?format=$format&resource=${Uri.encodeQueryComponent(resource)}'
        : '?format=$format';
    final uri = Uri.parse('$_cleanBase/api/export$q');
    final res = await _http
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 30));
    final text = utf8.decode(res.bodyBytes);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ApiException(
        res.statusCode,
        text.substring(0, text.length.clamp(0, 200)),
      );
    }
    return text;
  }

  Future<Map<String, dynamic>> triggerAdminBackup() => _request(
    'POST',
    '/api/admin/backup',
    timeout: const Duration(seconds: 30),
  );

  Future<List<Map<String, dynamic>>> listFamilyMembers() async {
    final res = await _request('GET', '/api/family/members');
    return (res['members'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<List<Map<String, dynamic>>> recognizeCoursesImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) async {
    final res = await _request(
      'POST',
      '/api/courses/recognize-image',
      body: {'image_base64': base64Data, 'mime': mime},
      timeout: const Duration(seconds: 80),
    );
    return (res['courses'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  // ===== 1.4.5：逆地理编码（设备定位联动）+ 通用 AI 识图填表 =====

  /// 设备定位坐标 → 服务端逆地理编码，返回结构化 `{province, city, district, label, source}`。
  Future<Map<String, dynamic>> reverseGeocode({
    required double latitude,
    required double longitude,
  }) => _request(
    'POST',
    '/api/geo/reverse',
    body: {'lat': latitude, 'lng': longitude},
    timeout: const Duration(seconds: 14),
  );

  /// 通用「AI 识图填表」：拍/选一张图片，AI 只提取表单字段，由用户在表单里核对后保存。
  /// [kind] 见服务端 `/api/recognize-image`；返回 `{kind, fields, items?, warnings, model, usage}`。
  Future<Map<String, dynamic>> recognizeFormImage(
    String kind,
    String base64Data, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/recognize-image',
    body: {'kind': kind, 'image_base64': base64Data, 'mime': mime},
    timeout: const Duration(seconds: 75),
  );

  // ===== 1.4.9：家庭厨房（菜谱缺料分析 / 缺料转购物清单 / 库存批量入库） =====

  /// 菜谱缺料分析：返回 `{recipe_id, recipe_name, ingredients, missing, ai_used, warnings}`。
  Future<Map<String, dynamic>> analyzeRecipeMissing(
    String recipeId, {
    bool useAi = true,
  }) => _request(
    'GET',
    '/api/kitchen/recipes/${Uri.encodeComponent(recipeId)}/missing?use_ai=${useAi ? 1 : 0}',
  );

  /// 把菜谱缺料加入购物清单；不传 [items] 时由服务端按同一套规则计算缺料。
  /// 返回 `{recipe_id, added, skipped}`。
  Future<Map<String, dynamic>> addMissingToShopping(
    String recipeId, {
    List<Map<String, dynamic>>? items,
    bool useAi = true,
  }) => _request(
    'POST',
    '/api/kitchen/recipes/${Uri.encodeComponent(recipeId)}/add-missing-to-shopping',
    body: {'use_ai': useAi, 'items': ?items},
  );

  /// 库存批量入库（1..50 条）；返回 `{added, skipped, items, errors}`。
  Future<Map<String, dynamic>> addPantryBatch(
    List<Map<String, dynamic>> items,
  ) => _request('POST', '/api/kitchen/pantry/batch', body: {'items': items});

  // ===== 1.5.1：账单导入 / 周期账 / 照片上传 =====

  /// CSV 账单导入；返回 `{imported, skipped, errors}`。
  Future<Map<String, dynamic>> importTransactionsCsv(String csv) => _request(
    'POST',
    '/api/transactions/import',
    body: {'csv': csv},
    timeout: const Duration(seconds: 60),
  );

  /// 立即执行一次周期账生成；返回 `{created, skipped}` 等结果。
  Future<Map<String, dynamic>> runRecurringNow() =>
      _request('POST', '/api/recurring/run');

  /// 上传家庭相册照片（base64，默认 image/jpeg，服务端 ≤5MB）；返回 `{filename, url, size}`。
  Future<Map<String, dynamic>> uploadPhoto(
    String imageBase64, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/uploads/photo',
    body: {'image_base64': imageBase64, 'mime': mime},
    timeout: const Duration(seconds: 30),
  );
}
