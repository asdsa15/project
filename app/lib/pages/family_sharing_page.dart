// v1.7 P0.2 家庭共享设置页。
//
// 入口（lead 接线）：profile_page.dart 的 v1.7 卡片内 \
//   FamilySharingPage(state: s)  —— 与 HomePreferencesPage(state: s) 相同的跳转方式。
//
// 构造：`FamilySharingPage({super.key, AppState? state, SharingService? service})`
//   - state 未传时回退 `AppStateRegistry.current`；
//   - service 未传时用 `state.client.baseUrl` / `state.client.apiKey` 新建
//     `SharingService`（页面负责 dispose）；测试/复用场景可直接注入 service。
//
// 页面只做展示与编排：偏好读写、乐观更新、离线 pending、409 处理都在 SharingService 里。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/sharing_service.dart';
import '../utils/trip_scope.dart';
import 'home_preferences_page.dart' show AppStateRegistry;

/// 三项开关的内部枚举。
enum _SharingField { shareNew, showOnHome, notify }

/// 弹窗 key 用的短后缀：与开关 key（`sharing-<module>-share/-home/-notify`）保持一致。
String _fieldKey(_SharingField field) {
  switch (field) {
    case _SharingField.shareNew:
      return 'share';
    case _SharingField.showOnHome:
      return 'home';
    case _SharingField.notify:
      return 'notify';
  }
}

/// 模块影响范围分类。
enum _ModuleKind {
  /// 内容类：新建的{模块}默认对全家可见（足迹/相册/纪念日）。
  open,

  /// 家庭共享类：在家庭入口创建的内容会进入家庭空间。
  family,

  /// 忙闲类：默认只共享忙闲时间段，详情仅自己可见（课表/班次）。
  busy,

  /// 私人类：新增个人记录默认仅自己可见（账本/成绩/健康/AI）。
  private,
}

class _SharingModuleSpec {
  final String key;
  final String label;

  /// 用于「新建的{content}」等文案的名词。
  final String content;
  final IconData icon;
  final _ModuleKind kind;

  const _SharingModuleSpec(this.key, this.label, this.content, this.icon, this.kind);
}

/// 固定顺序的 16 个可分享模块（与 [kSharingModuleOrder] 一致）。
const List<_SharingModuleSpec> _kModuleSpecs = <_SharingModuleSpec>[
  _SharingModuleSpec('trips', '足迹', '足迹', Icons.route_outlined, _ModuleKind.open),
  _SharingModuleSpec('albums', '家庭相册', '相册', Icons.photo_library_outlined, _ModuleKind.open),
  _SharingModuleSpec('anniversaries', '纪念日', '纪念日', Icons.cake_outlined, _ModuleKind.open),
  _SharingModuleSpec('shopping', '家庭购物', '购物清单', Icons.shopping_cart_outlined, _ModuleKind.family),
  _SharingModuleSpec('kitchen', '厨房', '厨房内容', Icons.soup_kitchen_outlined, _ModuleKind.family),
  _SharingModuleSpec('chores', '家务', '家务安排', Icons.cleaning_services_outlined, _ModuleKind.family),
  _SharingModuleSpec('schedule', '共同日程', '共同日程', Icons.event_note_outlined, _ModuleKind.family),
  _SharingModuleSpec('courses', '课表', '课程记录', Icons.school_outlined, _ModuleKind.busy),
  _SharingModuleSpec('shifts', '工作班次', '班次记录', Icons.work_history_outlined, _ModuleKind.busy),
  _SharingModuleSpec('assets', '公共资产', '资产记录', Icons.inventory_2_outlined, _ModuleKind.family),
  _SharingModuleSpec('subscriptions', '共同订阅', '订阅记录', Icons.subscriptions_outlined, _ModuleKind.family),
  _SharingModuleSpec('shared_expenses', '公用费用', '费用记录', Icons.receipt_long_outlined, _ModuleKind.family),
  _SharingModuleSpec('ledger', '私人账本', '账本记录', Icons.account_balance_wallet_outlined, _ModuleKind.private),
  _SharingModuleSpec('grades', '成绩', '成绩记录', Icons.grading_outlined, _ModuleKind.private),
  _SharingModuleSpec('health', '健康', '健康记录', Icons.monitor_heart_outlined, _ModuleKind.private),
  _SharingModuleSpec('ai', 'AI 对话', 'AI 对话', Icons.smart_toy_outlined, _ModuleKind.private),
];

_SharingModuleSpec _specOf(String key) {
  for (final s in _kModuleSpecs) {
    if (s.key == key) return s;
  }
  return _SharingModuleSpec(key, key, key, Icons.tune_outlined, _ModuleKind.family);
}

String _fieldTitle(_SharingField f) {
  switch (f) {
    case _SharingField.shareNew:
      return '分享我新建的内容';
    case _SharingField.showOnHome:
      return '在我的首页显示';
    case _SharingField.notify:
      return '通知我';
  }
}

/// 模块卡片上 share_new 开启时的副标题。
String _shareNewSummary(_SharingModuleSpec spec) {
  switch (spec.kind) {
    case _ModuleKind.open:
      return '新建的${spec.content}默认对全家可见';
    case _ModuleKind.family:
      return '在家庭入口创建的${spec.content}会进入家庭空间';
    case _ModuleKind.busy:
      return '新记录默认只共享忙闲时间段，详情仅自己可见';
    case _ModuleKind.private:
      return '新增的${spec.content}默认对全家可见；敏感内容请谨慎开启';
  }
}

/// 确认弹窗里的「影响说明」（随模块与开关动态）。
String _impactText(_SharingModuleSpec spec, _SharingField field, bool value) {
  switch (field) {
    case _SharingField.shareNew:
      if (!value) {
        return '关闭后，新建的${spec.content}默认仅自己可见；旧记录保留原范围。';
      }
      switch (spec.kind) {
        case _ModuleKind.open:
          return '开启后，新建的${spec.content}默认对全家可见。';
        case _ModuleKind.family:
          return '开启后，在家庭入口创建的${spec.content}会进入家庭空间。';
        case _ModuleKind.busy:
          return '开启后，新记录默认只共享忙闲时间段，详情仅自己可见。';
        case _ModuleKind.private:
          return '开启后，新增的${spec.content}默认对全家可见；敏感内容请谨慎开启。';
      }
    case _SharingField.showOnHome:
      if (value) {
        return '开启后，${spec.content}会显示在我的首页卡片上；只影响我的首页，不改变对家人的可见范围。';
      }
      return '关闭后只隐藏我的首页卡片；我仍可从家庭入口查看，其他家人仍能看到我分享的内容。';
    case _SharingField.notify:
      if (value) {
        return '开启后，${spec.content}有新的家庭动态时会推送通知给我。';
      }
      return '关闭后不推送该类家庭动态；仍可在应用内查看。';
  }
}

String _friendlyError(Object e) {
  if (e is SharingPreferenceConflictException) return e.message;
  if (e is FormatException) return '数据格式异常';
  final s = e.toString();
  final cleaned = s.replaceFirst(RegExp(r'^(Exception|ApiException|ClientException):\s*'), '');
  return cleaned.length > 160 ? '${cleaned.substring(0, 160)}…' : cleaned;
}

/// 家庭共享设置页。AppBar 标题「家庭共享」。
class FamilySharingPage extends StatefulWidget {
  const FamilySharingPage({super.key, this.state, this.service});

  /// 传入当前 AppState；未传时回退 `AppStateRegistry.current`。
  final AppState? state;

  /// 可注入的共享服务（测试用）；未传时按 `state.client` 的 baseUrl/apiKey 现场构造。
  final SharingService? service;

  @override
  State<FamilySharingPage> createState() => _FamilySharingPageState();
}

class _FamilySharingPageState extends State<FamilySharingPage> {
  late final SharingService _service;
  late final bool _ownsService;

  bool _initializing = true;
  bool _loadFailed = false;
  String _loadError = '';
  int _loadSeq = 0;

  SharingPreferences? _prefs;

  /// 冲突等一次性提示（内联条，成功操作后清除）。
  String? _notice;

  // 模块开关在途集合：同模块请求返回前禁用该卡片的开关，防重复。
  final Set<String> _busyModules = <String>{};
  bool _retryingSync = false;

  // 管理过去分享。
  final Set<int> _selectedYears = <int>{};
  bool _previewing = false;
  bool _reclaiming = false;
  SharingReclaimPreview? _preview;
  List<int>? _lastPreviewYears;
  String? _previewError;
  String? _reclaimError;
  String? _reclaimOpId;
  List<int>? _reclaimYears;
  SharingReclaimResult? _reclaimResult;

  AppState? get _state => widget.state ?? AppStateRegistry.current;

  @override
  void initState() {
    super.initState();
    final s = _state;
    if (widget.service != null) {
      _service = widget.service!;
      _ownsService = false;
    } else {
      _service = SharingService(
        baseUrl: s?.client.baseUrl ?? '',
        apiKey: s?.client.apiKey ?? '',
        memberId: (s?.currentMember?['id'] ??
                s?.currentMember?['member_id'] ??
                '')
            .toString(),
      );
      _ownsService = true;
    }
    _service.addListener(_onServiceChanged);
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _service.removeListener(_onServiceChanged);
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  void _onServiceChanged() {
    if (!mounted) return;
    final cur = _service.currentPreferences;
    if (cur == null) return;
    setState(() {
      _prefs = cur;
    });
  }

  // ---------------------------------------------------------------------------
  // 加载
  // ---------------------------------------------------------------------------

  Future<void> _bootstrap() async {
    final seq = ++_loadSeq;
    if (mounted) {
      setState(() {
        _initializing = true;
        _loadFailed = false;
        _loadError = '';
      });
    }
    try {
      await _service.ensureLoaded();
    } catch (_) {
      // 本地缓存损坏也不阻塞：继续尝试在线拉取。
    }
    if (!mounted || seq != _loadSeq) return;
    final cached = _service.currentPreferences;
    if (cached != null) {
      // 先显示缓存，再刷新。
      setState(() {
        _prefs = cached;
        _initializing = false;
      });
    }
    await _refresh(seq);
  }

  /// 拉取最新偏好；失败且无缓存时进入错误态。返回是否成功。
  Future<bool> _refresh(int seq) async {
    try {
      final fresh = await _service.fetchPreferences();
      if (!mounted || seq != _loadSeq) return true;
      setState(() {
        _prefs = fresh;
        _initializing = false;
        _loadFailed = false;
        _loadError = '';
      });
      return true;
    } catch (e) {
      if (!mounted || seq != _loadSeq) return false;
      final fallback = _service.currentPreferences;
      setState(() {
        _initializing = false;
        if (fallback != null) {
          _prefs = fallback;
          _loadFailed = false;
        } else {
          _prefs = null;
          _loadFailed = true;
          _loadError = _friendlyError(e);
        }
      });
      return false;
    }
  }

  Future<void> _pullRefresh() async {
    final seq = ++_loadSeq;
    final ok = await _refresh(seq);
    if (!mounted) return;
    if (!ok) {
      _snack('刷新失败，显示的是上次同步的设置');
    } else if ((_prefs?.pendingSync ?? false) || _service.hasPendingSync) {
      await _retrySync();
    }
  }

  // ---------------------------------------------------------------------------
  // 小工具
  // ---------------------------------------------------------------------------

  void _snack(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  String get _myId =>
      (_state?.currentMember?['id'] ?? _state?.currentMember?['member_id'] ?? '')
          .toString()
          .trim();

  /// 当前可见范围（成员数 + 展示名）。
  ({int count, List<String> names}) _visibleScope() {
    final state = _state;
    final members = state?.familyMembers ?? const <Map<String, dynamic>>[];
    final me = state?.currentMember;
    final byId = <String, String>{};
    for (final m in members) {
      final id = (m['id'] ?? m['member_id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      final name = memberDisplayName(m, fallback: id);
      if (name.isNotEmpty) byId[id] = name;
    }
    final meId = _myId;
    final meName = memberDisplayName(me, fallback: '我');
    if (meId.isNotEmpty && meName.isNotEmpty) byId.putIfAbsent(meId, () => meName);

    final ids = _prefs?.effectiveScopeMemberIds ?? const <String>[];
    final names = <String>[];
    if (ids.isNotEmpty) {
      for (final id in ids) {
        final n = byId[id];
        if (n != null && n.isNotEmpty && !names.contains(n)) names.add(n);
      }
      return (count: ids.length, names: names);
    }
    for (final n in byId.values) {
      if (n.isNotEmpty && !names.contains(n)) names.add(n);
    }
    final count = names.isNotEmpty ? names.length : (me != null ? 1 : 0);
    return (count: count, names: names);
  }

  /// 年份选项：优先从「本人名下、对全家可见、未删除、非今年」的行程推导；无数据回退最近 5 年。
  List<int> _yearOptions() {
    final now = DateTime.now().year;
    final meId = _myId;
    final trips = _state?.trips ?? const <Map<String, dynamic>>[];
    final years = <int>{};
    for (final t in trips) {
      if (t['deleted_at'] != null) continue;
      if (meId.isEmpty) continue;
      if (tripOwnerIdOf(t) != meId) continue;
      if (tripVisibilityOf(t) != 'family') continue;
      final y = _tripYear(t);
      if (y == null || y >= now || y < 1900) continue;
      years.add(y);
    }
    if (years.isEmpty) {
      for (var i = 1; i <= 5; i++) {
        years.add(now - i);
      }
    }
    final sorted = years.toList()..sort((a, b) => b.compareTo(a));
    return sorted.take(10).toList();
  }

  int? _tripYear(Map<String, dynamic> t) {
    for (final key in const <String>[
      'start_date',
      'startDate',
      'start_time',
      'date',
      'year',
      'end_date',
      'endDate',
    ]) {
      final v = t[key];
      if (v == null) continue;
      if (v is int) {
        if (v >= 1900 && v <= 3000) return v;
        continue;
      }
      if (v is DateTime) return v.year;
      final s = v.toString().trim();
      if (s.isEmpty) continue;
      final m = RegExp(r'^(\d{4})').firstMatch(s);
      if (m != null) {
        final y = int.tryParse(m.group(1)!);
        if (y != null && y >= 1900) return y;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // 开关：确认 → 乐观更新 → 旧版 home_json 兼容
  // ---------------------------------------------------------------------------

  Future<void> _onToggle(SharingModule module, _SharingField field, bool value) async {
    if (_busyModules.contains(module.key) || _reclaiming) return;
    final spec = _specOf(module.key);
    final impact = _impactText(spec, field, value);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          key: ValueKey('sharing-dialog-${module.key}-${_fieldKey(field)}'),
          title: const Text('更改共享设置'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '${spec.label} · ${_fieldTitle(field)}',
                  style: Theme.of(ctx)
                      .textTheme
                      .labelLarge
                      ?.copyWith(color: cs.primary, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Text(
                  impact,
                  softWrap: true,
                  style: Theme.of(ctx).textTheme.bodyMedium?.copyWith(height: 1.45),
                ),
                if (field == _SharingField.shareNew) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    value
                        ? '只影响以后新建的内容；已分享的内容保留原范围。'
                        : '已分享的旧内容不会被追溯收回，可在页面下方「管理过去分享」。',
                    softWrap: true,
                    style: Theme.of(ctx)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant, height: 1.4),
                  ),
                ],
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: ValueKey('sharing-dialog-cancel-${module.key}-${_fieldKey(field)}'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: ValueKey('sharing-dialog-ok-${module.key}-${_fieldKey(field)}'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认更改'),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) return;

    setState(() {
      _busyModules.add(module.key);
    });

    SharingPreferences? result;
    var conflict = false;
    String? failure;
    try {
      result = await _service.updateModule(
        module.key,
        shareNew: field == _SharingField.shareNew ? value : null,
        showOnHome: field == _SharingField.showOnHome ? value : null,
        notify: field == _SharingField.notify ? value : null,
      );
    } on SharingPreferenceConflictException catch (e) {
      conflict = true;
      result = e.latest;
    } catch (e) {
      failure = _friendlyError(e);
    }

    // 旧版兼容：trips 的三项同步进现有 home_json（只改对应 key，保留未知 key）。
    // 以最终生效值为准：成功/乐观 pending 时是本次期望值；409 时是服务端最新值（避免旧入口逆着服务端跑）。
    if (module.key == 'trips') {
      final resolvedTrips = result?.module('trips');
      await _syncLegacyHomeJson(
        shareNew: field == _SharingField.shareNew
            ? (resolvedTrips?.shareNew ?? value)
            : null,
        showOnHome: field == _SharingField.showOnHome
            ? (resolvedTrips?.showOnHome ?? value)
            : null,
        notify: field == _SharingField.notify
            ? (resolvedTrips?.notify ?? value)
            : null,
      );
    }

    if (!mounted) return;
    final latest = result ?? _service.currentPreferences;
    setState(() {
      _busyModules.remove(module.key);
      if (latest != null) _prefs = latest;
      if (conflict) {
        _notice = kSharingConflictMessage;
      } else if (failure == null && !(latest?.pendingSync ?? false)) {
        _notice = null;
      }
    });

    if (conflict) {
      _snack(kSharingConflictMessage);
    } else if (failure != null) {
      _snack('保存失败：$failure');
    } else if (latest?.pendingSync ?? false) {
      _snack('已在本机保存，待同步；其他设备将在同步后生效');
    }
  }

  /// 把 trips 的设置同步进现有 `home_json`，让旧版 `trip_editor_sheet` 等立刻生效。
  /// 只改对应 key，保留 home_json 里其它字段；失败吞掉不阻塞。
  Future<void> _syncLegacyHomeJson({
    bool? shareNew,
    bool? showOnHome,
    bool? notify,
  }) async {
    final state = _state;
    if (state == null) return;
    if (shareNew == null && showOnHome == null && notify == null) return;
    try {
      final raw = state.memberSettings?['home_json'];
      Map<String, dynamic> obj = <String, dynamic>{};
      if (raw is Map) {
        obj = Map<String, dynamic>.from(raw);
      } else if (raw is String && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) obj = Map<String, dynamic>.from(decoded);
      }
      if (shareNew != null) {
        // trip_editor_sheet 读 camelCase；home_prefs 读 snake_case。两套都写。
        obj['shareNewTripsByDefault'] = shareNew;
        obj['share_new_trips_by_default'] = shareNew;
      }
      if (showOnHome != null) {
        obj['showFamilyOnHome'] = showOnHome;
        obj['show_family_on_home'] = showOnHome;
      }
      if (notify != null) {
        obj['notifyFamily'] = notify;
        obj['notify_family'] = notify;
      }
      await state.patchMemberSettings(<String, dynamic>{'home_json': jsonEncode(obj)});
    } catch (_) {
      // 旧版兼容键同步失败不影响新共享设置。
    }
  }

  Future<void> _retrySync() async {
    if (_retryingSync) return;
    setState(() {
      _retryingSync = true;
    });
    var ok = false;
    var conflict = false;
    String? err;
    try {
      ok = await _service.flushPending();
    } on SharingPreferenceConflictException catch (e) {
      conflict = true;
      err = e.message;
    } catch (e) {
      err = _friendlyError(e);
    }
    if (!mounted) return;
    final latest = _service.currentPreferences;
    setState(() {
      _retryingSync = false;
      if (latest != null) _prefs = latest;
      if (conflict) {
        _notice = kSharingConflictMessage;
      } else if (ok) {
        _notice = null;
      }
    });
    if (conflict) {
      _snack(kSharingConflictMessage);
    } else if (!ok) {
      _snack('同步失败：${err ?? '请检查网络后重试'}');
    } else {
      _snack('已同步到服务器，其他设备刷新后生效');
    }
  }

  // ---------------------------------------------------------------------------
  // 管理过去分享
  // ---------------------------------------------------------------------------

  void _onYearToggled(int year, bool selected) {
    if (_reclaiming) return;
    setState(() {
      if (selected) {
        _selectedYears.add(year);
      } else {
        _selectedYears.remove(year);
      }
      // 选择变化后旧预览不再对应所选年份，清掉预览与上次失败的操作。
      _preview = null;
      _lastPreviewYears = null;
      _previewError = null;
      _reclaimError = null;
      _reclaimOpId = null;
      _reclaimYears = null;
    });
  }

  void _cancelPreview() {
    if (_reclaiming) return;
    setState(() {
      _preview = null;
      _lastPreviewYears = null;
      _previewError = null;
      _reclaimError = null;
      _reclaimOpId = null;
      _reclaimYears = null;
    });
  }

  Future<void> _doPreview() async {
    if (_previewing || _reclaiming) return;
    final years = _selectedYears.toList()..sort();
    if (years.isEmpty) {
      _snack('请先选择要收回的年份');
      return;
    }
    setState(() {
      _previewing = true;
      _previewError = null;
      _reclaimError = null;
      _reclaimOpId = null;
      _reclaimYears = null;
    });
    try {
      final p = await _service.previewReclaim(years: years);
      if (!mounted) return;
      setState(() {
        _previewing = false;
        _preview = p;
        _lastPreviewYears = years;
      });
    } catch (e) {
      if (!mounted) return;
      final msg = _friendlyError(e);
      setState(() {
        _previewing = false;
        _preview = null;
        _previewError = msg;
      });
      _snack('预览失败：$msg');
    }
  }

  Future<void> _onConfirmReclaim() async {
    final p = _preview;
    if (p == null || _reclaiming || _previewing) return;
    if (!p.canReclaim || p.eligibleCount <= 0) return;
    final years = _lastPreviewYears ?? (_selectedYears.toList()..sort());
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          key: const ValueKey('sharing-reclaim-dialog-confirm'),
          title: const Text('确认收回过往分享？'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '将把你名下 ${years.join('、')} 年仍对全家可见的 ${p.eligibleCount} 条足迹改为仅自己可见；'
                  '关联的 ${p.photoCount} 张照片与 ${p.memoryCount} 条旅行回忆的共享范围也会随之收回。',
                  softWrap: true,
                  style: Theme.of(ctx).textTheme.bodyMedium?.copyWith(height: 1.45),
                ),
                const SizedBox(height: 8),
                Text(
                  '此操作不可撤销；其他家人的设备需刷新权限后才不可见，收回后你的点亮城市可能减少。',
                  softWrap: true,
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                        color: cs.error,
                        height: 1.4,
                      ),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey('sharing-reclaim-dialog-cancel'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('sharing-reclaim-dialog-ok'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认收回'),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) return;
    final opId = SharingService.generateOperationId();
    await _executeReclaim(years: years, operationId: opId);
  }

  /// 执行收回。失败后「重试」必须用同一个 [operationId]（服务端幂等）。
  Future<void> _executeReclaim({
    required List<int> years,
    required String operationId,
  }) async {
    if (_reclaiming) return;
    setState(() {
      _reclaiming = true;
      _reclaimError = null;
      _reclaimOpId = operationId;
      _reclaimYears = years;
    });
    SharingReclaimResult? result;
    String? err;
    try {
      result = await _service.executeReclaim(years: years, operationId: operationId);
    } catch (e) {
      err = _friendlyError(e);
    }
    if (!mounted) return;
    final SharingReclaimResult? done = result;
    if (done != null) {
      setState(() {
        _reclaiming = false;
        _reclaimError = null;
        _reclaimResult = done;
        _reclaimOpId = null;
        _reclaimYears = null;
        _preview = null;
        _lastPreviewYears = null;
        _selectedYears.removeAll(done.years.isNotEmpty ? done.years : years);
      });
      // 刷新本地行程（点亮城市/足迹列表）；失败忽略。
      try {
        await _state?.syncAll();
      } catch (_) {
        // 忽略刷新失败：结果卡仍然有效，用户可稍后下拉同步。
      }
      if (!mounted) return;
      _snack('已收回 ${done.reclaimedCount} 条，跳过 ${done.skippedCount} 条');
    } else {
      setState(() {
        _reclaiming = false;
        _reclaimError = err ?? '收回失败，请重试';
      });
      _snack('收回失败：${err ?? '请重试'}');
    }
  }

  // ---------------------------------------------------------------------------
  // build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('家庭共享')),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_prefs == null && (_initializing || !_loadFailed)) {
      return const Center(
        child: CircularProgressIndicator(key: ValueKey('sharing-loading')),
      );
    }
    final prefs = _prefs;
    if (prefs == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.cloud_off_outlined, size: 44, color: cs.outline),
              const SizedBox(height: 12),
              Text(
                '暂时无法加载共享设置',
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                _loadError.isEmpty ? '请检查网络连接后重试。' : _loadError,
                textAlign: TextAlign.center,
                softWrap: true,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                key: const ValueKey('sharing-retry'),
                onPressed: () {
                  unawaited(_bootstrap());
                },
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _pullRefresh,
      child: ListView(
        key: const ValueKey('sharing-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
        children: <Widget>[
          if (prefs.offline)
            _InfoBanner(
              key: const ValueKey('sharing-offline-banner'),
              icon: Icons.wifi_off_outlined,
              text: '离线：显示的是上次同步的设置',
              background: cs.surfaceContainerHighest,
              foreground: cs.onSurfaceVariant,
            ),
          if (prefs.pendingSync || _service.hasPendingSync)
            _PendingBanner(
              key: const ValueKey('sharing-pending-banner'),
              retrying: _retryingSync,
              onRetry: _retrySync,
            ),
          if (_notice != null)
            _InfoBanner(
              key: const ValueKey('sharing-notice-banner'),
              icon: Icons.info_outline,
              text: _notice!,
              background: cs.errorContainer,
              foreground: cs.onErrorContainer,
            ),
          _buildIntroCard(context),
          _buildScopeCard(context),
          const SizedBox(height: 2),
          Wrap(spacing:5,children:[
            ChoiceChip(label:const Text('全部'),selected:_moduleFilter==null,onSelected:(_)=>setState(()=>_moduleFilter=null)),
            for(final spec in _kModuleSpecs)ChoiceChip(
              showCheckmark:false,label:Text('${spec.label} · ${prefs.module(spec.key).shareNew?'共享':'私有'}'),selected:_moduleFilter==spec.key,
              onSelected:(v)=>setState(()=>_moduleFilter=v?spec.key:null)),
          ]),
          for (final spec in _kModuleSpecs)if(_moduleFilter==null||_moduleFilter==spec.key)_buildModuleCard(context, spec),
          _buildManageHistory(context),
        ],
      ),
    );
  }

  Widget _buildIntroCard(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Card(
      key: const ValueKey('sharing-intro-card'),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.family_restroom_outlined, size: 20, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '分人共享，各自可控',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '这些设置只影响你以后新建的内容和你的首页；已经分享出去的内容不会因为关闭开关被追溯公开或收回，可在下方管理过去分享。',
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildScopeCard(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final scope = _visibleScope();
    return Card(
      key: const ValueKey('sharing-scope-card'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.visibility_outlined, size: 18, color: cs.primary),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '当前可见范围：家庭（${scope.count} 位成员）',
                    softWrap: true,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (scope.names.isNotEmpty)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final n in scope.names)
                    Container(
                      key: ValueKey('sharing-scope-member-$n'),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        n,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              )
            else
              Text(
                '暂无家庭成员信息；共享内容默认对全家可见。',
                softWrap: true,
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
          ],
        ),
      ),
    );
  }

  String? _moduleFilter;
  Widget _buildModuleCard(BuildContext context, _SharingModuleSpec spec) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final prefs = _prefs!;
    final module = prefs.module(spec.key);
    final busy = _busyModules.contains(spec.key);
    final shared = module.shareNew;

    return Card(
      key: ValueKey('sharing-card-${spec.key}'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(spec.icon, size: 19, color: cs.onPrimaryContainer),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    spec.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  key: ValueKey('sharing-badge-${spec.key}'),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: shared ? cs.primaryContainer : cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    shared ? '默认家人可见' : '默认仅自己',
                    maxLines: 1,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: shared ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            SwitchListTile(
              key: ValueKey('sharing-${spec.key}-share'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('分享我新建的内容'),
              subtitle: Text(
                shared ? _shareNewSummary(spec) : '新建内容默认仅自己可见；旧记录保留原范围',
                softWrap: true,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
              value: shared,
              onChanged: busy ? null : (v) => _onToggle(module, _SharingField.shareNew, v),
            ),
            SwitchListTile(
              key: ValueKey('sharing-${spec.key}-home'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('在我的首页显示'),
              subtitle: Text(
                module.showOnHome
                    ? '在首页展示${spec.label}相关卡片'
                    : '只隐藏我的首页卡片；我仍可从家庭入口查看，其他家人仍能看到我分享的内容',
                softWrap: true,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
              value: module.showOnHome,
              onChanged: busy ? null : (v) => _onToggle(module, _SharingField.showOnHome, v),
            ),
            SwitchListTile(
              key: ValueKey('sharing-${spec.key}-notify'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('通知我'),
              subtitle: Text(
                module.notify
                    ? '有新动态时推送通知'
                    : '不推送该类家庭动态；仍可在应用内查看',
                softWrap: true,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
              value: module.notify,
              onChanged: busy ? null : (v) => _onToggle(module, _SharingField.notify, v),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildManageHistory(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final years = _yearOptions();
    final p = _preview;
    final result = _reclaimResult;
    final busy = _previewing || _reclaiming;

    return Card(
      key: const ValueKey('sharing-manage-history'),
      margin: const EdgeInsets.only(top: 4, bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(Icons.history_toggle_off, size: 19, color: cs.onSecondaryContainer),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '管理过去分享',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '把已分享给家人的过往足迹改为仅自己可见；收回后家人的设备需刷新权限，可能减少你的点亮城市。',
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '只统计你名下仍对全家可见的行程；年份来自你的行程记录，无数据时列出最近 5 年。',
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                for (final y in years)
                  FilterChip(
                    key: ValueKey('sharing-reclaim-year-$y'),
                    label: Text('$y 年'),
                    selected: _selectedYears.contains(y),
                    onSelected: _reclaiming ? null : (v) => _onYearToggled(y, v),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                key: const ValueKey('sharing-reclaim-preview'),
                onPressed: busy ? null : _doPreview,
                icon: _previewing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.search_outlined, size: 18),
                label: Text(_previewing ? '正在预览…' : '预览'),
              ),
            ),
            if (_previewError != null)
              _ErrorBox(
                key: const ValueKey('sharing-reclaim-preview-error'),
                text: '预览失败：$_previewError',
                retryKey: const ValueKey('sharing-reclaim-preview-retry'),
                retryLabel: '重试预览',
                busy: busy,
                onRetry: _doPreview,
              ),
            if (p != null) _buildPreviewCard(context, p),
            if (result != null) _buildResultCard(context, result),
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewCard(BuildContext context, SharingReclaimPreview p) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final cities = p.affectedCityNames;
    final canConfirm = p.canReclaim && p.eligibleCount > 0 && !_reclaiming && !_previewing;
    final years = p.years.isNotEmpty ? p.years : (_lastPreviewYears ?? const <int>[]);
    final yearsText = years.isEmpty ? '' : '（${years.join('、')} 年）';

    return Card(
      key: const ValueKey('sharing-reclaim-preview-card'),
      margin: const EdgeInsets.only(top: 12),
      color: cs.surfaceContainerLow,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '收回预览$yearsText',
              softWrap: true,
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            _MetricRow(
              icon: Icons.route_outlined,
              text: '将收回 ${p.eligibleCount} 条足迹',
            ),
            _MetricRow(
              icon: Icons.photo_library_outlined,
              text: '关联 ${p.photoCount} 张照片',
            ),
            _MetricRow(
              icon: Icons.auto_awesome_outlined,
              text: '${p.memoryCount} 条旅行回忆',
            ),
            _MetricRow(
              icon: Icons.location_city_outlined,
              text: '可能减少的点亮城市：${cities.isEmpty ? '无' : cities.join('、')}',
            ),
            if (p.byYear.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                '按年明细',
                style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 2),
              for (final y in p.byYear)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    _yearPreviewLine(y),
                    softWrap: true,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
            ],
            if (p.eligibleCount <= 0) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                '所选年份没有可收回的共享足迹',
                softWrap: true,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            if (_reclaimError != null)
              _ErrorBox(
                key: const ValueKey('sharing-reclaim-error'),
                text: '收回失败：$_reclaimError',
                retryKey: const ValueKey('sharing-reclaim-retry'),
                retryLabel: '重试',
                busy: _reclaiming,
                // 失败重试复用同一个 operation_id（服务端幂等）。
                onRetry: (_reclaimOpId == null || _reclaimYears == null || _reclaiming)
                    ? null
                    : () => _executeReclaim(
                          years: _reclaimYears!,
                          operationId: _reclaimOpId!,
                        ),
              ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  TextButton(
                    key: const ValueKey('sharing-reclaim-cancel'),
                    onPressed: _reclaiming ? null : _cancelPreview,
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    key: const ValueKey('sharing-reclaim-confirm'),
                    onPressed: canConfirm ? _onConfirmReclaim : null,
                    child: Text(_reclaiming ? '正在收回…' : '确认收回'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _yearPreviewLine(SharingReclaimYearPreview y) {
    final cities = y.affectedCityNames;
    final buf = StringBuffer(
      '${y.year} 年：${y.eligibleCount} 条足迹 · ${y.photoCount} 张照片 · ${y.memoryCount} 条回忆',
    );
    if (cities.isNotEmpty) {
      buf.write('；涉及城市：${cities.join('、')}');
    }
    return buf.toString();
  }

  Widget _buildResultCard(BuildContext context, SharingReclaimResult r) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Card(
      key: const ValueKey('sharing-reclaim-result'),
      margin: const EdgeInsets.only(top: 12),
      color: cs.primaryContainer.withValues(alpha: 0.55),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.check_circle_outline, size: 18, color: cs.primary),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '已收回 ${r.reclaimedCount} 条，跳过 ${r.skippedCount} 条',
                    softWrap: true,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            if (r.hasFailures)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '其中失败 ${r.failedCount} 条，可稍后重试。',
                  softWrap: true,
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
                ),
              ),
            const SizedBox(height: 6),
            if (r.results.isEmpty)
              Text(
                '没有需要处理的足迹。',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              )
            else
              for (final item in r.results) _ResultRow(item: item),
            const SizedBox(height: 4),
            Text(
              '其他家人的设备刷新权限后不再可见；已为你刷新本地行程。',
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ResultRow extends StatelessWidget {
  const _ResultRow({required this.item});

  final SharingReclaimItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final Color bg;
    final Color fg;
    if (item.isReclaimed) {
      bg = cs.primaryContainer;
      fg = cs.onPrimaryContainer;
    } else if (item.isFailed) {
      bg = cs.errorContainer;
      fg = cs.onErrorContainer;
    } else {
      bg = cs.surfaceContainerHighest;
      fg = cs.onSurfaceVariant;
    }
    final title = item.title.trim().isEmpty ? (item.tripId.isEmpty ? '未命名足迹' : item.tripId) : item.title.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                if (item.reason != null && item.reason!.isNotEmpty)
                  Text(
                    item.reason!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              item.statusLabel,
              maxLines: 1,
              style: theme.textTheme.labelSmall?.copyWith(color: fg, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricRow extends StatelessWidget {
  const _MetricRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 15, color: cs.primary),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              softWrap: true,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.35),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorBox extends StatelessWidget {
  const _ErrorBox({
    super.key,
    required this.text,
    required this.retryKey,
    required this.retryLabel,
    required this.onRetry,
    this.busy = false,
  });

  final String text;
  final Key retryKey;
  final String retryLabel;
  final VoidCallback? onRetry;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(Icons.error_outline, size: 17, color: cs.onErrorContainer),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onErrorContainer,
                height: 1.35,
              ),
            ),
          ),
          const SizedBox(width: 4),
          TextButton(
            key: retryKey,
            onPressed: busy ? null : onRetry,
            style: TextButton.styleFrom(
              foregroundColor: cs.onErrorContainer,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 34),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(retryLabel),
          ),
        ],
      ),
    );
  }
}

class _InfoBanner extends StatelessWidget {
  const _InfoBanner({
    super.key,
    required this.icon,
    required this.text,
    required this.background,
    required this.foreground,
  });

  final IconData icon;
  final String text;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 17, color: foreground),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: foreground,
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PendingBanner extends StatelessWidget {
  const _PendingBanner({
    super.key,
    required this.retrying,
    required this.onRetry,
  });

  final bool retrying;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(Icons.sync_problem_outlined, size: 18, color: cs.onTertiaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '有设置待同步，联网后自动重试；其他设备将在同步后生效',
              softWrap: true,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onTertiaryContainer,
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(width: 2),
          TextButton(
            key: const ValueKey('sharing-retry-sync'),
            onPressed: retrying
                ? null
                : () {
                    unawaited(onRetry());
                  },
            style: TextButton.styleFrom(
              foregroundColor: cs.onTertiaryContainer,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 34),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(retrying ? '同步中…' : '立即重试'),
          ),
        ],
      ),
    );
  }
}
