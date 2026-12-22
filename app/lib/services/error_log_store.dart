// §13.2 未处理异常与未知退出记录（本机诊断，账户无关，最多 50 条）。
//
// - 在 Flutter 框架 / 平台 / 异步入口保留原处理器，并把异常去重后落盘：
//   异常类型、构建号、页面（若已知）、脱敏摘要与代码路径堆栈摘要（仅 file:line）；
// - 绝不落盘原始错误消息正文、URL 查询参数、令牌、账单、聊天正文或用户输入；
// - 未知退出：启动时写入「本次开始时间 + clean=false」，检测到上次未干净退出时
//   追加一条 `unknown_exit` 记录；应用进入 detached 时标记 clean=true。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show NavigatorObserver, Route;
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_version.dart';

/// 异常记录（账户无关）在 SharedPreferences 中的 key。
const String kErrorLogPrefsKey = 'diagnostics_error_log_v1';

/// 上次运行标记（账户无关）。
const String kSessionLastStartKey = 'diagnostics_last_run_started_at';
const String kSessionLastVersionKey = 'diagnostics_last_run_version';
const String kSessionCleanExitKey = 'diagnostics_last_run_clean_exit';

/// 单条异常记录（去重键 = 异常类型 + 栈顶帧）。
class ErrorLogEntry {
  final String key;
  final String errorType;
  final String source; // flutter | platform | async | unknown_exit
  final String summary;
  final String stackSummary;
  final String appVersion;
  final String? page;
  final String? route;
  final DateTime firstAt;
  final DateTime lastAt;
  final int count;

  const ErrorLogEntry({
    required this.key,
    required this.errorType,
    required this.source,
    required this.summary,
    required this.stackSummary,
    required this.appVersion,
    this.page,
    this.route,
    required this.firstAt,
    required this.lastAt,
    this.count = 1,
  });

  ErrorLogEntry copyWith({
    String? summary,
    String? stackSummary,
    String? appVersion,
    String? page,
    String? route,
    DateTime? lastAt,
    int? count,
  }) {
    return ErrorLogEntry(
      key: key,
      errorType: errorType,
      source: source,
      summary: summary ?? this.summary,
      stackSummary: stackSummary ?? this.stackSummary,
      appVersion: appVersion ?? this.appVersion,
      page: page ?? this.page,
      route: route ?? this.route,
      firstAt: firstAt,
      lastAt: lastAt ?? this.lastAt,
      count: count ?? this.count,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'key': key,
    'error_type': errorType,
    'source': source,
    'summary': summary,
    'stack_summary': stackSummary,
    'app_version': appVersion,
    'page': page,
    'route': route,
    'first_at': firstAt.toUtc().toIso8601String(),
    'last_at': lastAt.toUtc().toIso8601String(),
    'count': count,
  };

  static ErrorLogEntry? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final errorType = (raw['error_type'] ?? '').toString();
    if (errorType.isEmpty) return null;
    final first = DateTime.tryParse((raw['first_at'] ?? '').toString());
    final last = DateTime.tryParse((raw['last_at'] ?? '').toString());
    final now = DateTime.now();
    final countRaw = raw['count'];
    return ErrorLogEntry(
      key: (raw['key'] ?? '').toString().isEmpty
          ? errorType
          : raw['key'].toString(),
      errorType: errorType,
      source: (raw['source'] ?? 'async').toString(),
      summary: (raw['summary'] ?? '').toString(),
      stackSummary: (raw['stack_summary'] ?? '').toString(),
      appVersion: (raw['app_version'] ?? '').toString(),
      page: raw['page']?.toString(),
      route: raw['route']?.toString(),
      firstAt: first ?? now,
      lastAt: last ?? first ?? now,
      count: countRaw is num
          ? countRaw.toInt()
          : int.tryParse('$countRaw') ?? 1,
    );
  }

  /// 诊断列表/反馈摘要行（不含原始消息）。
  String toSummary() {
    final pageLabel = (page ?? '').trim();
    final firstFrame = stackSummary.isEmpty
        ? ''
        : stackSummary.split('\n').first;
    return '$errorType ×$count [$source]'
        '${pageLabel.isEmpty ? '' : ' @$pageLabel'}'
        '${firstFrame.isEmpty ? '' : ' · $firstFrame'}';
  }

  @override
  String toString() => toSummary();
}

final RegExp _urlPattern = RegExp(r'https?://[^\s]+', caseSensitive: false);
final RegExp _secretPattern = RegExp(
  r'(X-API-Key|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|token|secret|password|passwd|authorization)\s*[:=]\s*[^\s,;&"}]+',
  caseSensitive: false,
);
final RegExp _lofTokenPattern = RegExp(r'\blof_[A-Za-z0-9_-]{4,}');
final RegExp _longDigitsPattern = RegExp(r'\d{11,}');
final RegExp _whitespacePattern = RegExp(r'\s+');

/// 脱敏一行文本：去掉 URL、密钥/令牌、长数字串；用于异常摘要与反馈自动填充。
String redactDiagnosticText(String input, {int maxLength = 160}) {
  var t = input;
  t = t.replaceAll(_urlPattern, '<url>');
  t = t.replaceAllMapped(
    _secretPattern,
    (m) => '${m.group(1)}=<已脱敏>',
  );
  t = t.replaceAll(_lofTokenPattern, 'lof_<已脱敏>');
  t = t.replaceAll(_longDigitsPattern, '<数字已脱敏>');
  t = t.replaceAll(_whitespacePattern, ' ').trim();
  if (t.length > maxLength) {
    t = '${t.substring(0, maxLength)}…';
  }
  return t;
}

/// 脱敏异常摘要：仅一行、最长 100 字符，去掉 URL/令牌/长数字串。
String sanitizeErrorSummary(Object error) {
  final raw = error.toString();
  return redactDiagnosticText(raw, maxLength: 100);
}

String _shortLocation(String file, String line, String? col) {
  var f = file.trim();
  final q = f.indexOf('?');
  if (q >= 0) f = f.substring(0, q);
  if (f.startsWith('package:lifeos_app/')) {
    f = f.substring('package:lifeos_app/'.length);
  } else if (!f.startsWith('package:') && !f.startsWith('dart:')) {
    final parts = f.split(RegExp(r'[/\\]'));
    if (parts.length > 2) f = parts.sublist(parts.length - 2).join('/');
  }
  return (col == null || col.isEmpty) ? '$f:$line' : '$f:$line:$col';
}

/// 脱敏堆栈摘要：仅保留前 [maxFrames] 帧的 `文件:行(:列)`，丢弃方法名参数与消息文本。
String sanitizeStackSummary(StackTrace? stack, {int maxFrames = 8}) {
  if (stack == null) return '';
  final frames = <String>[];
  for (final rawLine in stack.toString().split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final m = RegExp(r'\(([^()]+?):(\d+)(?::(\d+))?\)').firstMatch(line);
    String? loc;
    if (m != null) {
      loc = _shortLocation(m.group(1)!, m.group(2)!, m.group(3));
    } else {
      final m2 = RegExp(
        r'([\w\-./\\]+?\.dart):(\d+)(?::(\d+))?',
      ).firstMatch(line);
      if (m2 != null) {
        loc = _shortLocation(m2.group(1)!, m2.group(2)!, m2.group(3));
      }
    }
    if (loc == null) continue;
    frames.add(loc);
    if (frames.length >= maxFrames) break;
  }
  return frames.join('\n');
}

String dedupeKeyOf(String errorType, String stackSummary) {
  final firstFrame = stackSummary.isEmpty
      ? 'no_stack'
      : stackSummary.split('\n').first;
  return '$errorType|$firstFrame';
}

/// 未处理异常记录存储（全局单例，账户无关）。
class ErrorLogStore extends ChangeNotifier {
  ErrorLogStore._();

  static final ErrorLogStore instance = ErrorLogStore._();

  static const int capacity = 50;

  final List<ErrorLogEntry> _entries = <ErrorLogEntry>[];
  bool _loaded = false;

  /// 当前页面标签（由诊断/健康/反馈等页面写入；捕获异常时若未显式传入则用它）。
  String currentPageLabel = '';

  /// 当前路由名（由 [ErrorRouteObserver] 维护）。
  String currentRoute = '';

  bool get isLoaded => _loaded;

  /// 异常记录，最新的在前。
  List<ErrorLogEntry> get entries =>
      List<ErrorLogEntry>.unmodifiable(_entries.reversed);

  /// 从本地读取（幂等；失败时保留内存记录）。
  Future<void> load({SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      await _readFromPrefs(p, replace: true);
      _loaded = true;
      notifyListeners();
    } catch (_) {
      _loaded = true;
    }
  }

  Future<void> _readFromPrefs(SharedPreferences prefs, {bool replace = false}) async {
    final raw = prefs.getString(kErrorLogPrefsKey);
    final restored = <ErrorLogEntry>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            final e = ErrorLogEntry.tryParse(item);
            if (e != null) restored.add(e);
          }
        }
      } catch (_) {
        // 损坏的记录按空处理，不影响启动。
      }
    }
    if (replace) {
      _entries
        ..clear()
        ..addAll(restored);
    } else {
      // 合并：同 key 取计数较大者。
      for (final e in restored) {
        if (_entries.every((x) => x.key != e.key)) _entries.add(e);
      }
    }
    while (_entries.length > capacity) {
      _entries.removeAt(0);
    }
  }

  Future<void> _persist(SharedPreferences prefs) async {
    final snapshot = _entries.map((e) => e.toJson()).toList(growable: false);
    final encoded = jsonEncode(snapshot);
    try {
      await prefs.setString(kErrorLogPrefsKey, encoded);
    } catch (_) {}
  }

  ErrorLogEntry _merge(ErrorLogEntry incoming, DateTime ts) {
    final idx = _entries.indexWhere((e) => e.key == incoming.key);
    ErrorLogEntry stored;
    if (idx >= 0) {
      final cur = _entries.removeAt(idx);
      stored = cur.copyWith(
        lastAt: ts,
        count: cur.count + incoming.count,
        summary: incoming.summary.isEmpty ? cur.summary : incoming.summary,
        stackSummary:
            cur.stackSummary.isEmpty ? incoming.stackSummary : cur.stackSummary,
        appVersion: incoming.appVersion,
        page: (incoming.page ?? '').isEmpty ? cur.page : incoming.page,
        route: (incoming.route ?? '').isEmpty ? cur.route : incoming.route,
      );
    } else {
      stored = incoming;
    }
    _entries.add(stored);
    while (_entries.length > capacity) {
      _entries.removeAt(0);
    }
    return stored;
  }

  /// 捕获一条未处理异常：去重（类型+栈顶帧）、计数、落盘（失败不影响内存记录）。
  Future<ErrorLogEntry> capture(
    Object error,
    StackTrace? stack, {
    String source = 'async',
    String? page,
    String? route,
    DateTime? now,
  }) async {
    final ts = now ?? DateTime.now();
    final errorType = error.runtimeType.toString();
    final stackSummary = sanitizeStackSummary(stack);
    final incoming = ErrorLogEntry(
      key: dedupeKeyOf(errorType, stackSummary),
      errorType: errorType,
      source: source,
      summary: sanitizeErrorSummary(error),
      stackSummary: stackSummary,
      appVersion: kAppVersion,
      page: (page ?? currentPageLabel).trim(),
      route: (route ?? currentRoute).trim(),
      firstAt: ts,
      lastAt: ts,
    );
    return _upsert(incoming, ts);
  }

  /// 记录一次「未知退出」（上次运行未干净退出）。
  Future<ErrorLogEntry> recordUnknownExit({
    required String previousStartedAt,
    String? previousVersion,
    DateTime? now,
  }) async {
    final ts = now ?? DateTime.now();
    final version = (previousVersion ?? '').trim();
    final incoming = ErrorLogEntry(
      key: 'unknown_exit|${previousStartedAt.trim()}',
      errorType: 'unknown_exit',
      source: 'unknown_exit',
      summary:
          '上次运行未正常退出（开始于 ${redactDiagnosticText(previousStartedAt, maxLength: 40)}'
          '${version.isEmpty ? '' : '，版本 $version'}）',
      stackSummary: '',
      appVersion: kAppVersion,
      page: '',
      route: '',
      firstAt: ts,
      lastAt: ts,
    );
    final stored = _merge(incoming, ts);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!_loaded) {
        await _readFromPrefs(prefs, replace: false);
        _loaded = true;
      }
      await _persist(prefs);
    } catch (_) {}
    notifyListeners();
    return stored;
  }

  Future<ErrorLogEntry> _upsert(ErrorLogEntry incoming, DateTime ts) async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      if (!_loaded) {
        // 合并本地已有记录，避免启动早期捕获的异常覆盖上次运行记录。
        await _readFromPrefs(prefs, replace: false);
        _loaded = true;
      }
    } catch (_) {}
    final stored = _merge(incoming, ts);
    if (prefs != null) {
      try {
        await _persist(prefs);
      } catch (_) {}
    }
    notifyListeners();
    return stored;
  }

  Future<void> clear() async {
    _entries.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      await _persist(prefs);
    } catch (_) {}
    notifyListeners();
  }

  /// 仅测试用：清空内存记录与加载标记。
  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    _loaded = false;
    currentPageLabel = '';
    currentRoute = '';
  }
}

/// 上次会话未干净退出的检测结果。
class UnknownExitInfo {
  final String previousStartedAt;
  final String? previousVersion;
  final DateTime detectedAt;

  const UnknownExitInfo({
    required this.previousStartedAt,
    this.previousVersion,
    required this.detectedAt,
  });
}

/// 纯函数：根据上次运行标记判断是否「未知退出」。
///
/// 仅当上次有开始时间且未标记干净退出（clean=false）时返回结果；首次启动返回 null。
UnknownExitInfo? evaluatePreviousExit({
  required String? lastStartedAt,
  required bool lastCleanExit,
  String? lastVersion,
  DateTime? now,
}) {
  final started = (lastStartedAt ?? '').trim();
  if (started.isEmpty) return null;
  if (lastCleanExit) return null;
  return UnknownExitInfo(
    previousStartedAt: started,
    previousVersion: lastVersion,
    detectedAt: now ?? DateTime.now(),
  );
}

/// 运行会话退出标记（SharedPreferences，账户无关）。
class SessionExitTracker {
  const SessionExitTracker._();

  /// 启动时调用：检测上次未知退出 → 记入异常记录；并写入本次启动标记（clean=false）。
  static Future<UnknownExitInfo?> recordStart({
    DateTime? now,
    String version = kAppVersion,
    SharedPreferences? prefs,
  }) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      final info = evaluatePreviousExit(
        lastStartedAt: p.getString(kSessionLastStartKey),
        lastCleanExit: p.getBool(kSessionCleanExitKey) ?? false,
        lastVersion: p.getString(kSessionLastVersionKey),
        now: now,
      );
      final ts = (now ?? DateTime.now()).toUtc().toIso8601String();
      await p.setString(kSessionLastStartKey, ts);
      await p.setString(kSessionLastVersionKey, version);
      await p.setBool(kSessionCleanExitKey, false);
      if (info != null) {
        await ErrorLogStore.instance.recordUnknownExit(
          previousStartedAt: info.previousStartedAt,
          previousVersion: info.previousVersion,
          now: now,
        );
      }
      return info;
    } catch (_) {
      return null;
    }
  }

  /// 应用进入 detached（正常销毁）时标记干净退出。
  static Future<void> markCleanExit({SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      await p.setBool(kSessionCleanExitKey, true);
    } catch (_) {}
  }
}

/// 简化路由观察者：记录当前具名路由（无名字的 push 路由不覆盖，保留上一个名字）。
class ErrorRouteObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final name = route.settings.name;
    if (name != null && name.isNotEmpty) {
      ErrorLogStore.instance.currentRoute = name;
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final name = previousRoute?.settings.name;
    ErrorLogStore.instance.currentRoute =
        (name != null && name.isNotEmpty) ? name : '';
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final name = newRoute?.settings.name;
    if (name != null && name.isNotEmpty) {
      ErrorLogStore.instance.currentRoute = name;
    }
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final name = previousRoute?.settings.name;
    ErrorLogStore.instance.currentRoute =
        (name != null && name.isNotEmpty) ? name : '';
  }
}
