// v1.7 P0.2 家庭共享：偏好（三项开关）与历史收回的客户端服务。
//
// 接口契约（server-sharing 同步实现，落盘 docs/v17/sharing.md）：
//   GET   /api/sharing/preferences            → { member_id, version, preferences:{modules:{...}},
//                                                defaults:{modules:{...}}, effective_scope:{kind, member_ids} }
//   PATCH /api/sharing/preferences            body { patch:{modules:{key:{share_new,show_on_home,notify}}},
//                                                   expected_version } → 同 GET（version+1）；409 = version_conflict
//   POST  /api/sharing/reclaim/preview        body { resource:'trips', years:[...] }
//   POST  /api/sharing/reclaim                body { resource:'trips', years:[...], confirm:true, operation_id }
//
// 设计要点：
//   - 只发局部 patch，未知字段永远不重建/不回写；完整原始 JSON 存在 `raw` 里随缓存落盘，toJson 时保留。
//   - 离线关闭开关：本机立即采用较窄范围（乐观更新缓存 + pending 落盘），UI 由 `pendingSync` 显示「待同步」；
//     恢复联网调用 flushPending() 用累计 patch + 基线 baseVersion 发 PATCH。
//   - 409：以服务端为准（优先用 409 响应体里的最新 version/preferences，否则重新 GET），清 pending，
//     抛 SharingPreferenceConflictException 让页面提示「其他设备已更新设置，已载入最新值，请确认后重试」。
//   - 同一实例上的 PATCH 串行执行；在途期间又有新改动时只保留剩余 patch 并以新 version 为基线续发。

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart' show ApiException, apiExceptionFromResponse;

/// 409 冲突后给用户看的一句话（与方案/验收文案一致）。
const String kSharingConflictMessage = '其他设备已更新设置，已载入最新值，请确认后重试';

/// 固定展示顺序的 16 个可分享模块（与服务端契约一致）。
const List<String> kSharingModuleOrder = <String>[
  'trips',
  'albums',
  'anniversaries',
  'shopping',
  'kitchen',
  'chores',
  'schedule',
  'courses',
  'shifts',
  'assets',
  'subscriptions',
  'shared_expenses',
  'ledger',
  'grades',
  'health',
  'ai',
];

// ---------------------------------------------------------------------------
// 容错解析/深拷贝辅助
// ---------------------------------------------------------------------------

Map<String, dynamic> _asMap(dynamic v) {
  if (v is Map) {
    final out = <String, dynamic>{};
    v.forEach((key, value) {
      out[key.toString()] = _deepCopy(value);
    });
    return out;
  }
  return <String, dynamic>{};
}

dynamic _deepCopy(dynamic v) {
  if (v is Map) return _asMap(v);
  if (v is List) return v.map(_deepCopy).toList();
  return v;
}

bool _asBool(dynamic v, bool fallback) {
  if (v is bool) return v;
  if (v is num) {
    if (v == 0) return false;
    if (v == 1) return true;
    return fallback;
  }
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (const {'true', '1', 'yes', 'on', '开', '是'}.contains(s)) return true;
    if (const {'false', '0', 'no', 'off', '关', '否'}.contains(s)) return false;
  }
  return fallback;
}

int _asInt(dynamic v, int fallback) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final s = v.trim();
    return int.tryParse(s) ?? double.tryParse(s)?.toInt() ?? fallback;
  }
  return fallback;
}

int? _asNullableInt(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final s = v.trim();
    if (s.isEmpty) return null;
    return int.tryParse(s) ?? double.tryParse(s)?.toInt();
  }
  return null;
}

List<String> _asStringList(dynamic v) {
  if (v is! List) return const <String>[];
  final out = <String>[];
  for (final e in v) {
    final s = (e ?? '').toString().trim();
    if (s.isNotEmpty && !out.contains(s)) out.add(s);
  }
  return out;
}

List<int> _asIntList(dynamic v) {
  if (v is! List) return const <int>[];
  final out = <int>[];
  for (final e in v) {
    final n = _asNullableInt(e);
    if (n != null && !out.contains(n)) out.add(n);
  }
  return out;
}

Map<String, dynamic>? _tryDecodeMap(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return _asMap(decoded);
  } catch (_) {
    // 坏 JSON 当作没有缓存。
  }
  return null;
}

/// 把局部 `patch` 深合并进 [base]（返回新 Map，不修改入参）。
/// patch 里的 Map 与 base 里的 Map 递归合并；List/标量整体替换。
Map<String, dynamic> deepMergeSharingPatch(
  Map<String, dynamic> base,
  Map<String, dynamic> patch,
) {
  final out = _asMap(base);
  patch.forEach((key, value) {
    final existing = out[key];
    if (value is Map && existing is Map) {
      out[key] = deepMergeSharingPatch(_asMap(existing), _asMap(value));
    } else {
      out[key] = _deepCopy(value);
    }
  });
  return out;
}

// ---------------------------------------------------------------------------
// 数据模型
// ---------------------------------------------------------------------------

/// 单个模块的默认值（服务端 `defaults.modules.<key>`，缺省时用内置值兜底）。
class SharingModuleDefaults {
  final bool shareNew;
  final bool showOnHome;
  final bool notify;

  const SharingModuleDefaults({
    this.shareNew = false,
    this.showOnHome = false,
    this.notify = false,
  });

  factory SharingModuleDefaults.fromJson(
    dynamic raw, {
    SharingModuleDefaults fallback = const SharingModuleDefaults(),
  }) {
    final m = _asMap(raw);
    return SharingModuleDefaults(
      shareNew: _asBool(m['share_new'], fallback.shareNew),
      showOnHome: _asBool(m['show_on_home'], fallback.showOnHome),
      notify: _asBool(m['notify'], fallback.notify),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'share_new': shareNew,
        'show_on_home': showOnHome,
        'notify': notify,
      };
}

const SharingModuleDefaults _kSharingOn = SharingModuleDefaults(
  shareNew: true,
  showOnHome: true,
  notify: true,
);
const SharingModuleDefaults _kSharingOff = SharingModuleDefaults(
  shareNew: false,
  showOnHome: false,
  notify: false,
);

/// 无网络首启 / 服务端未返回 defaults 时的内置默认值（按方案 §4.1）：
/// 足迹/相册/纪念日/家庭协作/公共事项/课表班次默认共享；账本/成绩/健康/AI 默认仅自己。
const Map<String, SharingModuleDefaults> kSharingBuiltinDefaults =
    <String, SharingModuleDefaults>{
  'trips': _kSharingOn,
  'albums': _kSharingOn,
  'anniversaries': _kSharingOn,
  'shopping': _kSharingOn,
  'kitchen': _kSharingOn,
  'chores': _kSharingOn,
  'schedule': _kSharingOn,
  'courses': _kSharingOn,
  'shifts': _kSharingOn,
  'assets': _kSharingOn,
  'subscriptions': _kSharingOn,
  'shared_expenses': _kSharingOn,
  'ledger': _kSharingOff,
  'grades': _kSharingOff,
  'health': _kSharingOff,
  'ai': _kSharingOff,
};

/// 单个模块的三项开关。未识别的字段保存在 [extra] 里并原样回写。
class SharingModule {
  final String key;
  final bool shareNew;
  final bool showOnHome;
  final bool notify;

  /// 模块对象里除 share_new/show_on_home/notify 之外的未知字段（原样保留）。
  final Map<String, dynamic> extra;

  const SharingModule({
    required this.key,
    required this.shareNew,
    required this.showOnHome,
    required this.notify,
    this.extra = const <String, dynamic>{},
  });

  factory SharingModule.fromJson(
    String key,
    dynamic raw, {
    SharingModuleDefaults defaults = const SharingModuleDefaults(),
  }) {
    final m = _asMap(raw);
    final extra = <String, dynamic>{};
    m.forEach((k, v) {
      if (k != 'share_new' && k != 'show_on_home' && k != 'notify') {
        extra[k] = _deepCopy(v);
      }
    });
    return SharingModule(
      key: key,
      shareNew: _asBool(m['share_new'], defaults.shareNew),
      showOnHome: _asBool(m['show_on_home'], defaults.showOnHome),
      notify: _asBool(m['notify'], defaults.notify),
      extra: extra,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        ..._asMap(extra),
        'share_new': shareNew,
        'show_on_home': showOnHome,
        'notify': notify,
      };

  SharingModule copyWith({bool? shareNew, bool? showOnHome, bool? notify}) =>
      SharingModule(
        key: key,
        shareNew: shareNew ?? this.shareNew,
        showOnHome: showOnHome ?? this.showOnHome,
        notify: notify ?? this.notify,
        extra: extra,
      );

  /// 未知模块/坏数据时的兜底模块。
  static SharingModule fallback(String key, {SharingModuleDefaults? defaults}) {
    final d = defaults ?? kSharingBuiltinDefaults[key] ?? _kSharingOff;
    return SharingModule(
      key: key,
      shareNew: d.shareNew,
      showOnHome: d.showOnHome,
      notify: d.notify,
    );
  }

  @override
  String toString() =>
      'SharingModule($key, share_new: $shareNew, show_on_home: $showOnHome, notify: $notify)';
}

/// 一份共享偏好快照（服务端 GET/PATCH 的同形响应 + 本地元数据）。
///
/// [raw] 是完整原始 JSON（深拷贝）：未知的根字段、`preferences` 下的未知字段、
/// 模块里的未知字段都会原样保留，并在 [toJson] 时写回。
class SharingPreferences {
  final String memberId;
  final int version;

  /// 全部模块（含服务端多返回的未知模块 key）；固定 16 个模块一定有值。
  final Map<String, SharingModule> modules;

  /// 模块默认值（服务端 `defaults.modules` 覆盖内置默认值）。
  final Map<String, SharingModuleDefaults> defaults;

  /// `effective_scope.member_ids`：当前家庭可见范围包含的成员 id。
  final List<String> effectiveScopeMemberIds;

  /// `effective_scope.kind`，正常为 `family`。
  final String effectiveScopeKind;

  /// 最近一次从服务端拿到的完整 JSON（可能包含未知字段）。
  final Map<String, dynamic> raw;

  /// 本地元数据：是否还有未同步成功的 patch。
  final bool pendingSync;

  /// 本地元数据：本次数据是否来自离线缓存（GET 失败回退）。
  final bool offline;

  /// 本地元数据：数据来源是否是本地缓存。
  final bool fromCache;

  /// 本地元数据：最近一次失败原因（仅用于调试/提示）。
  final String? lastError;

  SharingPreferences({
    required this.memberId,
    required this.version,
    required Map<String, SharingModule> modules,
    required Map<String, SharingModuleDefaults> defaults,
    required List<String> effectiveScopeMemberIds,
    this.effectiveScopeKind = 'family',
    required Map<String, dynamic> raw,
    this.pendingSync = false,
    this.offline = false,
    this.fromCache = false,
    this.lastError,
  })  : modules = Map<String, SharingModule>.unmodifiable(modules),
        defaults = Map<String, SharingModuleDefaults>.unmodifiable(defaults),
        effectiveScopeMemberIds =
            List<String>.unmodifiable(effectiveScopeMemberIds),
        raw = _asMap(raw);

  /// 容错解析：缺字段/坏类型回退内置默认值；未知字段保留在 [raw]/[extra] 里。
  factory SharingPreferences.fromJson(
    Map<String, dynamic> json, {
    String fallbackMemberId = '',
    Map<String, SharingModuleDefaults>? fallbackDefaults,
  }) {
    final raw = _asMap(json);
    final memberId = (raw['member_id'] ?? '').toString().trim();
    final version = _asInt(raw['version'], 0);

    final defaults = <String, SharingModuleDefaults>{
      ...kSharingBuiltinDefaults,
      ...?fallbackDefaults,
    };
    final rawDefaults = _asMap(_asMap(raw['defaults'])['modules']);
    rawDefaults.forEach((k, v) {
      defaults[k] = SharingModuleDefaults.fromJson(
        v,
        fallback: defaults[k] ?? _kSharingOff,
      );
    });

    final modules = <String, SharingModule>{};
    final rawModules = _asMap(_asMap(raw['preferences'])['modules']);
    for (final key in defaults.keys) {
      modules[key] = SharingModule.fromJson(
        key,
        rawModules[key],
        defaults: defaults[key]!,
      );
    }
    rawModules.forEach((k, v) {
      if (!modules.containsKey(k)) {
        modules[k] = SharingModule.fromJson(k, v);
      }
    });

    final scope = _asMap(raw['effective_scope']);
    final kind = (scope['kind'] ?? 'family').toString().trim();
    final ids = _asStringList(scope['member_ids']);

    return SharingPreferences(
      memberId: memberId.isEmpty ? fallbackMemberId : memberId,
      version: version,
      modules: modules,
      defaults: defaults,
      effectiveScopeMemberIds: ids,
      effectiveScopeKind: kind.isEmpty ? 'family' : kind,
      raw: raw,
    );
  }

  /// 无缓存/无网络首启时的本地初始值：version 0 + 内置默认值。
  factory SharingPreferences.initial({String memberId = ''}) {
    return SharingPreferences.fromJson(<String, dynamic>{
      'member_id': memberId,
      'version': 0,
      'preferences': <String, dynamic>{'modules': <String, dynamic>{}},
      'defaults': <String, dynamic>{
        'modules': <String, dynamic>{
          for (final e in kSharingBuiltinDefaults.entries)
            e.key: e.value.toJson(),
        },
      },
      'effective_scope': <String, dynamic>{
        'kind': 'family',
        'member_ids': <String>[],
      },
    });
  }

  /// 回写完整 JSON：先复制 [raw]（保留全部未知字段），再同步已知字段。
  Map<String, dynamic> toJson() {
    final out = _asMap(raw);
    out['member_id'] = memberId;
    out['version'] = version;

    final prefs = _asMap(out['preferences']);
    final mods = _asMap(prefs['modules']);
    modules.forEach((key, module) {
      final existing = _asMap(mods[key]);
      mods[key] = <String, dynamic>{...existing, ...module.toJson()};
    });
    prefs['modules'] = mods;
    out['preferences'] = prefs;

    final defs = _asMap(out['defaults']);
    final defMods = _asMap(defs['modules']);
    defaults.forEach((key, d) {
      final existing = _asMap(defMods[key]);
      defMods[key] = <String, dynamic>{...existing, ...d.toJson()};
    });
    defs['modules'] = defMods;
    out['defaults'] = defs;

    final scope = _asMap(out['effective_scope']);
    scope['kind'] = effectiveScopeKind;
    scope['member_ids'] = List<String>.of(effectiveScopeMemberIds);
    out['effective_scope'] = scope;

    return out;
  }

  SharingModule module(String key) =>
      modules[key] ??
      SharingModule.fallback(key, defaults: defaultsFor(key));

  SharingModuleDefaults defaultsFor(String key) =>
      defaults[key] ?? kSharingBuiltinDefaults[key] ?? _kSharingOff;

  /// 把局部 `patch`（`{modules:{key:{flag:bool}}}`）应用到快照上，保留未知字段，
  /// 返回新的快照（version 不变，由调用方/服务端推进）。
  /// 注意：契约里的 `patch`（`{"modules": {...}}`）对应的是响应体里的 `preferences`
  /// 子对象（`preferences.modules`），不是根对象；所以先把 `preferences` 摘出来再深合并。
  SharingPreferences applyPatch(Map<String, dynamic> patch) {
    final base = toJson();
    final prefs = _asMap(base['preferences']);
    base['preferences'] = deepMergeSharingPatch(prefs, _asMap(patch));
    final next = SharingPreferences.fromJson(
      base,
      fallbackMemberId: memberId,
      fallbackDefaults: defaults,
    );
    return next.copyWith(
      pendingSync: pendingSync,
      offline: offline,
      fromCache: fromCache,
      lastError: lastError,
    );
  }

  SharingPreferences copyWith({
    int? version,
    bool? pendingSync,
    bool? offline,
    bool? fromCache,
    String? lastError,
    bool clearLastError = false,
  }) {
    final nextRaw = _asMap(raw);
    final nextVersion = version ?? this.version;
    nextRaw['version'] = nextVersion;
    return SharingPreferences(
      memberId: memberId,
      version: nextVersion,
      modules: modules,
      defaults: defaults,
      effectiveScopeMemberIds: effectiveScopeMemberIds,
      effectiveScopeKind: effectiveScopeKind,
      raw: nextRaw,
      pendingSync: pendingSync ?? this.pendingSync,
      offline: offline ?? this.offline,
      fromCache: fromCache ?? this.fromCache,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }
}

/// 历史收回预览里「可能减少的点亮城市」。
class SharingReclaimCity {
  final String city;
  final String province;
  final int tripCount;

  const SharingReclaimCity({
    required this.city,
    required this.province,
    required this.tripCount,
  });

  factory SharingReclaimCity.fromJson(dynamic raw) {
    final m = _asMap(raw);
    return SharingReclaimCity(
      city: (m['city'] ?? '').toString().trim(),
      province: (m['province'] ?? '').toString().trim(),
      tripCount: _asInt(m['trip_count'], 0),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'city': city,
        'province': province,
        'trip_count': tripCount,
      };

  /// 展示名：城市名优先，缺失时退回省份。
  String get label => city.isNotEmpty ? city : province;
}

/// 按年明细。
class SharingReclaimYearPreview {
  final int year;
  final int eligibleCount;
  final int photoCount;
  final int memoryCount;
  final List<SharingReclaimCity> affectedCities;

  const SharingReclaimYearPreview({
    required this.year,
    required this.eligibleCount,
    required this.photoCount,
    required this.memoryCount,
    required this.affectedCities,
  });

  factory SharingReclaimYearPreview.fromJson(dynamic raw) {
    final m = _asMap(raw);
    final cities = <SharingReclaimCity>[];
    final rawCities = m['affected_cities'];
    if (rawCities is List) {
      for (final c in rawCities) {
        cities.add(SharingReclaimCity.fromJson(c));
      }
    }
    return SharingReclaimYearPreview(
      year: _asInt(m['year'], 0),
      eligibleCount: _asInt(m['eligible_count'], 0),
      photoCount: _asInt(m['photo_count'], 0),
      memoryCount: _asInt(m['memory_count'], 0),
      affectedCities: cities,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'year': year,
        'eligible_count': eligibleCount,
        'photo_count': photoCount,
        'memory_count': memoryCount,
        'affected_cities': affectedCities.map((c) => c.toJson()).toList(),
      };

  List<String> get affectedCityNames => <String>[
        for (final c in affectedCities)
          if (c.label.isNotEmpty) c.label,
      ];
}

/// 收回预览（`POST /api/sharing/reclaim/preview` 响应）。
class SharingReclaimPreview {
  final String resource;
  final List<int> years;
  final int eligibleCount;
  final int photoCount;
  final int memoryCount;
  final List<SharingReclaimCity> affectedCities;
  final List<SharingReclaimYearPreview> byYear;
  final bool canReclaim;

  /// 契约之外的未知字段（原样保留）。
  final Map<String, dynamic> extra;

  const SharingReclaimPreview({
    required this.resource,
    required this.years,
    required this.eligibleCount,
    required this.photoCount,
    required this.memoryCount,
    required this.affectedCities,
    required this.byYear,
    required this.canReclaim,
    this.extra = const <String, dynamic>{},
  });

  factory SharingReclaimPreview.fromJson(
    Map<String, dynamic> json, {
    List<int> fallbackYears = const <int>[],
  }) {
    final raw = _asMap(json);
    final cities = <SharingReclaimCity>[];
    final rawCities = raw['affected_cities'];
    if (rawCities is List) {
      for (final c in rawCities) {
        cities.add(SharingReclaimCity.fromJson(c));
      }
    }
    final byYear = <SharingReclaimYearPreview>[];
    final rawByYear = raw['by_year'];
    if (rawByYear is List) {
      for (final y in rawByYear) {
        byYear.add(SharingReclaimYearPreview.fromJson(y));
      }
    }
    var years = _asIntList(raw['years']);
    if (years.isEmpty) years = List<int>.of(fallbackYears);
    final eligible = _asInt(raw['eligible_count'], 0);
    final extra = <String, dynamic>{};
    raw.forEach((k, v) {
      if (!const <String>{
        'resource',
        'years',
        'eligible_count',
        'photo_count',
        'memory_count',
        'affected_cities',
        'by_year',
        'can_reclaim',
      }.contains(k)) {
        extra[k] = _deepCopy(v);
      }
    });
    return SharingReclaimPreview(
      resource: (raw['resource'] ?? 'trips').toString(),
      years: List<int>.unmodifiable(years),
      eligibleCount: eligible,
      photoCount: _asInt(raw['photo_count'], 0),
      memoryCount: _asInt(raw['memory_count'], 0),
      affectedCities: List<SharingReclaimCity>.unmodifiable(cities),
      byYear: List<SharingReclaimYearPreview>.unmodifiable(byYear),
      canReclaim: _asBool(raw['can_reclaim'], eligible > 0),
      extra: extra,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        ..._asMap(extra),
        'resource': resource,
        'years': List<int>.of(years),
        'eligible_count': eligibleCount,
        'photo_count': photoCount,
        'memory_count': memoryCount,
        'affected_cities': affectedCities.map((c) => c.toJson()).toList(),
        'by_year': byYear.map((y) => y.toJson()).toList(),
        'can_reclaim': canReclaim,
      };

  /// 可能减少的点亮城市名（去重、保持顺序）。
  List<String> get affectedCityNames {
    final out = <String>[];
    for (final c in affectedCities) {
      final n = c.label;
      if (n.isNotEmpty && !out.contains(n)) out.add(n);
    }
    return out;
  }
}

/// 收回结果里的单条行程。
class SharingReclaimItem {
  final String tripId;
  final String title;
  final int? year;

  /// `reclaimed` | `skipped` | `failed`
  final String status;
  final String? reason;

  const SharingReclaimItem({
    required this.tripId,
    required this.title,
    this.year,
    required this.status,
    this.reason,
  });

  factory SharingReclaimItem.fromJson(dynamic raw) {
    final m = _asMap(raw);
    final reason = (m['reason'] ?? '').toString().trim();
    return SharingReclaimItem(
      tripId: (m['trip_id'] ?? m['id'] ?? '').toString(),
      title: (m['title'] ?? '').toString(),
      year: _asNullableInt(m['year']),
      status: (m['status'] ?? '').toString().trim().toLowerCase(),
      reason: reason.isEmpty ? null : reason,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'trip_id': tripId,
        'title': title,
        'year': year,
        'status': status,
        'reason': reason,
      };

  bool get isReclaimed => status == 'reclaimed';
  bool get isSkipped => status == 'skipped';
  bool get isFailed => status == 'failed';

  /// 中文状态标签。
  String get statusLabel {
    switch (status) {
      case 'reclaimed':
        return '已收回';
      case 'skipped':
        return '跳过';
      case 'failed':
        return '失败';
      default:
        return status.isEmpty ? '未知' : status;
    }
  }
}

/// 收回执行结果（`POST /api/sharing/reclaim` 响应）。
class SharingReclaimResult {
  final String operationId;
  final String resource;
  final List<int> years;
  final int version;
  final int reclaimedCount;
  final int skippedCount;
  final List<SharingReclaimItem> results;

  /// 契约之外的未知字段（原样保留）。
  final Map<String, dynamic> extra;

  const SharingReclaimResult({
    required this.operationId,
    required this.resource,
    required this.years,
    required this.version,
    required this.reclaimedCount,
    required this.skippedCount,
    required this.results,
    this.extra = const <String, dynamic>{},
  });

  factory SharingReclaimResult.fromJson(
    Map<String, dynamic> json, {
    String fallbackOperationId = '',
    List<int> fallbackYears = const <int>[],
  }) {
    final raw = _asMap(json);
    final items = <SharingReclaimItem>[];
    final rawResults = raw['results'];
    if (rawResults is List) {
      for (final r in rawResults) {
        items.add(SharingReclaimItem.fromJson(r));
      }
    }
    var years = _asIntList(raw['years']);
    if (years.isEmpty) years = List<int>.of(fallbackYears);
    final opId = (raw['operation_id'] ?? '').toString();
    final extra = <String, dynamic>{};
    raw.forEach((k, v) {
      if (!const <String>{
        'operation_id',
        'resource',
        'years',
        'version',
        'reclaimed_count',
        'skipped_count',
        'results',
      }.contains(k)) {
        extra[k] = _deepCopy(v);
      }
    });
    return SharingReclaimResult(
      operationId: opId.isEmpty ? fallbackOperationId : opId,
      resource: (raw['resource'] ?? 'trips').toString(),
      years: List<int>.unmodifiable(years),
      version: _asInt(raw['version'], 0),
      reclaimedCount: _asInt(
        raw['reclaimed_count'],
        items.where((i) => i.isReclaimed).length,
      ),
      skippedCount: _asInt(
        raw['skipped_count'],
        items.where((i) => i.isSkipped).length,
      ),
      results: List<SharingReclaimItem>.unmodifiable(items),
      extra: extra,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        ..._asMap(extra),
        'operation_id': operationId,
        'resource': resource,
        'years': List<int>.of(years),
        'version': version,
        'reclaimed_count': reclaimedCount,
        'skipped_count': skippedCount,
        'results': results.map((r) => r.toJson()).toList(),
      };

  int get failedCount => results.where((r) => r.isFailed).length;

  bool get hasFailures => failedCount > 0;
}

/// 本地待同步的累计局部 patch（SharedPreferences：`sharing_prefs_pending_<scope>`）。
class SharingPendingPatch {
  /// `{modules: {key: {flag: bool}}}`，深合并累积。
  final Map<String, dynamic> patch;

  /// patch 所基于的服务端 version（`expected_version`）；未知时为 null（flush 前先 GET）。
  final int? baseVersion;

  /// 本地自增序号，用于判断在途 PATCH 期间是否又有新改动。
  final int seq;

  /// 乐观应用后的完整 preferences 快照（与服务端响应同形，用于离线重启回显）。
  final Map<String, dynamic>? optimistic;

  const SharingPendingPatch({
    required this.patch,
    this.baseVersion,
    this.seq = 0,
    this.optimistic,
  });

  factory SharingPendingPatch.fromJson(Map<String, dynamic> json) {
    final raw = _asMap(json);
    final patch = _asMap(raw['patch']);
    final optimistic = raw['optimistic'];
    return SharingPendingPatch(
      patch: patch,
      baseVersion: _asNullableInt(raw['base_version']),
      seq: _asInt(raw['seq'], 0),
      optimistic: optimistic is Map ? _asMap(optimistic) : null,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'patch': _asMap(patch),
        'base_version': baseVersion,
        'seq': seq,
        'optimistic': optimistic == null ? null : _asMap(optimistic),
      };

  SharingPendingPatch copyWith({
    Map<String, dynamic>? patch,
    int? baseVersion,
    int? seq,
    Map<String, dynamic>? optimistic,
  }) =>
      SharingPendingPatch(
        patch: patch ?? this.patch,
        baseVersion: baseVersion ?? this.baseVersion,
        seq: seq ?? this.seq,
        optimistic: optimistic ?? this.optimistic,
      );
}

/// 409：其他设备已更新共享设置。服务端最新值已载入本地缓存（[latest]），pending 已清。
class SharingPreferenceConflictException implements Exception {
  final SharingPreferences? latest;
  final String message;
  final ApiException? cause;

  const SharingPreferenceConflictException({
    this.latest,
    this.message = kSharingConflictMessage,
    this.cause,
  });

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// 服务
// ---------------------------------------------------------------------------

/// 家庭共享偏好 + 历史收回服务。可注入 `http.Client` / `SharedPreferences` 便于测试。
///
/// 本地缓存 key（`<scope>` = `<去掉尾部 / 的 baseUrl>|<memberId>`，memberId 未知时用 `_`）：
///   - `sharing_prefs_cache_<scope>`   ：最近一次从服务端拿到的完整偏好 JSON（含未知字段），
///                                        有 pending 时是乐观应用后的快照。
///   - `sharing_prefs_pending_<scope>` ：离线未同步的累计 patch + base_version + 乐观快照。
class SharingService extends ChangeNotifier {
  SharingService({
    required this.baseUrl,
    required this.apiKey,
    http.Client? httpClient,
    SharedPreferences? prefs,
    String? memberId,
    Duration timeout = const Duration(seconds: 20),
  })  : _http = httpClient ?? http.Client(),
        _ownsHttp = httpClient == null,
        _prefs = prefs,
        _memberId = (memberId ?? '').trim(),
        _timeout = timeout;

  final String baseUrl;
  final String apiKey;
  final http.Client _http;
  final bool _ownsHttp;
  final Duration _timeout;

  SharedPreferences? _prefs;
  String _memberId;

  bool _loaded = false;
  Future<void>? _loadingFuture;
  bool _disposed = false;

  SharingPreferences? _cache;
  SharingPreferences? _current;
  SharingPendingPatch? _pending;
  String? _lastError;

  /// 串行化 PATCH 的队列尾（不向外抛错）。
  Future<void> _syncTail = Future<void>.value();

  // ----- 基础属性 -----

  /// 去掉尾部斜杠的服务器根地址。
  String get cleanBaseUrl => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  /// 当前成员 id（构造传入或服务端响应里的 `member_id`）。
  String get memberId => _memberId;

  /// 缓存作用域：`<baseUrl>|<memberId>`（memberId 未知时为 `_`）。
  String get scopeKey => '$cleanBaseUrl|${_memberId.isEmpty ? '_' : _memberId}';

  /// `sharing_prefs_cache_<scope>`。
  String get cacheKey => 'sharing_prefs_cache_$scopeKey';

  /// `sharing_prefs_pending_<scope>`。
  String get pendingKey => 'sharing_prefs_pending_$scopeKey';

  /// 最近一次已知的偏好（可能是离线缓存或乐观值）。
  SharingPreferences? get currentPreferences => _current;

  /// 最近一次成功从服务端落盘的偏好（有 pending 时已乐观应用）。
  SharingPreferences? get cachedPreferences => _cache;

  /// 是否还有未同步成功的局部改动。
  bool get hasPendingSync => _pending != null;

  /// 最近一次失败原因。
  String? get lastError => _lastError;

  /// 当前累计的 pending patch（只读视图，测试/调试用）。
  Map<String, dynamic>? get pendingPatch =>
      _pending == null ? null : _asMap(_pending!.patch);

  // ----- 初始化/缓存 -----

  /// 从 SharedPreferences 载入本作用域的缓存与 pending（幂等；页面 initState 先 await 它）。
  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loadingFuture ??= _load().whenComplete(() {
      _loadingFuture = null;
    });
  }

  Future<void> _load() async {
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    // 冷启动时若调用方没有传 memberId，先用「该 baseUrl + apiKey 最近一次已知的成员 id」
    // 定位上次使用的作用域，保证离线也能读到自己的缓存与 pending。缓存本身仍按成员隔离。
    if (_memberId.isEmpty) {
      final remembered = (prefs.getString(_activeMemberKey) ?? '').trim();
      if (remembered.isNotEmpty) _memberId = remembered;
    }
    final cachedMap = _tryDecodeMap(prefs.getString(cacheKey));
    if (cachedMap != null) {
      final c = SharingPreferences.fromJson(cachedMap, fallbackMemberId: _memberId);
      _cache = c;
      _current = c.copyWith(pendingSync: false);
    }
    final pendingMap = _tryDecodeMap(prefs.getString(pendingKey));
    if (pendingMap != null) {
      final p = SharingPendingPatch.fromJson(pendingMap);
      if (p.patch.isEmpty) {
        await _removePendingStorage();
      } else {
        _pending = p;
        final optRaw = p.optimistic;
        final optimistic = optRaw != null
            ? SharingPreferences.fromJson(optRaw, fallbackMemberId: _memberId)
                .copyWith(pendingSync: true)
            : (_cache?.applyPatch(p.patch).copyWith(pendingSync: true));
        if (optimistic != null) {
          _cache = optimistic;
          _current = optimistic;
        }
      }
    }
    if (_memberId.isNotEmpty) await _rememberActiveMember();
    _loaded = true;
  }

  /// 「最近一次已知成员」指针的存储 key：只由 baseUrl + apiKey 派生（apiKey 经 FNV-1a
  /// 摘要后入 key，不落明文）。它只用于冷启动定位作用域，不属于偏好数据本身。
  String get _activeMemberKey {
    var hash = 0x811c9dc5;
    final raw = '$cleanBaseUrl\u0000${apiKey.trim()}';
    for (final unit in raw.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'sharing_prefs_active_${hash.toRadixString(16).padLeft(8, '0')}';
  }

  Future<void> _rememberActiveMember() async {
    final p = _prefs;
    final id = _memberId.trim();
    if (p == null || id.isEmpty) return;
    try {
      if (p.getString(_activeMemberKey) != id) {
        await p.setString(_activeMemberKey, id);
      }
    } catch (_) {
      // 本地写失败不影响内存状态与网络流程。
    }
  }

  Future<void> _persistCache(SharingPreferences prefs) async {
    final p = _prefs;
    if (p == null) return;
    await _rememberActiveMember();
    try {
      await p.setString(cacheKey, jsonEncode(prefs.toJson()));
    } catch (_) {
      // 本地缓存写失败不影响内存状态与网络流程。
    }
  }

  Future<void> _persistPending(SharingPendingPatch pending) async {
    final p = _prefs;
    if (p == null) return;
    try {
      await p.setString(pendingKey, jsonEncode(pending.toJson()));
    } catch (_) {
      // 同上。
    }
  }

  Future<void> _removePendingStorage() async {
    final p = _prefs;
    if (p == null) return;
    try {
      await p.remove(pendingKey);
    } catch (_) {
      // 同上。
    }
  }

  void _safeNotify() {
    if (_disposed) return;
    notifyListeners();
  }

  // ----- HTTP -----

  Map<String, String> get _headers => <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
      };

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    if (cleanBaseUrl.isEmpty) {
      throw ApiException(0, '尚未配置服务器地址');
    }
    final uri = Uri.parse('$cleanBaseUrl$path');
    late http.Response res;
    switch (method) {
      case 'GET':
        res = await _http.get(uri, headers: _headers).timeout(_timeout);
        break;
      case 'POST':
        res = await _http
            .post(
              uri,
              headers: _headers,
              body: jsonEncode(body ?? const <String, dynamic>{}),
            )
            .timeout(_timeout);
        break;
      case 'PATCH':
        res = await _http
            .patch(
              uri,
              headers: _headers,
              body: jsonEncode(body ?? const <String, dynamic>{}),
            )
            .timeout(_timeout);
        break;
      default:
        throw ArgumentError('Unsupported method: $method');
    }

    dynamic rawDecoded = <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        rawDecoded = jsonDecode(utf8.decode(res.bodyBytes));
      } catch (_) {
        rawDecoded = <String, dynamic>{};
      }
    }
    final decoded = rawDecoded is Map
        ? _asMap(rawDecoded)
        : <String, dynamic>{};
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw apiExceptionFromResponse(res.statusCode, decoded);
    }
    if (rawDecoded is! Map) {
      throw ApiException(res.statusCode, '响应格式异常');
    }
    return decoded;
  }

  // ----- 偏好 -----

  /// 在线 GET 最新偏好。
  ///
  /// - 成功：更新缓存并返回服务端值；若有 pending，会把 pending 乐观应用到返回的快照上
  ///   （`pendingSync=true`），pending 的 `baseVersion` 默认保持不变，这样稍后的 PATCH
  ///   仍会按原基线检测冲突；只有传入 [baselineVersionForPending] 时才改写基线。
  /// - 失败：有缓存 → 返回缓存并标 `offline=true`（`fromCache=true`），不抛错；
  ///   无缓存 → 原样抛出（页面显示错误态 + 重试）。
  Future<SharingPreferences> fetchPreferences({
    int? baselineVersionForPending,
  }) async {
    await ensureLoaded();
    try {
      final json = await _send('GET', '/api/sharing/preferences');
      final server = SharingPreferences.fromJson(
        json,
        fallbackMemberId: _memberId,
      );
      if (server.memberId.isNotEmpty) _memberId = server.memberId;
      _lastError = null;
      if (_pending != null) {
        final pending = baselineVersionForPending != null
            ? _pending!.copyWith(baseVersion: baselineVersionForPending)
            : _pending!;
        _pending = pending;
        final local = server.applyPatch(pending.patch).copyWith(
              pendingSync: true,
              offline: false,
              fromCache: false,
              clearLastError: true,
            );
        _cache = local;
        _current = local;
        await _persistCache(local);
        await _persistPending(pending);
        _safeNotify();
        return local;
      }
      final fresh = server.copyWith(
        pendingSync: false,
        offline: false,
        fromCache: false,
        clearLastError: true,
      );
      _cache = fresh;
      _current = fresh;
      await _persistCache(fresh);
      _safeNotify();
      return fresh;
    } catch (e) {
      _lastError = e.toString();
      final cached = _cache ?? _current;
      if (cached != null) {
        final stale = cached.copyWith(
          offline: true,
          fromCache: true,
          pendingSync: _pending != null,
          lastError: e.toString(),
        );
        _current = stale;
        _safeNotify();
        return stale;
      }
      rethrow;
    }
  }

  /// 修改单个模块的开关：乐观更新本机缓存并落 pending，然后尝试 PATCH。
  ///
  /// - 成功：清 pending、采用服务端返回的新 version。
  /// - 网络失败/超时/5xx：不抛错，保留 pending，返回 `pendingSync=true` 的乐观快照。
  /// - 409：重载最新（响应体或 GET）→ 以服务端为准清 pending → 抛
  ///   [SharingPreferenceConflictException]（`latest` 为最新快照）。
  Future<SharingPreferences> updateModule(
    String module, {
    bool? shareNew,
    bool? showOnHome,
    bool? notify,
  }) async {
    await ensureLoaded();
    final fields = <String, dynamic>{
      if (shareNew != null) 'share_new': shareNew,
      if (showOnHome != null) 'show_on_home': showOnHome,
      if (notify != null) 'notify': notify,
    };
    final fallback = _current ??
        _cache ??
        SharingPreferences.initial(memberId: _memberId);
    if (fields.isEmpty) return fallback;

    final delta = <String, dynamic>{
      'modules': <String, dynamic>{module: fields},
    };
    final hadCache = _cache != null;
    final base = _current ?? _cache ?? fallback;
    final optimistic = base.applyPatch(delta).copyWith(
          pendingSync: true,
          clearLastError: true,
        );
    final mergedPatch = _pending == null
        ? delta
        : deepMergeSharingPatch(_pending!.patch, delta);
    final baseVersion = _pending != null
        ? _pending!.baseVersion
        : (hadCache ? base.version : null);
    final nextSeq = (_pending?.seq ?? 0) + 1;

    _pending = SharingPendingPatch(
      patch: mergedPatch,
      baseVersion: baseVersion,
      seq: nextSeq,
      optimistic: optimistic.toJson(),
    );
    _cache = optimistic;
    _current = optimistic;
    // 先落盘（离线/崩溃也不丢），再发网络请求。
    await _persistPending(_pending!);
    await _persistCache(optimistic);
    _safeNotify();
    return _enqueueFlush();
  }

  Future<SharingPreferences> _enqueueFlush() {
    final run = _syncTail.then((_) => _flushInternal());
    _syncTail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<SharingPreferences> _flushInternal() async {
    var pending = _pending;
    if (pending == null) {
      return _current ??
          _cache ??
          SharingPreferences.initial(memberId: _memberId);
    }
    try {
      if (pending.baseVersion == null) {
        // 未知基线（无缓存首启离线改开关）：先 GET 拿 version，再按该基线 PATCH。
        final json = await _send('GET', '/api/sharing/preferences');
        final server = SharingPreferences.fromJson(
          json,
          fallbackMemberId: _memberId,
        );
        if (server.memberId.isNotEmpty) _memberId = server.memberId;
        pending = pending.copyWith(baseVersion: server.version);
        _pending = pending;
        await _persistPending(pending);
      }
      final sentPatch = _asMap(pending.patch);
      final sentSeq = pending.seq;
      final json = await _send(
        'PATCH',
        '/api/sharing/preferences',
        body: <String, dynamic>{
          'patch': sentPatch,
          'expected_version': pending.baseVersion,
        },
      );
      var server = SharingPreferences.fromJson(
        json,
        fallbackMemberId: _memberId,
      );
      if (server.memberId.isNotEmpty) _memberId = server.memberId;
      // 容错：响应里没有 version 时按成功 +1 推进，避免后续 expected_version 恒为 0。
      if (json['version'] == null) {
        server = server.copyWith(version: (pending.baseVersion ?? 0) + 1);
      }
      final now = _pending;
      if (now == null) {
        // 理论上不会发生（pending 只在此处或冲突时清空）；稳妥地以服务端为准。
        _pending = null;
        _cache = server;
        _current = server.copyWith(
          pendingSync: false,
          offline: false,
          fromCache: false,
        );
        await _persistCache(server);
        await _removePendingStorage();
        _lastError = null;
        _safeNotify();
        return _current!;
      }
      if (now.seq == sentSeq) {
        // 全部同步成功。
        _pending = null;
        _cache = server;
        _current = server.copyWith(
          pendingSync: false,
          offline: false,
          fromCache: false,
          clearLastError: true,
        );
        await _persistCache(server);
        await _removePendingStorage();
        _lastError = null;
        _safeNotify();
        return _current!;
      }
      // 在途期间又有新的改动：只保留与已发送 patch 不同的部分，以新 version 为基线续发
      // （队列里后续那次 flush 会负责发送）。
      final remaining = _subtractPatch(now.patch, sentPatch);
      if (remaining == null || remaining.isEmpty) {
        _pending = null;
        _cache = server;
        _current = server.copyWith(
          pendingSync: false,
          offline: false,
          fromCache: false,
          clearLastError: true,
        );
        await _persistCache(server);
        await _removePendingStorage();
        _lastError = null;
        _safeNotify();
        return _current!;
      }
      final local = server
          .applyPatch(remaining)
          .copyWith(pendingSync: true, offline: false, fromCache: false);
      _pending = SharingPendingPatch(
        patch: remaining,
        baseVersion: server.version,
        seq: now.seq,
        optimistic: local.toJson(),
      );
      _cache = local;
      _current = local;
      await _persistCache(local);
      await _persistPending(_pending!);
      _safeNotify();
      return local;
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        return _handleConflict(e);
      }
      _lastError = e.toString();
      _markPendingOffline();
      return _current!;
    } catch (e) {
      _lastError = e.toString();
      _markPendingOffline();
      return _current!;
    }
  }

  void _markPendingOffline() {
    final cur = _current ?? _cache;
    if (cur != null) {
      _current = cur.copyWith(
        pendingSync: _pending != null,
        offline: true,
        lastError: _lastError,
      );
    }
    _safeNotify();
  }

  /// 409：以服务端为准。优先用响应体里的最新 preferences/version，否则重新 GET。
  Future<SharingPreferences> _handleConflict(ApiException e) async {
    final latest = await _resolveLatest(e);
    if (latest != null) {
      _pending = null;
      _cache = latest;
      _current = latest.copyWith(
        pendingSync: false,
        offline: false,
        fromCache: false,
        lastError: kSharingConflictMessage,
      );
      await _persistCache(_current!);
      await _removePendingStorage();
      _lastError = kSharingConflictMessage;
      _safeNotify();
      throw SharingPreferenceConflictException(
        latest: _current,
        message: kSharingConflictMessage,
        cause: e,
      );
    }
    // 重新 GET 也失败：无法载入最新值，保留 pending 供稍后重试，但仍提示冲突。
    _lastError = kSharingConflictMessage;
    _safeNotify();
    throw SharingPreferenceConflictException(
      latest: _current,
      message: kSharingConflictMessage,
      cause: e,
    );
  }

  Future<SharingPreferences?> _resolveLatest(ApiException e) async {
    final fromBody = _latestFromConflictBody(e.body, e.row);
    if (fromBody != null) return fromBody;
    try {
      final json = await _send('GET', '/api/sharing/preferences');
      final latest = SharingPreferences.fromJson(
        json,
        fallbackMemberId: _memberId,
      );
      if (latest.memberId.isNotEmpty) _memberId = latest.memberId;
      return latest;
    } catch (_) {
      return null;
    }
  }

  SharingPreferences? _latestFromConflictBody(
    Map<String, dynamic>? body,
    Map<String, dynamic>? row,
  ) {
    final candidates = <Map<String, dynamic>>[];
    if (body != null) {
      for (final k in const <String>['latest', 'current', 'data']) {
        final v = body[k];
        if (v is Map) candidates.add(_asMap(v));
      }
      candidates.add(body);
    }
    if (row != null) candidates.add(_asMap(row));
    for (final m in candidates) {
      if (m['preferences'] is Map) {
        return SharingPreferences.fromJson(
          m,
          fallbackMemberId: _memberId,
        );
      }
    }
    return null;
  }

  /// 从 [current] 中剔除与 [sent] 相同的叶子，返回剩余 patch（没有则 null）。
  Map<String, dynamic>? _subtractPatch(
    Map<String, dynamic> current,
    Map<String, dynamic> sent,
  ) {
    final out = <String, dynamic>{};
    final sentMods = _asMap(sent['modules']);
    current.forEach((k, v) {
      if (k == 'modules' && v is Map) {
        final mods = <String, dynamic>{};
        final curMods = _asMap(v);
        curMods.forEach((mod, fields) {
          if (fields is! Map) {
            mods[mod] = _deepCopy(fields);
            return;
          }
          final sentFields = _asMap(sentMods[mod]);
          final remain = <String, dynamic>{};
          _asMap(fields).forEach((f, fv) {
            if (!sentFields.containsKey(f) || sentFields[f] != fv) {
              remain[f] = _deepCopy(fv);
            }
          });
          if (remain.isNotEmpty) mods[mod] = remain;
        });
        if (mods.isNotEmpty) out['modules'] = mods;
      } else {
        out[k] = _deepCopy(v);
      }
    });
    return out.isEmpty ? null : out;
  }

  /// 把 pending patch 发到服务端（同一实例内串行）。
  ///
  /// 返回 true 表示当前已没有待同步项（本来就没有，或刚刚同步成功）；
  /// 网络失败/超时/5xx 返回 false 并保留 pending；409 抛
  /// [SharingPreferenceConflictException]（此时服务端最新值已载入并清 pending）。
  Future<bool> flushPending() async {
    await ensureLoaded();
    if (_pending == null) return true;
    final result = await _enqueueFlush();
    return _pending == null && !result.pendingSync;
  }

  // ----- 历史收回 -----

  /// 预览按年收回自己名下仍对全家可见的过往足迹（不修改数据）。
  Future<SharingReclaimPreview> previewReclaim({
    required List<int> years,
  }) async {
    final ys = years.toSet().toList()..sort();
    final json = await _send(
      'POST',
      '/api/sharing/reclaim/preview',
      body: <String, dynamic>{'resource': 'trips', 'years': ys},
    );
    return SharingReclaimPreview.fromJson(json, fallbackYears: ys);
  }

  /// 执行收回。失败（网络/超时/5xx）会抛错，调用方用**同一个** [operationId] 重试（服务端幂等）。
  Future<SharingReclaimResult> executeReclaim({
    required List<int> years,
    required String operationId,
  }) async {
    final ys = years.toSet().toList()..sort();
    final json = await _send(
      'POST',
      '/api/sharing/reclaim',
      body: <String, dynamic>{
        'resource': 'trips',
        'years': ys,
        'confirm': true,
        'operation_id': operationId,
      },
    );
    return SharingReclaimResult.fromJson(
      json,
      fallbackOperationId: operationId,
      fallbackYears: ys,
    );
  }

  // ----- 工具 -----

  /// 生成 UUID v4 形式的操作 ID（不引入新包；`Random.secure()` 不可用时退回 `Random()`）。
  static String generateOperationId() {
    Random random;
    try {
      random = Random.secure();
    } catch (_) {
      random = Random();
    }
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int b) => b.toRadixString(16).padLeft(2, '0');
    final b = bytes.map(hex).join();
    return '${b.substring(0, 8)}-${b.substring(8, 12)}-'
        '${b.substring(12, 16)}-${b.substring(16, 20)}-${b.substring(20)}';
  }

  @override
  void dispose() {
    _disposed = true;
    if (_ownsHttp) {
      try {
        _http.close();
      } catch (_) {
        // 忽略关闭异常。
      }
    }
    super.dispose();
  }
}
