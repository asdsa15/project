import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';

/// 权限版本检查结果类型。
enum PermVersionResultKind {
  /// 首次检查：本地没有可信基线，已把远端版本记为基线（不触发清缓存）。
  initial,

  /// 远端版本与本地基线一致。
  unchanged,

  /// 远端版本与本地基线不同（含服务端回退 / 调用方强制刷新）。
  /// 调用方必须清掉受影响的本地缓存并**全量**重拉，成功后再调用
  /// [PermVersionWatcher.markApplied]；在此之前基线不会推进。
  changed,

  /// 拉取失败（网络异常 / 非 2xx / 响应格式异常），本地基线保持不变。
  offline,
}

/// 一次权限版本检查的结果。
///
/// [latest] 仅包含远端**实际返回**的版本（离线时为空）；[previous] 是本地基线
/// （首次检查为空 map）。离线时 [kind] 为 [PermVersionResultKind.offline] 且
/// [isOffline] 为 true，[error] 携带异常（通常是 [ApiException]）。
class PermVersionCheck {
  const PermVersionCheck({
    required this.kind,
    this.resources = const <String>[],
    this.latest = const <String, int>{},
    this.previous = const <String, int>{},
    this.rollback = false,
    this.isOffline = false,
    this.error,
  });

  /// 拉取失败：不修改本地基线，也不伪装成 unchanged。
  factory PermVersionCheck.offline(
    Object error, {
    Map<String, int> previous = const <String, int>{},
  }) {
    return PermVersionCheck(
      kind: PermVersionResultKind.offline,
      previous: Map<String, int>.unmodifiable(previous),
      isOffline: true,
      error: error,
    );
  }

  final PermVersionResultKind kind;

  /// 需要清理/刷新的资源（仅 [PermVersionResultKind.changed] 时非空）。
  final List<String> resources;

  /// 远端最新版本号（离线时为空 map）。
  final Map<String, int> latest;

  /// 检查前的本地基线（首次检查为空 map）。
  final Map<String, int> previous;

  /// 远端版本比本地基线小（服务端重建/回退）；此类 [PermVersionResultKind.changed]
  /// 同样需要全量刷新。
  final bool rollback;

  final bool isOffline;

  /// 离线时的异常对象（通常是 [ApiException]），其他情况为 null。
  final Object? error;

  bool get isInitial => kind == PermVersionResultKind.initial;
  bool get isUnchanged => kind == PermVersionResultKind.unchanged;
  bool get isChanged => kind == PermVersionResultKind.changed;

  String? get errorMessage => error?.toString();

  @override
  String toString() =>
      'PermVersionCheck(kind: ${kind.name}, resources: $resources, '
      'previous: $previous, latest: $latest, rollback: $rollback'
      '${error != null ? ', error: $error' : ''})';
}

/// 权限版本号轮询器（v1.7 方案 §5）：客户端侧只做三件事——
/// 拉取 `GET /api/perm-versions`、与本地基线比较、在调用方确认“已清缓存并全量
/// 重拉成功”后推进基线。
///
/// 设计要点：
/// - 基线按 `baseUrl + memberId` 分 key 持久化在 SharedPreferences，切账号/切服务器
///   互不影响；
/// - 发现版本变化时**不**先更新基线：调用方拉取失败时下次检查仍返回 changed；
/// - 网络/HTTP/格式错误返回 [PermVersionCheck.offline]，不会吞成 unchanged；
/// - `apiKey` 只放在请求头 `X-API-Key` 里，不写入缓存、不拼进 URL、不出现在错误文案里。
///
/// 生命周期由调用方（AppState）驱动：
/// - 每次全量同步成功后调用 [check]；
/// - App 回到前台（resumed）时无视间隔直接 [check]；
/// - 前台定时器每 5 分钟调用 [pollIfDue]；
/// - `changed` 且全量重拉成功后调用 [markApplied]；退出/切换成员时 [resetForAccount]。
class PermVersionWatcher {
  PermVersionWatcher({
    required String baseUrl,
    required String apiKey,
    required String memberId,
    http.Client? httpClient,
    SharedPreferences? prefs,
    this.pollInterval = const Duration(minutes: 5),
    this.timeout = const Duration(seconds: 15),
  }) : _cleanBase = normalizeBaseUrl(baseUrl),
       _apiKey = apiKey.trim(),
       _memberId = memberId.trim(),
       _http = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _injectedPrefs = prefs {
    if (_cleanBase.isEmpty) {
      throw ArgumentError('baseUrl 不能为空');
    }
    if (_apiKey.isEmpty) {
      // 注意：不要把 apiKey 的值塞进异常信息里。
      throw ArgumentError('apiKey 不能为空');
    }
    if (_memberId.isEmpty) {
      throw ArgumentError('memberId 不能为空');
    }
  }

  /// SharedPreferences key 前缀；完整 key = 前缀 + 编码后的 `baseUrl::memberId`。
  static const String prefsKeyPrefix = 'perm_versions_last_known_';

  /// 当前唯一对客户端可见的权限资源（服务端 PERM_RESOURCES）。
  static const String tripsResource = 'trips';

  static const String _endpointPath = '/api/perm-versions';

  final String _cleanBase;
  final String _apiKey;
  final String _memberId;
  final http.Client _http;
  final bool _ownsHttpClient;
  final SharedPreferences? _injectedPrefs;
  SharedPreferences? _prefs;

  /// 前台轮询最小间隔（默认 5 分钟，可由服务端/调用方调整）。
  final Duration pollInterval;

  /// 单次权限版本请求超时。
  final Duration timeout;

  DateTime? _lastPollAt;
  Future<PermVersionCheck>? _inFlight;

  String get baseUrl => _cleanBase;
  String get memberId => _memberId;

  /// 基线作用域：同一服务器 + 同一成员。不包含 apiKey。
  String get scope => '$_cleanBase::$_memberId';

  /// 本地基线在 SharedPreferences 中的 key。
  String get storageKey => '$prefsKeyPrefix${Uri.encodeComponent(scope)}';

  String get endpoint => '$_cleanBase$_endpointPath';

  /// 最近一次由 [pollIfDue]/[markApplied] 记录的轮询时刻（内存态，重启即清）。
  DateTime? get lastPollAt => _lastPollAt;

  static String normalizeBaseUrl(String raw) =>
      raw.trim().replaceAll(RegExp(r'/+$'), '');

  Future<SharedPreferences> _resolvePrefs() async =>
      _prefs ??= _injectedPrefs ?? await SharedPreferences.getInstance();

  // ---------------------------------------------------------------------------
  // 远端拉取
  // ---------------------------------------------------------------------------

  /// 拉取远端权限版本号：`GET /api/perm-versions`（Header `X-API-Key`）。
  ///
  /// 返回的 map 一定包含 `trips`（缺失/非数字/负数/非有限数回退为 0），并保留
  /// 远端返回的其他数值型资源（未知但数值合法的资源按原值保留；非数字回退 0）。
  ///
  /// 错误语义与 [LifeOsApiClient] 一致：
  /// - 非 2xx：抛出经 [apiExceptionFromResponse] 解析的 [ApiException]（保留
  ///   `error` 码 / `message` 文案）；
  /// - 2xx 但响应体不是 JSON 对象、或缺少/不是对象的 `versions`：抛出
  ///   [ApiException]（`响应格式异常`）；
  /// - 超时/网络异常：抛出 [ApiException]（statusCode 408 / 0），文案不含 apiKey。
  Future<Map<String, int>> fetchVersions() async {
    final uri = Uri.parse(endpoint);
    late http.Response res;
    try {
      res = await _http
          .get(
            uri,
            headers: {'X-API-Key': _apiKey, 'Accept': 'application/json'},
          )
          .timeout(timeout);
    } on TimeoutException {
      throw ApiException(408, '权限版本请求超时');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException(0, '权限版本请求失败：$e');
    }

    dynamic raw;
    try {
      final text = utf8.decode(res.bodyBytes, allowMalformed: true);
      raw = text.trim().isEmpty ? null : jsonDecode(text);
    } catch (_) {
      raw = null;
    }
    final decoded = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw apiExceptionFromResponse(res.statusCode, decoded);
    }
    if (raw is! Map) {
      throw ApiException(res.statusCode, '权限版本响应格式异常');
    }
    final rawVersions = decoded['versions'];
    if (rawVersions is! Map) {
      throw ApiException(res.statusCode, '权限版本响应格式异常');
    }
    final out = <String, int>{tripsResource: 0};
    rawVersions.forEach((k, v) {
      final key = k.toString().trim();
      if (key.isEmpty) return;
      out[key] = _asVersion(v);
    });
    return out;
  }

  static int _asVersion(dynamic v) {
    if (v is num && v.isFinite && v >= 0) return v.toInt();
    return 0;
  }

  // ---------------------------------------------------------------------------
  // 比较 / 基线持久化
  // ---------------------------------------------------------------------------

  /// 检查远端版本与本地基线。
  ///
  /// - 本地无基线：写入远端版本作为基线，返回 [PermVersionResultKind.initial]；
  /// - 与基线相同：返回 [PermVersionResultKind.unchanged]；
  /// - 任一资源版本不同（含变小）：返回 [PermVersionResultKind.changed]，
  ///   **不写基线**，由调用方清缓存 + 全量重拉成功后调用 [markApplied]；
  ///   在 markApplied 之前再次 [check] 仍返回 changed；
  /// - 远端版本比基线小：changed 且 `rollback: true`；
  /// - [force] 为 true：即使版本一致（或本地无基线）也返回 changed（调用方要求
  ///   强制重拉），同样不写基线；
  /// - 网络/HTTP/格式失败：返回 [PermVersionCheck.offline] 且不改基线。
  ///
  /// 并发调用会复用同一个在途请求（不会重复打服务端）。
  Future<PermVersionCheck> check({bool force = false}) {
    final existing = _inFlight;
    if (existing != null) return existing;
    final run = _doCheck(force: force);
    _inFlight = run;
    return run.whenComplete(() {
      if (identical(_inFlight, run)) _inFlight = null;
    });
  }

  Future<PermVersionCheck> _doCheck({required bool force}) async {
    final SharedPreferences prefs;
    try {
      prefs = await _resolvePrefs();
    } catch (e) {
      return PermVersionCheck.offline(e);
    }
    final previous = _readStoredVersions(prefs);
    final Map<String, int> latest;
    try {
      latest = await fetchVersions();
    } catch (e) {
      return PermVersionCheck.offline(
        e,
        previous: previous ?? const <String, int>{},
      );
    }

    if (previous == null && !force) {
      await _writeStoredVersions(prefs, latest);
      return PermVersionCheck(
        kind: PermVersionResultKind.initial,
        latest: Map<String, int>.unmodifiable(latest),
        previous: const <String, int>{},
      );
    }

    final previousOrEmpty = previous ?? const <String, int>{};
    final changedResources = _diffResources(previousOrEmpty, latest);
    if (changedResources.isEmpty && !force) {
      return PermVersionCheck(
        kind: PermVersionResultKind.unchanged,
        latest: Map<String, int>.unmodifiable(latest),
        previous: Map<String, int>.unmodifiable(previousOrEmpty),
      );
    }

    // 有真实差异时如实报告差异资源；强制刷新且无差异时报告已知的全部资源。
    final resources = changedResources.isNotEmpty
        ? changedResources
        : _orderedKeys(previousOrEmpty, latest);
    final rollback = changedResources.any(
      (r) => (latest[r] ?? 0) < (previousOrEmpty[r] ?? 0),
    );
    // 待刷新期间不把这次检查计入轮询节流：下一次 pollIfDue 立即重试。
    _lastPollAt = null;
    return PermVersionCheck(
      kind: PermVersionResultKind.changed,
      resources: List<String>.unmodifiable(resources),
      latest: Map<String, int>.unmodifiable(latest),
      previous: Map<String, int>.unmodifiable(previousOrEmpty),
      rollback: rollback,
    );
  }

  /// 调用方已清缓存并全量重拉成功：把 [latest] 落盘为新的本地基线。
  ///
  /// 只有到这里才推进基线；在此之前任何失败都不会让下次检查误判为 unchanged。
  /// 不修改轮询节流计时：应用后下一次 [pollIfDue] 会立即确认一次 unchanged 并
  /// 重新开始计间隔（不依赖调用方与 [pollIfDue] 使用同一时钟源）。
  Future<void> markApplied(Map<String, int> latest) async {
    final prefs = await _resolvePrefs();
    await _writeStoredVersions(prefs, _normalizeVersions(latest));
  }

  /// 读取当前作用域的本地基线（无则返回 null；JSON 损坏时返回空基线
  /// `{'trips': 0}`，让远端版本 > 0 的情况仍被判为 changed 而非首次）。
  Future<Map<String, int>?> loadLastKnown() async {
    final prefs = await _resolvePrefs();
    final stored = _readStoredVersions(prefs);
    return stored == null ? null : Map<String, int>.unmodifiable(stored);
  }

  /// 清掉当前作用域的本地基线并重置节流计时（退出登录/切换成员时用）。
  Future<void> resetForAccount() async {
    final prefs = await _resolvePrefs();
    await prefs.remove(storageKey);
    _lastPollAt = null;
  }

  /// [resetForAccount] 的别名。
  Future<void> clear() => resetForAccount();

  /// 清掉本机所有作用域的权限版本基线（切换服务器/账号清理时用）。
  static Future<void> clearAllScopes(SharedPreferences prefs) async {
    final keys = prefs
        .getKeys()
        .where((k) => k.startsWith(prefsKeyPrefix))
        .toList(growable: false);
    for (final k in keys) {
      await prefs.remove(k);
    }
  }

  /// 释放自建的 http.Client（注入的 client 由调用方自行管理）。
  void dispose() {
    if (_ownsHttpClient) _http.close();
  }

  Map<String, int>? _readStoredVersions(SharedPreferences prefs) {
    final raw = prefs.getString(storageKey);
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return _normalizeVersions(const <String, int>{});
      final out = <String, int>{};
      decoded.forEach((k, v) {
        final key = k.toString().trim();
        if (key.isEmpty) return;
        if (v is num) out[key] = _asVersion(v);
      });
      return _normalizeVersions(out);
    } catch (_) {
      // 本地基线损坏：按空基线处理（远端 > 0 时仍会触发 changed 刷新）。
      return _normalizeVersions(const <String, int>{});
    }
  }

  Future<void> _writeStoredVersions(
    SharedPreferences prefs,
    Map<String, int> versions,
  ) async {
    final normalized = _normalizeVersions(versions);
    await prefs.setString(storageKey, jsonEncode(normalized));
  }

  static Map<String, int> _normalizeVersions(Map<String, int> raw) {
    final out = <String, int>{tripsResource: 0};
    raw.forEach((k, v) {
      final key = k.trim();
      if (key.isEmpty) return;
      out[key] = v < 0 ? 0 : v;
    });
    return out;
  }

  static List<String> _orderedKeys(Map<String, int> a, Map<String, int> b) {
    final keys = <String>{tripsResource};
    keys.addAll(a.keys);
    keys.addAll(b.keys);
    return keys.toList(growable: false);
  }

  static List<String> _diffResources(
    Map<String, int> previous,
    Map<String, int> latest,
  ) {
    final keys = _orderedKeys(previous, latest);
    return <String>[
      for (final k in keys)
        if ((previous[k] ?? 0) != (latest[k] ?? 0)) k,
    ];
  }

  // ---------------------------------------------------------------------------
  // 轮询节奏
  // ---------------------------------------------------------------------------

  /// 距上次轮询是否已达到 [pollInterval]（无记录、时钟回拨时视为到期）。
  bool shouldPoll(DateTime? lastPollAt, DateTime now) {
    if (lastPollAt == null) return true;
    if (now.isBefore(lastPollAt)) return true;
    return now.difference(lastPollAt) >= pollInterval;
  }

  /// 到点才检查：未到 [pollInterval] 返回 null（不发请求）。
  ///
  /// [force] 为 true 时无视节流立即检查（等价于“回到前台/手动检查”）。
  /// 只有 initial / unchanged 会推进节流计时；offline 或 changed（待调用方
  /// 清缓存并 markApplied）不计入，保证失败/待刷新会在下一次 tick 重试。
  Future<PermVersionCheck?> pollIfDue({
    DateTime? now,
    bool force = false,
  }) async {
    final at = now ?? DateTime.now();
    if (!force && !shouldPoll(_lastPollAt, at)) return null;
    final result = await check();
    if (!result.isOffline && !result.isChanged) {
      _lastPollAt = at;
    }
    return result;
  }
}
