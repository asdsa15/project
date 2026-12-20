import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'api_client.dart';
import 'location_service.dart';
import 'native_bridge.dart';
import 'outbox.dart';
import 'reminders.dart';
import '../utils/course_time.dart' as ct;
import '../utils/period.dart';
import '../utils/region.dart';
import '../utils/time_format.dart';

// RegionOption 与地区纯函数定义在 utils/region.dart；这里继续对外导出，原有 import 不受影响。
export '../utils/region.dart'
    show RegionOption, regionFromGeo, regionWeatherCity;

const List<RegionOption> kChinaRegions = [
  RegionOption(label: '北京', cityQuery: 'Beijing', province: '北京'),
  RegionOption(label: '上海', cityQuery: 'Shanghai', province: '上海'),
  RegionOption(label: '广州（广东）', cityQuery: 'Guangzhou', province: '广东'),
  RegionOption(label: '深圳（广东）', cityQuery: 'Shenzhen', province: '广东'),
  RegionOption(label: '杭州（浙江）', cityQuery: 'Hangzhou', province: '浙江'),
  RegionOption(label: '南京（江苏）', cityQuery: 'Nanjing', province: '江苏'),
  RegionOption(label: '苏州（江苏）', cityQuery: 'Suzhou', province: '江苏'),
  RegionOption(label: '成都（四川）', cityQuery: 'Chengdu', province: '四川'),
  RegionOption(label: '重庆', cityQuery: 'Chongqing', province: '重庆'),
  RegionOption(label: '武汉（湖北）', cityQuery: 'Wuhan', province: '湖北'),
  RegionOption(label: '长沙（湖南）', cityQuery: 'Changsha', province: '湖南'),
  RegionOption(label: '西安（陕西）', cityQuery: 'Xian', province: '陕西'),
  RegionOption(label: '郑州（河南）', cityQuery: 'Zhengzhou', province: '河南'),
  RegionOption(label: '济南（山东）', cityQuery: 'Jinan', province: '山东'),
  RegionOption(label: '青岛（山东）', cityQuery: 'Qingdao', province: '山东'),
  RegionOption(label: '天津', cityQuery: 'Tianjin', province: '天津'),
  RegionOption(label: '厦门（福建）', cityQuery: 'Xiamen', province: '福建'),
  RegionOption(label: '合肥（安徽）', cityQuery: 'Hefei', province: '安徽'),
  RegionOption(label: '沈阳（辽宁）', cityQuery: 'Shenyang', province: '辽宁'),
  RegionOption(label: '哈尔滨（黑龙江）', cityQuery: 'Harbin', province: '黑龙江'),
  RegionOption(label: '昆明（云南）', cityQuery: 'Kunming', province: '云南'),
  RegionOption(label: '南宁（广西）', cityQuery: 'Nanning', province: '广西'),
  RegionOption(label: '海口（海南）', cityQuery: 'Haikou', province: '海南'),
];

class AppState extends ChangeNotifier {
  static const _uuid = Uuid();

  String serverUrl = 'http://100.115.133.107:3000';
  String apiKey = '';
  RegionOption region = kChinaRegions.first;

  Map<String, dynamic>? currentMember;
  Map<String, dynamic>? briefing;
  List<Map<String, dynamic>> todos = [];
  List<Map<String, dynamic>> goals = [];
  List<Map<String, dynamic>> inbox = [];
  List<Map<String, dynamic>> transactions = [];
  List<Map<String, dynamic>> metrics = [];
  List<Map<String, dynamic>> subscriptions = [];
  List<Map<String, dynamic>> certificates = [];
  List<Map<String, dynamic>> trips = [];
  List<Map<String, dynamic>> assets = [];
  List<Map<String, dynamic>> reports = [];
  List<Map<String, dynamic>> messages = [];
  List<Map<String, dynamic>> courses = [];
  List<Map<String, dynamic>> exams = [];
  List<Map<String, dynamic>> budgets = [];
  List<Map<String, dynamic>> familyMembers = [];
  List<Map<String, dynamic>> wishlist = [];
  List<Map<String, dynamic>> events = [];
  List<Map<String, dynamic>> shopping = [];
  List<Map<String, dynamic>> chores = [];
  List<Map<String, dynamic>> grades = [];
  List<Map<String, dynamic>> medications = [];
  List<Map<String, dynamic>> packages = [];
  List<Map<String, dynamic>> pantryItems = [];
  List<Map<String, dynamic>> recipes = [];
  List<Map<String, dynamic>> mealPlans = [];
  List<Map<String, dynamic>> ingredientAliases = [];
  List<Map<String, dynamic>> recurringRules = [];
  List<Map<String, dynamic>> familyPhotos = [];
  List<Map<String, dynamic>> focusSessions = [];
  Map<String, dynamic>? latestMonthlyInsight;
  List<String> customBriefingTopics = [];
  List<String> customBriefingUrls = [];
  int briefingNewsCount = 15;
  List<Map<String, dynamic>> quickExpenseTemplates = [
    {'label': '早餐', 'category': '餐饮', 'amount': 12.0},
    {'label': '午餐/外卖', 'category': '餐饮', 'amount': 25.0},
    {'label': '咖啡/奶茶', 'category': '餐饮', 'amount': 18.0},
    {'label': '地铁/打车', 'category': '交通', 'amount': 6.0},
    {'label': '日用超市', 'category': '日用', 'amount': 35.0},
  ];
  Map<String, dynamic>? memberSettings;
  Map<String, dynamic>? adminFamilyTx;

  /// 功能开关：AI 动态/羊毛（默认开启，可在侧边栏一键关闭）
  bool showAiDeals = true;

  /// 功能开关：作息与屏幕时长监测（默认关闭，开启后首页显示并支持手环/系统时长接入）
  bool enableMetricsTracking = false;

  /// 管理员专属开关：整合家庭账单（默认关闭！）
  bool showAdminFamilyLedger = false;

  /// 主题色（默认晴空蓝 blue，告别单一绿色；支持 blue/indigo/amber/rose/slate）
  String themeKey = 'blue';

  /// 深色模式
  bool darkMode = false;

  /// 场景模式：student / standard / elder
  String sceneMode = 'student';

  /// 字体缩放（长辈模式默认 1.2）
  double fontScale = 1.0;

  /// 学期第一周周一（YYYY-MM-DD，用于计算当前周次与单双周）
  String termStartDate = '2026-09-07';

  bool isSyncing = false;
  bool isGeneratingBriefing = false;
  bool isGeneratingReport = false;
  String? lastSyncTime;
  String? lastError;

  /// 最近一次成功同步的时间（`syncAll` / `syncResource` / 写后刷新都会更新）。
  DateTime? lastSyncedAt;

  /// 各资源最近一次同步失败的原因（key 为资源名，如 `todos`）；
  /// 单个资源失败不影响其他资源与本地缓存，成功后自动移除该 key。
  Map<String, String> syncErrors = <String, String>{};

  /// 回收站列表（`loadRecycleBin()` 填充）。
  List<Map<String, dynamic>> recycleItems = <Map<String, dynamic>>[];

  /// 增量同步游标：资源名 → 已拉取到的最大 `change_seq`（持久化在 `sync_cursor_v1`）。
  Map<String, int> _syncCursor = <String, int>{};
  static const String _kSyncCursorPrefsKey = 'sync_cursor_v1';

  OutboxService? _outbox;

  /// 离线写队列（懒加载；`init()` 时绑定 SharedPreferences 并载入已持久化条目）。
  OutboxService get outbox => _outbox ??= OutboxService();

  /// 队列中待发送（pending）的写操作数量。
  int get pendingOutboxCount => outbox.pendingCount;

  /// 队列中发送失败（failed，需手动重试）的写操作数量。
  int get failedOutboxCount => outbox.failedCount;

  /// 兼容旧命名：`isSyncing` 的 getter 别名。
  bool get syncing => isSyncing;

  bool get isConfigured =>
      serverUrl.trim().isNotEmpty && apiKey.trim().isNotEmpty;
  bool get isAdmin => currentMember?['role'] == 'admin';

  LifeOsApiClient get client =>
      LifeOsApiClient(baseUrl: serverUrl, apiKey: apiKey);

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    serverUrl = prefs.getString('server_url') ?? serverUrl;
    apiKey = prefs.getString('api_key') ?? '';
    final regionLabel = prefs.getString('region_label');
    final customProv = prefs.getString('region_province');
    final customCity = prefs.getString('region_city');
    final customDist = prefs.getString('region_district') ?? '';
    final savedLat = _readPrefsDouble(prefs, 'region_lat');
    final savedLng = _readPrefsDouble(prefs, 'region_lng');
    final hasSavedGeo = _validCoord(savedLat, savedLng);
    if (customProv != null && customCity != null && regionLabel != null) {
      region = RegionOption(
        label: regionLabel,
        cityQuery: customCity,
        province: customProv,
        district: customDist,
        provinceCode: prefs.getString('region_province_code') ?? '',
        cityCode: prefs.getString('region_city_code') ?? '',
        districtCode: prefs.getString('region_district_code') ?? '',
        lat: hasSavedGeo ? savedLat : null,
        lng: hasSavedGeo ? savedLng : null,
      );
    } else if (regionLabel != null) {
      region = kChinaRegions.firstWhere(
        (r) => r.label == regionLabel,
        orElse: () => kChinaRegions.first,
      );
    }
    showAiDeals = prefs.getBool('show_ai_deals') ?? true;
    enableMetricsTracking = prefs.getBool('enable_metrics_tracking') ?? false;
    showAdminFamilyLedger = prefs.getBool('show_admin_family_ledger') ?? false;
    themeKey = prefs.getString('theme_key') ?? 'blue';
    darkMode = prefs.getBool('dark_mode') ?? false;
    sceneMode = prefs.getString('scene_mode') ?? 'student';
    fontScale = prefs.getDouble('font_scale') ?? 1.0;
    termStartDate = prefs.getString('term_start_date') ?? '2026-09-07';
    customBriefingTopics = prefs.getStringList('custom_briefing_topics') ?? [];
    customBriefingUrls = prefs.getStringList('custom_briefing_urls') ?? [];
    briefingNewsCount = prefs.getInt('briefing_news_count') ?? 15;
    final rawTpl = prefs.getString('quick_expense_templates');
    if (rawTpl != null && rawTpl.isNotEmpty) {
      try {
        quickExpenseTemplates = (jsonDecode(rawTpl) as List<dynamic>)
            .cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    lastSyncTime = prefs.getString('last_sync_time');

    final cachedId = prefs.getString('cache_member_id');
    if (cachedId != null) {
      final raw = prefs.getString('insight_$cachedId');
      if (raw != null)
        latestMonthlyInsight = jsonDecode(raw) as Map<String, dynamic>;
    }
    outbox.attach(prefs);
    _loadSyncCursor(prefs);
    _loadCache(prefs);
    notifyListeners();

    if (isConfigured) {
      // 先补发上次离线/失败留下的待发送写操作（failed 的 4xx 需用户手动重试，不自动重发）。
      try {
        if (outbox.pendingCount > 0) await flushOutbox(includeFailed: false);
      } catch (e) {
        debugPrint('启动补发离线写队列失败：$e');
      }
      await syncAll();
      // 1.4.4 及以前切换地区只改本地、没同步 weather_city：启动后静默补齐一次，让定时简报 /
      // AI 助手拿到与首页一致的地区；失败不影响使用（main 里 init 不阻塞首帧）。
      if (lastError == null) {
        final city = regionWeatherCity(region);
        if (city.isNotEmpty &&
            (memberSettings?['weather_city']?.toString() ?? '') != city) {
          // 服务端 weather_city 校正成功后，今日简报可能还是旧地区（如 Beijing）生成的：
          // 立即按当前地区重新生成一次，失败只记日志、不阻断启动。
          final synced = await _syncWeatherCity();
          if (synced) {
            try {
              await generateBriefingForCurrentRegion();
            } catch (e) {
              debugPrint('启动后按当前地区刷新简报失败：$e');
            }
          }
        }
      }
    }
  }

  void _loadCache(SharedPreferences prefs) {
    final rawBrief = prefs.getString('cache_briefing');
    if (rawBrief != null) {
      final cached = jsonDecode(rawBrief) as Map<String, dynamic>;
      final cachedRegion = cached['_client_region']?.toString();
      // 缓存简报若属于其他地区（例如上次切换地区失败/旧版本缓存），不再拿旧地区价格冒充当前地区
      if (cachedRegion == null || cachedRegion == region.label) {
        briefing = cached;
      }
    }

    todos = _decodeList(prefs.getString('cache_todos'));
    goals = _decodeList(prefs.getString('cache_goals'));
    inbox = _decodeList(prefs.getString('cache_inbox'));
    transactions = _decodeList(prefs.getString('cache_transactions'));
    metrics = _decodeList(prefs.getString('cache_metrics'));
    subscriptions = _decodeList(prefs.getString('cache_subscriptions'));
    certificates = _decodeList(prefs.getString('cache_certificates'));
    trips = _decodeList(prefs.getString('cache_trips'));
    assets = _decodeList(prefs.getString('cache_assets'));
    reports = _decodeList(prefs.getString('cache_reports'));
    messages = _decodeList(prefs.getString('cache_messages'));
    courses = _decodeList(prefs.getString('cache_courses'));
    exams = _decodeList(prefs.getString('cache_exams'));
    budgets = _decodeList(prefs.getString('cache_budgets'));
    familyMembers = _decodeList(prefs.getString('cache_family_members'));
    wishlist = _decodeList(prefs.getString('cache_wishlist'));
    events = _decodeList(prefs.getString('cache_events'));
    shopping = _decodeList(prefs.getString('cache_shopping'));
    chores = _decodeList(prefs.getString('cache_chores'));
    grades = _decodeList(prefs.getString('cache_grades'));
    medications = _decodeList(prefs.getString('cache_medications'));
    packages = _decodeList(prefs.getString('cache_packages'));
    pantryItems = _decodeList(prefs.getString('cache_pantry_items'));
    recipes = _decodeList(prefs.getString('cache_recipes'));
    mealPlans = _decodeList(prefs.getString('cache_meal_plans'));
    ingredientAliases = _decodeList(
      prefs.getString('cache_ingredient_aliases'),
    );
    recurringRules = _decodeList(prefs.getString('cache_recurring_rules'));
    familyPhotos = _decodeList(prefs.getString('cache_family_photos'));
    focusSessions = _decodeList(prefs.getString('cache_focus_sessions'));
  }

  List<Map<String, dynamic>> _decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<void> _saveCache() async {
    final prefs = await SharedPreferences.getInstance();
    if (briefing != null)
      await prefs.setString('cache_briefing', jsonEncode(briefing));
    await prefs.setString('cache_todos', jsonEncode(todos));
    await prefs.setString('cache_goals', jsonEncode(goals));
    await prefs.setString('cache_inbox', jsonEncode(inbox));
    await prefs.setString('cache_transactions', jsonEncode(transactions));
    await prefs.setString('cache_metrics', jsonEncode(metrics));
    await prefs.setString('cache_subscriptions', jsonEncode(subscriptions));
    await prefs.setString('cache_certificates', jsonEncode(certificates));
    await prefs.setString('cache_trips', jsonEncode(trips));
    await prefs.setString('cache_assets', jsonEncode(assets));
    await prefs.setString('cache_reports', jsonEncode(reports));
    await prefs.setString('cache_messages', jsonEncode(messages));
    await prefs.setString('cache_courses', jsonEncode(courses));
    await prefs.setString('cache_exams', jsonEncode(exams));
    await prefs.setString('cache_budgets', jsonEncode(budgets));
    await prefs.setString('cache_family_members', jsonEncode(familyMembers));
    await prefs.setString('cache_wishlist', jsonEncode(wishlist));
    await prefs.setString('cache_events', jsonEncode(events));
    await prefs.setString('cache_shopping', jsonEncode(shopping));
    await prefs.setString('cache_chores', jsonEncode(chores));
    await prefs.setString('cache_grades', jsonEncode(grades));
    await prefs.setString('cache_medications', jsonEncode(medications));
    await prefs.setString('cache_packages', jsonEncode(packages));
    await prefs.setString('cache_pantry_items', jsonEncode(pantryItems));
    await prefs.setString('cache_recipes', jsonEncode(recipes));
    await prefs.setString('cache_meal_plans', jsonEncode(mealPlans));
    await prefs.setString(
      'cache_ingredient_aliases',
      jsonEncode(ingredientAliases),
    );
    await prefs.setString('cache_recurring_rules', jsonEncode(recurringRules));
    await prefs.setString('cache_family_photos', jsonEncode(familyPhotos));
    await prefs.setString('cache_focus_sessions', jsonEncode(focusSessions));
    if (lastSyncTime != null)
      await prefs.setString('last_sync_time', lastSyncTime!);
    await _saveSyncCursor(prefs);
  }

  // --- 增量同步游标持久化 ---

  void _loadSyncCursor(SharedPreferences prefs) {
    final raw = prefs.getString(_kSyncCursorPrefsKey);
    if (raw == null || raw.isEmpty) {
      _syncCursor = <String, int>{};
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        _syncCursor = <String, int>{};
        return;
      }
      final restored = <String, int>{};
      decoded.forEach((k, v) {
        if (v is num && v.isFinite && v.toInt() >= 0) {
          restored[k.toString()] = v.toInt();
        }
      });
      _syncCursor = restored;
    } catch (_) {
      // 游标损坏：丢弃并回退到全量重建，不让启动崩。
      _syncCursor = <String, int>{};
    }
  }

  Future<void> _saveSyncCursor(SharedPreferences prefs) async {
    await prefs.setString(_kSyncCursorPrefsKey, jsonEncode(_syncCursor));
  }

  Future<void> saveConnection({
    required String url,
    required String key,
  }) async {
    if (url.trim() != serverUrl || key.trim() != apiKey) {
      if (isSyncing) throw StateError('正在同步，请稍后切换账号');
      final old = await SharedPreferences.getInstance();
      for (final k
          in old
              .getKeys()
              .where(
                (k) =>
                    k.startsWith('cache_') ||
                    k.startsWith('ai_last_') ||
                    k == 'last_sync_time',
              )
              .toList()) {
        await old.remove(k);
      }
      _loadCache(old);
      briefing = null;
      adminFamilyTx = null;
      lastSyncTime = null;
      lastSyncedAt = null;
      syncErrors = <String, String>{};
      recycleItems = <Map<String, dynamic>>[];
      _syncCursor = <String, int>{};
      await old.remove(_kSyncCursorPrefsKey);
      await outbox.clear();
      _regionAutoRefreshKey = null;
      await NativeBridge.setReminders([]);
      latestMonthlyInsight = null;
      memberSettings = null;
      currentMember = null;
      LifeOsApiClient.resetPages();
    }
    serverUrl = url.trim();
    apiKey = key.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('server_url', serverUrl);
    await prefs.setString('api_key', apiKey);
    notifyListeners();
  }

  Future<void> selectRegion(
    RegionOption next, {
    bool refreshBriefing = true,
  }) async {
    // 只带坐标的定位结果（例如地区选择面板里点「使用当前定位」直接回传的选项）先补全省/市/区；
    // 已含省或市字段的地区（手动选择 / 已解析过的定位）原样返回，不会重复请求。
    next = await _resolveGeoRegion(next);
    final hasGeo = _validCoord(next.lat, next.lng);
    final prevWeatherCity = regionWeatherCity(region);
    final changed =
        next.label != region.label ||
        next.province != region.province ||
        next.cityQuery != region.cityQuery ||
        next.district != region.district ||
        _coordKey(next.lat) != _coordKey(region.lat) ||
        _coordKey(next.lng) != _coordKey(region.lng);
    region = next;
    final weatherCity = regionWeatherCity(next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('region_label', next.label);
    await prefs.setString('region_province', next.province);
    await prefs.setString('region_city', next.cityQuery);
    await prefs.setString('region_district', next.district);
    await prefs.setString('region_province_code', next.provinceCode);
    await prefs.setString('region_city_code', next.cityCode);
    await prefs.setString('region_district_code', next.districtCode);
    // 定位坐标只保存在本机（不上传服务器）：有则写入，手动选地区（无坐标）则清掉旧坐标，避免串用。
    if (hasGeo) {
      await prefs.setDouble('region_lat', next.lat!);
      await prefs.setDouble('region_lng', next.lng!);
    } else {
      await prefs.remove('region_lat');
      await prefs.remove('region_lng');
    }
    if (changed) {
      // 切换地区后旧地区的简报（天气/油价/热点）不再属于当前地区，先清掉避免“换个标题继续显示旧价格”
      briefing = null;
      await prefs.remove('cache_briefing');
    }
    notifyListeners();
    // 地区变化或 weather_city 需要更新时同步服务端（内部吞掉所有失败，绝不阻断切换与简报刷新）。
    final remoteWeatherCity = memberSettings?['weather_city']?.toString() ?? '';
    if (changed ||
        weatherCity != prevWeatherCity ||
        remoteWeatherCity != weatherCity) {
      await _syncWeatherCity();
    }
    if (refreshBriefing && isConfigured) {
      await generateBriefingForCurrentRegion();
    }
  }

  /// 仅供测试注入：替换系统定位调用，便于在桌面 / CI 上验证「定位 → 逆地理编码 → 同步」
  /// 整条链路；生产环境保持为 null，走 [LocationService.requestLocation]。
  @visibleForTesting
  Future<GeoFix> Function()? debugLocationFetcher;

  /// 「使用当前定位」：运行时申请定位权限并取一次真实坐标，成功后把地区切到当前位置
  /// （selectRegion 内会先调用服务端逆地理编码补全省/市/区，如 成都（四川）/成都/四川/简阳；
  /// 未配置服务器或逆地理编码失败时，退回定位服务给的 label，同时保留 lat/lng）。
  /// 成功返回 null；失败返回给用户看的中文提示（不抛异常）。界面刷新由 [selectRegion] 里的 notifyListeners 负责。
  /// 坐标为真实经纬度：本地持久化并随天气请求发给 Open-Meteo，不写入服务器；
  /// 服务端只同步解析出的城市名（member_settings.weather_city，见 [_syncWeatherCity]）。
  Future<String?> useCurrentLocation({bool refreshBriefing = false}) async {
    final GeoFix fix;
    final fetcher = debugLocationFetcher;
    try {
      fix = fetcher != null
          ? await fetcher()
          : await const LocationService().requestLocation();
    } on LocationException catch (e) {
      return e.userMessage;
    } catch (_) {
      return '定位失败，请稍后重试';
    }
    final label = fix.label.trim().isEmpty ? '当前位置' : fix.label.trim();
    // 先用定位服务给的 label 兜底；selectRegion 里统一尝试逆地理编码，成功则替换为省市区。
    final next = regionFromGeo(
      lat: fix.latitude,
      lng: fix.longitude,
      fallbackLabel: label,
    );
    try {
      await selectRegion(next, refreshBriefing: refreshBriefing);
    } catch (_) {
      // 地区已切换并持久化；仅简报刷新失败（网络/服务端）时提示，不回滚已定位到的地区。
      return '已定位到${region.label}，但简报刷新失败，请稍后重试';
    }
    return null;
  }

  /// 把纯坐标的定位地区补全为「省 / 市 / 区」结构。
  /// - 无有效坐标、或已带省/市字段（手动选择 / 已解析过的定位）：原样返回；
  /// - 未配置服务器：不联网，直接用定位 label 兜底；
  /// - 已配置：调用 `/api/geo/reverse`，失败（非 2xx / 超时 / 网络异常 / ok=false）时回退到 label，
  ///   不阻断地区切换；成功后由 [regionFromGeo] 生成展示名、cityQuery 与省市区字段。
  Future<RegionOption> _resolveGeoRegion(RegionOption next) async {
    final hasGeo = _validCoord(next.lat, next.lng);
    final hasName =
        next.province.trim().isNotEmpty || next.cityQuery.trim().isNotEmpty;
    if (!hasGeo || hasName) return next;
    final fallbackLabel = next.label.trim().isEmpty
        ? '当前位置'
        : next.label.trim();
    RegionOption fallback() => regionFromGeo(
      lat: next.lat!,
      lng: next.lng!,
      fallbackLabel: fallbackLabel,
    );
    if (!isConfigured) return fallback();
    try {
      final res = await client.reverseGeocode(
        latitude: next.lat!,
        longitude: next.lng!,
      );
      if (res['ok'] == false) return fallback();
      return regionFromGeo(
        lat: next.lat!,
        lng: next.lng!,
        fallbackLabel: fallbackLabel,
        province: _geoString(res['province']),
        city: _geoString(res['city']),
        district: _geoString(res['district']),
        resolvedLabel: _geoString(res['label']),
      );
    } catch (e) {
      debugPrint('逆地理编码失败，回退到定位地名：$e');
      return fallback();
    }
  }

  static String _geoString(dynamic v) => v == null ? '' : v.toString();

  /// 把当前地区同步到服务端 member_settings（weather_city / weather_province /
  /// weather_district），供定时简报、AI 助手地区上下文、油价等复用；同时更新本地
  /// memberSettings 缓存。旧服务端不认识的新列会被忽略，不会报错。
  /// 返回是否同步成功（失败只打日志、绝不抛出）。
  Future<bool> _syncWeatherCity() async {
    if (!isConfigured) return false;
    final city = regionWeatherCity(region);
    if (city.isEmpty) return false;
    final payload = <String, dynamic>{
      'weather_city': city,
      'weather_province': region.province.trim(),
      'weather_district': region.district.trim(),
    };
    try {
      await client.upsertResource('member-settings', payload);
      memberSettings = {...?memberSettings, ...payload};
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('同步地区天气城市失败：$e');
      return false;
    }
  }

  static bool _validCoord(double? lat, double? lng) {
    if (lat == null || lng == null) return false;
    if (!lat.isFinite || !lng.isFinite) return false;
    return lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180;
  }

  /// 坐标比较与天气缓存 key 同样的千分之一度粒度（约 100m），避免 GPS 抖动导致每次都被当作切换地区。
  static String? _coordKey(double? v) {
    if (v == null || !v.isFinite) return null;
    return v.toStringAsFixed(3);
  }

  static double? _readPrefsDouble(SharedPreferences prefs, String key) {
    final raw = prefs.get(key);
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw);
    return null;
  }

  int _briefingSeq = 0;

  /// 简报地区自愈的防循环 key：`YYYY-MM-DD|地区label`，同一 key 只自动重新生成一次。
  String? _regionAutoRefreshKey;

  static String _dayKey(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  /// 检查 syncAll 新拿到的简报 `region_used` 是否与本地当前地区明显不一致。
  /// 服务端未返回该字段、地区为空或一致、同一「日期|地区」已经自动刷新过 → false；
  /// 需要刷新时立即记下 key 并返回 true（由 syncAll 在 finally 之后异步触发）。
  bool _claimRegionAutoRefresh(Map<String, dynamic> briefRes) {
    final b = briefing;
    if (b == null) return false;
    final raw = b['region_used'] ?? briefRes['region_used'];
    if (raw is! Map) return false;
    final used = raw.map((k, v) => MapEntry(k.toString(), v));
    if (!briefingRegionMismatch(region, used)) return false;
    // 服务端 weather_city 也还是旧值：交给 init 的「同步 weather_city → 重生成简报」
    // 统一处理，避免启动时连发两次付费的简报生成请求。
    final localCity = regionWeatherCity(region);
    final remoteCity = memberSettings?['weather_city']?.toString().trim() ?? '';
    if (localCity.isNotEmpty && remoteCity != localCity) return false;
    final key = '${_dayKey(DateTime.now())}|${region.label}';
    if (_regionAutoRefreshKey == key) return false;
    _regionAutoRefreshKey = key;
    return true;
  }

  Future<void> setShowAiDeals(bool value) async {
    showAiDeals = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('show_ai_deals', value);
    notifyListeners();
  }

  Future<void> setEnableMetricsTracking(bool value) async {
    enableMetricsTracking = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('enable_metrics_tracking', value);
    notifyListeners();
  }

  Future<void> setTheme({String? nextThemeKey, bool? nextDarkMode}) async {
    final prefs = await SharedPreferences.getInstance();
    if (nextThemeKey != null) {
      themeKey = nextThemeKey;
      await prefs.setString('theme_key', themeKey);
    }
    if (nextDarkMode != null) {
      darkMode = nextDarkMode;
      await prefs.setBool('dark_mode', darkMode);
    }
    notifyListeners();
    if (isConfigured) {
      await client.upsertResource('member-settings', {
        'theme': '$themeKey:${darkMode ? 'dark' : 'light'}',
      });
    }
  }

  Future<void> setShowAdminFamilyLedger(bool value) async {
    showAdminFamilyLedger = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('show_admin_family_ledger', value);
    if (!value) {
      adminFamilyTx = null;
    } else if (isConfigured && isAdmin) {
      adminFamilyTx = await client.getAdminFamilyTransactions();
    }
    notifyListeners();
  }

  Future<String> testConnection() async {
    final hz = await client.healthz();
    final meRes = await client.me();
    currentMember = meRes['member'] as Map<String, dynamic>?;
    notifyListeners();
    final name = currentMember?['name'] ?? '未知';
    final role = currentMember?['role'] ?? 'member';
    return '连接成功（服务 v${hz['version']}，当前成员：$name [$role]）';
  }

  // ===== 同步：按资源增量（after_seq 游标分页）+ 分页合并 + 失败隔离 =====

  /// 各资源的同步批次（与原全量同步分批一致：每批 ≤4 个请求，避免高延迟隧道拥塞）。
  static const List<List<String>> _syncBatches = [
    ['todos', 'goals', 'transactions', 'inbox'],
    ['metrics', 'subscriptions', 'certificates', 'trips'],
    ['assets', 'reports', 'messages', 'courses'],
    ['exams', 'budgets', 'wishlist', 'events'],
    ['shopping', 'chores', 'grades', 'medications'],
    ['packages', 'pantry-items', 'recipes', 'meal-plans'],
    ['ingredient-aliases', 'member-settings'],
    ['recurring-rules', 'family-photos', 'focus-sessions'],
  ];

  /// 本地列表字段映射（null 表示该资源没有本地列表，如 member-settings）。
  List<Map<String, dynamic>>? _listForResource(String resource) {
    switch (resource) {
      case 'todos':
        return todos;
      case 'goals':
        return goals;
      case 'inbox':
        return inbox;
      case 'transactions':
        return transactions;
      case 'metrics':
        return metrics;
      case 'subscriptions':
        return subscriptions;
      case 'certificates':
        return certificates;
      case 'trips':
        return trips;
      case 'assets':
        return assets;
      case 'reports':
        return reports;
      case 'messages':
        return messages;
      case 'courses':
        return courses;
      case 'exams':
        return exams;
      case 'budgets':
        return budgets;
      case 'wishlist':
        return wishlist;
      case 'events':
        return events;
      case 'shopping':
        return shopping;
      case 'chores':
        return chores;
      case 'grades':
        return grades;
      case 'medications':
        return medications;
      case 'packages':
        return packages;
      case 'pantry-items':
        return pantryItems;
      case 'recipes':
        return recipes;
      case 'meal-plans':
        return mealPlans;
      case 'ingredient-aliases':
        return ingredientAliases;
      case 'recurring-rules':
        return recurringRules;
      case 'family-photos':
        return familyPhotos;
      case 'focus-sessions':
        return focusSessions;
      default:
        return null;
    }
  }

  /// 行的本地主键：metrics 为 `owner|date`（或服务端返回的 id），member-settings 为 owner_id。
  static String _rowKeyOf(String resource, Map<String, dynamic> row) {
    if (resource == 'member-settings') {
      return (row['owner_id'] ?? row['id'] ?? 'me').toString();
    }
    if (resource == 'metrics') {
      final id = row['id']?.toString() ?? '';
      if (id.isNotEmpty) return id;
      return '${row['owner_id'] ?? ''}|${row['metric_date'] ?? ''}';
    }
    return (row['id'] ?? '').toString();
  }

  /// 把服务端单行（或 null=已删除）落到本地对应位置并通知界面。
  void _applyServerRow(String resource, String id, Map<String, dynamic>? row) {
    if (resource == 'member-settings') {
      if (row != null) memberSettings = row;
      notifyListeners();
      return;
    }
    final list = _listForResource(resource);
    if (list == null) return;
    final deleted = row == null || row['deleted_at'] != null;
    final key = row != null ? _rowKeyOf(resource, row) : id;
    final idx = list.indexWhere(
      (e) => _rowKeyOf(resource, e) == key || e['id']?.toString() == id,
    );
    if (idx >= 0) {
      if (deleted) {
        list.removeAt(idx);
      } else {
        list[idx] = Map<String, dynamic>.from(row);
      }
    } else if (!deleted) {
      list.insert(0, Map<String, dynamic>.from(row));
    }
    notifyListeners();
  }

  /// 把一页/多页增量行合并进本地列表：同主键覆盖、deleted_at 非空则移除、新行保留原有顺序追加。
  /// [replace] 为 true 时忽略本地旧行，仅用服务端返回的行重建（全量/强制同步、旧协议回退）。
  ///
  /// 无论哪种模式，outbox 里尚未送达（pending）或 4xx 失败（failed）的本地写都优先：
  /// 对应主键的服务端旧行不会覆盖本地乐观值，全量重建时这些本地行也会保留。
  List<Map<String, dynamic>> _mergeServerRows(
    String resource,
    List<Map<String, dynamic>> fetched, {
    bool replace = false,
  }) {
    final pendingUpserts = <String>{};
    final pendingDeletes = <String>{};
    for (final entry in outbox.entries) {
      if (entry.resource != resource) continue;
      if (entry.isDelete) {
        pendingDeletes.add(entry.id);
      } else {
        pendingUpserts.add(entry.id);
      }
    }
    final local = resource == 'member-settings'
        ? <Map<String, dynamic>>[if (memberSettings != null) memberSettings!]
        : (_listForResource(resource) ?? const <Map<String, dynamic>>[]);
    final merged = <String, Map<String, dynamic>>{};
    for (final row in local) {
      final key = _rowKeyOf(resource, row);
      if (replace && !pendingUpserts.contains(key)) continue;
      merged[key] = row;
    }
    for (final row in fetched) {
      final key = _rowKeyOf(resource, row);
      // 本地还有未送达的写（含 failed 待重试）：服务端当前值可能落后，不覆盖本地。
      if (pendingUpserts.contains(key) || pendingDeletes.contains(key))
        continue;
      if (row['deleted_at'] != null) {
        merged.remove(key);
      } else {
        merged[key] = row;
      }
    }
    return merged.values.toList();
  }

  /// 落库服务端 member-settings 的主题/场景/字号/学期/兴趣标签（与原 syncAll 逻辑一致）。
  Future<void> _applyRemoteMemberSettings(
    Map<String, dynamic>? settings,
  ) async {
    if (settings == null) return;
    final remoteScene = settings['scene_mode']?.toString();
    final remoteScale = (settings['font_scale'] as num?)?.toDouble();
    final remoteTerm = settings['term_start_date']?.toString();
    final remoteTags = settings['interest_tags_json']?.toString();
    final remoteTheme = settings['theme']?.toString();
    final prefs = await SharedPreferences.getInstance();
    if (remoteTheme != null && remoteTheme.contains(':')) {
      final parts = remoteTheme.split(':');
      if (parts[0].isNotEmpty) {
        themeKey = parts[0];
        await prefs.setString('theme_key', themeKey);
      }
      darkMode = parts[1] == 'dark';
      await prefs.setBool('dark_mode', darkMode);
    }
    if (remoteScene != null && remoteScene.isNotEmpty) {
      sceneMode = remoteScene;
      await prefs.setString('scene_mode', sceneMode);
    }
    if (remoteScale != null && remoteScale >= 0.85 && remoteScale <= 1.5) {
      fontScale = remoteScale;
      await prefs.setDouble('font_scale', fontScale);
    }
    if (remoteTerm != null && remoteTerm.length == 10) {
      termStartDate = remoteTerm;
      await prefs.setString('term_start_date', termStartDate);
    }
    if (remoteTags != null && remoteTags.isNotEmpty) {
      try {
        final parsed = (jsonDecode(remoteTags) as List<dynamic>)
            .map((e) => e.toString())
            .toList();
        customBriefingTopics = parsed;
        await prefs.setStringList('custom_briefing_topics', parsed);
      } catch (_) {}
    }
  }

  Future<void> _assignResourceRows(
    String resource,
    List<Map<String, dynamic>> rows,
  ) async {
    switch (resource) {
      case 'todos':
        todos = rows;
        break;
      case 'goals':
        goals = rows;
        break;
      case 'inbox':
        inbox = rows;
        break;
      case 'transactions':
        transactions = rows;
        break;
      case 'metrics':
        metrics = rows;
        break;
      case 'subscriptions':
        subscriptions = rows;
        break;
      case 'certificates':
        certificates = rows;
        break;
      case 'trips':
        trips = rows;
        break;
      case 'assets':
        assets = rows;
        break;
      case 'reports':
        reports = rows;
        break;
      case 'messages':
        messages = rows;
        break;
      case 'courses':
        courses = rows;
        break;
      case 'exams':
        exams = rows;
        break;
      case 'budgets':
        budgets = rows;
        break;
      case 'member-settings':
        memberSettings = rows.isEmpty ? null : rows.first;
        await _applyRemoteMemberSettings(memberSettings);
        break;
      case 'wishlist':
        wishlist = rows;
        break;
      case 'events':
        events = rows;
        break;
      case 'shopping':
        shopping = rows;
        break;
      case 'chores':
        chores = rows;
        break;
      case 'grades':
        grades = rows;
        break;
      case 'medications':
        medications = rows;
        break;
      case 'packages':
        packages = rows;
        break;
      case 'pantry-items':
        pantryItems = rows;
        break;
      case 'recipes':
        recipes = rows;
        break;
      case 'meal-plans':
        mealPlans = rows;
        break;
      case 'ingredient-aliases':
        ingredientAliases = rows;
        break;
      case 'recurring-rules':
        recurringRules = rows;
        break;
      case 'family-photos':
        familyPhotos = rows;
        break;
      case 'focus-sessions':
        focusSessions = rows;
        break;
      default:
        break;
    }
  }

  /// 单资源增量同步：从本地游标 `after_seq` 起按页拉取直到 `has_more=false`，
  /// 合并进本地后把游标推进到「本批最大 change_seq」（或服务端 next_seq）。
  /// 任一页失败则保留旧游标、旧列表，只在 [syncErrors] 记错，不向上抛。
  Future<void> _syncOneResource(String resource, {bool force = false}) async {
    try {
      // 没有可信游标（首次同步/游标损坏/强制全量）时服务端返回的是全量快照，应整表替换。
      final hadCursor = !force && (_syncCursor[resource] ?? 0) > 0;
      var afterSeq = hadCursor ? _syncCursor[resource]! : 0;
      final fetched = <Map<String, dynamic>>[];
      int? lastRowSeq;
      int? lastNextSeq;
      var legacy = false;
      var guard = 0;
      while (true) {
        if (++guard > 1000) {
          throw StateError('$resource 增量分页超过 1000 页');
        }
        final res = await client.listResourceAfter(
          resource,
          afterSeq,
          limit: 500,
        );
        if (res['legacy'] == true) legacy = true;
        final rawItems = res['items'];
        final page = rawItems is List
            ? rawItems
                  .whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList()
            : <Map<String, dynamic>>[];
        fetched.addAll(page);
        final rawNextSeq = res['next_seq'];
        if (rawNextSeq is num) lastNextSeq = rawNextSeq.toInt();
        for (final row in page) {
          final seq = row['change_seq'];
          if (seq is num) {
            final v = seq.toInt();
            if (lastRowSeq == null || v > lastRowSeq) lastRowSeq = v;
          }
        }
        if (res['has_more'] != true || page.isEmpty) break;
        final pageMax = lastRowSeq;
        if (pageMax == null || pageMax <= afterSeq) {
          throw StateError('$resource 增量分页未推进');
        }
        afterSeq = pageMax;
      }
      final rows = _mergeServerRows(
        resource,
        fetched,
        // 旧协议（无 change_seq 游标）回退只做合并、不整表替换：与旧版「任一资源失败则
        // 保留全部缓存」兼容（sync_test：失败同步时旧服务端其他资源返回空 rows 仍保留旧行）。
        replace: force || (!hadCursor && !legacy),
      );
      await _assignResourceRows(resource, rows);
      _syncCursor[resource] =
          lastNextSeq ?? lastRowSeq ?? (_syncCursor[resource] ?? 0);
      syncErrors.remove(resource);
    } catch (e) {
      syncErrors[resource] = e.toString();
      debugPrint('同步 $resource 失败：$e');
    }
  }

  Future<void> _syncFamilyMembers() async {
    try {
      final members = await client.listFamilyMembers();
      familyMembers = members;
      syncErrors.remove('family-members');
    } catch (e) {
      syncErrors['family-members'] = e.toString();
      debugPrint('同步成员列表失败：$e');
    }
  }

  /// 拉取所有资源。未全部成功时抛错并保留原有缓存（旧行为向后兼容）。
  Future<void> syncAll() => _syncAllImpl(force: false);

  /// 忽略本地游标、把所有资源按 after_seq=0 全量重建（游标损坏/服务端重置后修复用）。
  Future<void> syncAllForce() => _syncAllImpl(force: true);

  Future<void> _syncAllImpl({required bool force}) async {
    if (!isConfigured || isSyncing) return;
    isSyncing = true;
    lastError = null;
    syncErrors.clear();
    notifyListeners();
    var regionRefreshPending = false;
    Map<String, dynamic>? briefRes;

    try {
      // 先把离线队列里 pending 的写操作补发掉（failed 的 4xx 记录不自动重试）。
      try {
        if (outbox.pendingCount > 0) await flushOutbox(includeFailed: false);
      } catch (e) {
        debugPrint('同步前补发离线写队列失败：$e');
      }

      final meRes = await client.me();
      currentMember = meRes['member'] as Map<String, dynamic>?;

      final cachePrefs = await SharedPreferences.getInstance();
      if (currentMember?['id'] != null)
        await cachePrefs.setString(
          'cache_member_id',
          currentMember!['id'].toString(),
        );
      final insight = cachePrefs.getString("insight_${currentMember?['id']}");
      latestMonthlyInsight = insight == null
          ? null
          : jsonDecode(insight) as Map<String, dynamic>;

      // 简报单独 try：失败只记 lastError，不影响各资源同步与缓存保存。
      try {
        briefRes = await client.getTodayBriefing();
        briefing = briefRes['briefing'] as Map<String, dynamic>?;
      } catch (e) {
        lastError = '同步未完成：$e';
        debugPrint('同步今日简报失败：$e');
      }

      // 资源：按批小并发（每批 ≤4 个请求），单资源内部按 after_seq 分页。
      for (final batch in _syncBatches) {
        await Future.wait([
          for (final r in batch) _syncOneResource(r, force: force),
        ]);
      }
      // 成员列表仍走专用接口（富字段），失败同样隔离。
      await _syncFamilyMembers();

      if (isAdmin && showAdminFamilyLedger) {
        try {
          adminFamilyTx = await client.getAdminFamilyTransactions();
        } catch (e) {
          syncErrors['admin-family-transactions'] = e.toString();
        }
      } else {
        adminFamilyTx = null;
      }

      lastSyncTime = DateTime.now()
          .toIso8601String()
          .substring(0, 19)
          .replaceFirst('T', ' ');
      lastSyncedAt = DateTime.now();
      await _saveCache();
      if (reminderTypes(memberSettings).isNotEmpty ||
          memberSettings?['notify_prefs_json'] != null)
        await scheduleReminders();
      // 服务端简报的 region_used 与本机当前地区不一致（例如服务端 weather_city 还是旧值）：
      // 记下一次性 key，等 isSyncing 复位后在 finally 里异步重新生成，绝不在这里 await。
      if (briefRes != null)
        regionRefreshPending = _claimRegionAutoRefresh(briefRes);
    } catch (e) {
      lastError ??= '同步未完成：$e';
    } finally {
      if (syncErrors.isNotEmpty) {
        lastError ??= '部分资源同步失败：${syncErrors.keys.join('、')}';
      }
      isSyncing = false;
      notifyListeners();
      if (regionRefreshPending) {
        unawaited(
          generateBriefingForCurrentRegion().catchError((Object e) {
            debugPrint('按当前地区自动重新生成简报失败：$e');
          }),
        );
      }
    }
  }

  /// 单资源同步：只拉当前资源（写后校正 / 手动刷新用），不置全量同步的其他副作用。
  Future<void> syncResource(String resource) async {
    if (!isConfigured || isSyncing) return;
    isSyncing = true;
    lastError = null;
    notifyListeners();
    try {
      if (resource == 'family-members') {
        await _syncFamilyMembers();
      } else if (resource == 'member-settings' ||
          _listForResource(resource) != null) {
        if (resource == 'member-settings') {
          // member-settings 需要先拉到行再走 _assignResourceRows 里的落库逻辑。
          try {
            final res = await client.listResourceAfter(
              resource,
              _syncCursor[resource] ?? 0,
              limit: 500,
            );
            final rawItems = res['items'];
            final page = rawItems is List
                ? rawItems
                      .whereType<Map>()
                      .map((e) => Map<String, dynamic>.from(e))
                      .toList()
                : <Map<String, dynamic>>[];
            final rows = _mergeServerRows(resource, page);
            await _assignResourceRows(resource, rows);
            final rawNext = res['next_seq'];
            int? lastRowSeq;
            for (final row in page) {
              final seq = row['change_seq'];
              if (seq is num &&
                  (lastRowSeq == null || seq.toInt() > lastRowSeq)) {
                lastRowSeq = seq.toInt();
              }
            }
            _syncCursor[resource] =
                (rawNext is num ? rawNext.toInt() : null) ??
                lastRowSeq ??
                (_syncCursor[resource] ?? 0);
            syncErrors.remove(resource);
          } catch (e) {
            syncErrors[resource] = e.toString();
            debugPrint('同步 $resource 失败：$e');
          }
        } else {
          await _syncOneResource(resource);
        }
      }
      lastSyncedAt = DateTime.now();
      await _saveCache();
    } catch (e) {
      debugPrint('同步资源 $resource 失败：$e');
    } finally {
      if (syncErrors.isNotEmpty) {
        lastError = '部分资源同步失败：${syncErrors.keys.join('、')}';
      }
      isSyncing = false;
      notifyListeners();
    }
  }

  Future<void> _syncResourceAfterWrite(String resource) async {
    if (!isConfigured) return;
    try {
      if (resource == 'member-settings' || _listForResource(resource) != null) {
        await syncResource(resource);
      } else if (resource == 'family-members') {
        await _syncFamilyMembers();
        await _saveCache();
      }
    } catch (e) {
      debugPrint('写后刷新 $resource 失败：$e');
    }
  }

  // ===== 离线写队列（Outbox）：乐观更新 → 入队 → 发送 → 冲突/失败处理 =====

  Future<Map<String, dynamic>> _sendOutboxEntry(OutboxEntry entry) {
    if (entry.isDelete) {
      return client.deleteResource(entry.resource, entry.id);
    }
    return client.upsertResource(entry.resource, entry.payload);
  }

  /// 409 冲突：用服务端当前行覆盖本地乐观值，随后由 flush 把该条从队列移除。
  Future<void> _resolveOutboxConflict(
    OutboxEntry entry,
    ApiException error,
  ) async {
    final serverRow = await _fetchServerRow(entry.resource, entry.id);
    _applyServerRow(entry.resource, entry.id, serverRow);
    await _saveCache();
  }

  Future<Map<String, dynamic>?> _fetchServerRow(
    String resource,
    String id,
  ) async {
    if (resource == 'member-settings') {
      final rows = await client.listResource('member-settings');
      return rows.isEmpty ? null : rows.first;
    }
    final rows = await client.listResource(resource);
    for (final row in rows) {
      if (_rowKeyOf(resource, row) == id || row['id']?.toString() == id) {
        return row;
      }
    }
    return null;
  }

  /// 发送 outbox 队列。
  ///
  /// - [includeFailed] 为 true（默认，手动重试）：先把 failed 记录恢复为 pending 再全部发送；
  /// - 自动补发（init / syncAll / 写后 / 网络恢复）请传 false：4xx 的 failed 记录只有用户
  ///   手动重试才会重发，避免毒丸 payload 反复失败。
  ///
  /// 成功/幂等删除/409 已解决的条目的资源会在后台再做一次单资源增量同步。
  Future<OutboxFlushResult> flushOutbox({bool includeFailed = true}) async {
    final queue = outbox;
    if (!isConfigured) {
      return OutboxFlushResult(
        pendingRemaining: queue.pendingCount,
        failedRemaining: queue.failedCount,
      );
    }
    if (includeFailed) await queue.retryFailed();
    final before = Set<OutboxEntry>.identity()..addAll(queue.entries);
    final result = await queue.flush(
      send: _sendOutboxEntry,
      onConflict: _resolveOutboxConflict,
    );
    final removed = before
        .where((e) => !queue.entries.contains(e))
        .toList(growable: false);
    final resources = <String>{for (final e in removed) e.resource};
    for (final r in resources) {
      unawaited(_syncResourceAfterWrite(r));
    }
    return result;
  }

  void _flushOutboxInBackground() {
    unawaited(
      flushOutbox(includeFailed: false).catchError((Object e) {
        debugPrint('后台补发写队列失败：$e');
        return const OutboxFlushResult();
      }),
    );
  }

  /// 乐观 upsert：先改本地列表 + 写缓存 + 通知界面，再把写操作放入 outbox 并后台发送。
  Future<void> _optimisticUpsert(
    String resource,
    Map<String, dynamic> row, {
    bool triggerFlush = true,
  }) async {
    final id = _rowKeyOf(resource, row);
    final list = _listForResource(resource);
    if (list != null) {
      final rowId = row['id']?.toString() ?? id;
      final idx = list.indexWhere(
        (e) => _rowKeyOf(resource, e) == id || e['id']?.toString() == rowId,
      );
      if (idx >= 0) {
        list[idx] = {...list[idx], ...row};
      } else {
        list.insert(0, Map<String, dynamic>.from(row));
      }
    }
    notifyListeners();
    await _saveCache();
    await outbox.enqueueUpsert(resource, id, row);
    if (triggerFlush) _flushOutboxInBackground();
  }

  // ===== 回收站 =====

  /// 拉取回收站列表；失败只打日志并返回 false（保留已有 recycleItems）。
  Future<bool> loadRecycleBin() async {
    if (!isConfigured) return false;
    try {
      final res = await client.listRecycleBin();
      final rawItems = res['items'];
      final items = <Map<String, dynamic>>[];
      if (rawItems is List) {
        for (final raw in rawItems.whereType<Map>()) {
          final m = Map<String, dynamic>.from(raw);
          if (m['deleted_at'] == null && m['deletedAt'] != null) {
            m['deleted_at'] = m['deletedAt'];
          }
          items.add(m);
        }
      }
      recycleItems = items;
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('加载回收站失败：$e');
      return false;
    }
  }

  /// 恢复回收站条目：调用恢复接口后增量同步该资源并刷新回收站列表。
  Future<void> restoreItem(String resource, String id) async {
    await client.restoreResource(resource, id);
    await syncResource(resource);
    recycleItems.removeWhere(
      (e) => e['resource']?.toString() == resource && e['id']?.toString() == id,
    );
    notifyListeners();
    await _saveCache();
  }

  Future<void> generateBriefingForCurrentRegion() async {
    if (!isConfigured) return;
    // 每次刷新发一个递增序号：地区连续切换时，晚返回的旧请求直接丢弃，不覆盖新地区结果
    final seq = ++_briefingSeq;
    final target = region;
    isGeneratingBriefing = true;
    lastError = null;
    notifyListeners();
    try {
      final res = await client.generateBriefing(
        city: target.cityQuery,
        province: target.province,
        district: target.district.isEmpty ? null : target.district,
        includeAiDeals: showAiDeals,
        customTopics: customBriefingTopics,
        customUrls: customBriefingUrls,
        newsCount: briefingNewsCount,
        force: true,
      );
      if (seq != _briefingSeq) return;
      final nextBrief = res['briefing'] as Map<String, dynamic>?;
      if (nextBrief != null) nextBrief['_client_region'] = target.label;
      briefing = nextBrief;
      await _saveCache();
    } catch (e) {
      if (seq != _briefingSeq) return;
      lastError = e.toString();
      rethrow;
    } finally {
      if (seq == _briefingSeq) {
        isGeneratingBriefing = false;
        notifyListeners();
      }
    }
  }

  // --- 待办操作 ---
  Future<void> addTodo(
    String title, {
    bool isTopFocus = false,
    String? dueDate,
    String? courseId,
  }) async {
    final row = {
      'id': _uuid.v4(),
      'title': title.trim(),
      'source_type': 'manual',
      'is_top_focus': isTopFocus ? 1 : 0,
      'due_date': ?dueDate,
      'course_id': ?courseId,
      'is_completed': 0,
    };
    await _optimisticUpsert('todos', row);
  }

  Future<void> toggleTodo(Map<String, dynamic> todo) async {
    final next = (todo['is_completed'] == 1) ? 0 : 1;
    await _optimisticUpsert('todos', {'id': todo['id'], 'is_completed': next});
  }

  Future<void> deleteItem(String resource, String id) async {
    // 乐观移除本地列表项并持久化，删除操作入 outbox 后后台发送（失败等待重试/冲突回滚）。
    final list = _listForResource(resource);
    list?.removeWhere(
      (e) => _rowKeyOf(resource, e) == id || e['id']?.toString() == id,
    );
    notifyListeners();
    await _saveCache();
    await outbox.enqueueDelete(resource, id);
    _flushOutboxInBackground();
  }

  Future<void> addQuickExpenseTemplate({
    required String label,
    required String category,
    required double amount,
  }) async {
    quickExpenseTemplates = [
      ...quickExpenseTemplates,
      {'label': label.trim(), 'category': category.trim(), 'amount': amount},
    ];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'quick_expense_templates',
      jsonEncode(quickExpenseTemplates),
    );
    notifyListeners();
  }

  Future<void> removeQuickExpenseTemplate(int index) async {
    if (index < 0 || index >= quickExpenseTemplates.length) return;
    final copy = [...quickExpenseTemplates]..removeAt(index);
    quickExpenseTemplates = copy;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'quick_expense_templates',
      jsonEncode(quickExpenseTemplates),
    );
    notifyListeners();
  }

  // --- 目标操作 ---
  Future<void> addGoal({
    required String title,
    required String goalType,
    required double targetValue,
    String unit = '',
  }) async {
    await _optimisticUpsert('goals', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'goal_type': goalType,
      'target_value': targetValue,
      'unit': unit.trim(),
      'status': 'active',
    });
  }

  // --- 收集箱操作（支持文字、网页链接与附图） ---
  Future<void> addInbox(String content, {String? imageUrl, String? url}) async {
    final clean = content.trim();
    final extractedUrl = url?.trim().isNotEmpty == true
        ? url!.trim()
        : RegExp(r'https?://[^\s]+').firstMatch(clean)?.group(0);
    final kind = (imageUrl != null && imageUrl.isNotEmpty)
        ? 'image_ref'
        : (extractedUrl != null ? 'link' : 'text');
    await _optimisticUpsert('inbox', {
      'id': _uuid.v4(),
      'content': clean.isEmpty
          ? (imageUrl != null ? '[图片收集]' : (extractedUrl ?? ''))
          : clean,
      'source': 'manual',
      'kind': kind,
      'image_url': ?imageUrl,
      'url': ?extractedUrl,
    });
  }

  // --- 记账操作 ---
  Future<void> addTransaction({
    required double amount,
    required String type,
    required String category,
    String note = '',
    String? occurredAt,
  }) async {
    if (!amount.isFinite || amount <= 0) throw ArgumentError('金额必须大于零');
    // 金额先规范为整数分（round(amount*100)）再落库，避免 0.1+0.2 这类浮点误差。
    final cents = toCents(amount);
    if (cents <= 0) throw ArgumentError('金额必须大于零');
    DateTime occurred = DateTime.now();
    if (occurredAt != null && occurredAt.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(occurredAt.trim());
      if (parsed == null ||
          parsed.toIso8601String().substring(0, 10) != occurredAt.trim()) {
        throw ArgumentError('日期无效');
      }
      {
        // AI 给出的是自然日 YYYY-MM-DD；落在当地正午，避免时区换算后跨天
        occurred = DateTime(parsed.year, parsed.month, parsed.day, 12);
      }
    }
    await _optimisticUpsert('transactions', {
      'id': _uuid.v4(),
      'amount': fromCents(cents),
      'type': type,
      'category': category.trim(),
      'note': note.trim(),
      'source': 'manual',
      'confirm_status': 'confirmed',
      'occurred_at': occurred.toUtc().toIso8601String(),
    });
  }

  // --- 手动录入昨日作息与屏幕（兜底） ---
  Future<void> saveDailyMetric({
    required String metricDate,
    int? sleepMinutes,
    int? screenMinutes,
  }) async {
    final ownerId = currentMember?['id']?.toString() ?? '';
    await _optimisticUpsert('metrics', {
      'id': '$ownerId|$metricDate',
      'metric_date': metricDate,
      'sleep_duration_min': ?sleepMinutes,
      'screen_time_min': ?screenMinutes,
      'source': 'manual',
    });
  }

  // --- 订阅/证件/足迹快捷新增 ---
  Future<void> addSubscription({
    required String name,
    required double amount,
    required String billingCycle,
    required String nextBillingDate,
  }) async {
    await _optimisticUpsert('subscriptions', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'amount': normalizeAmount(amount),
      'billing_cycle': billingCycle,
      'next_billing_date': nextBillingDate,
    });
  }

  Future<void> addTrip({
    required String cityName,
    String province = '',
    required String startDate,
    String endDate = '',
    String notes = '',
    double? lat,
    double? lng,
  }) async {
    await _optimisticUpsert('trips', <String, dynamic>{
      'id': _uuid.v4(),
      'city_name': cityName.trim(),
      'province': province.trim(),
      'start_date': startDate,
      'notes': notes.trim(),
      if (endDate.trim().isNotEmpty) 'end_date': endDate.trim(),
      if (lat != null) 'lat': lat,
      if (lng != null) 'lng': lng,
    });
  }

  /// 编辑一条已有足迹（保留原 id，走同一套 upsert 同步）。
  Future<void> updateTrip(
    Map<String, dynamic> trip, {
    required String cityName,
    String province = '',
    required String startDate,
    String endDate = '',
    String notes = '',
    double? lat,
    double? lng,
  }) async {
    final patch = <String, dynamic>{
      'id': trip['id'].toString(),
      'city_name': cityName.trim(),
      'province': province.trim(),
      'start_date': startDate,
      'notes': notes.trim(),
      'end_date': endDate.trim().isEmpty ? null : endDate.trim(),
      if (lat != null) 'lat': lat,
      if (lng != null) 'lng': lng,
    };
    // 没有定位到坐标的旧记录：不能凭空覆盖已有经纬度，能保留就保留。
    if (lat == null && lng == null) {
      patch['lat'] = trip['lat'];
      patch['lng'] = trip['lng'];
    }
    await _optimisticUpsert('trips', patch);
  }

  Future<void> addAsset({
    required String name,
    required double purchasePrice,
    required String purchaseDate,
    int? usefulLifeMonths,
    double? salvageValue,
  }) async {
    await _optimisticUpsert('assets', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'purchase_price': purchasePrice,
      'purchase_date': purchaseDate,
      'useful_life_months': ?usefulLifeMonths,
      'salvage_value': ?salvageValue,
      'status': 'active',
    });
  }

  Future<String?> consumeSharedTextToInbox() async {
    if (!isConfigured) return null;
    final shared = await NativeBridge.consumeSharedText();
    if (shared == null || shared.trim().isEmpty) return null;
    final isLink = shared.contains('http://') || shared.contains('https://');
    await _optimisticUpsert('inbox', {
      'id': _uuid.v4(),
      'content': shared.trim(),
      'source': 'share',
      'kind': isLink ? 'link' : 'text',
    });
    return shared.trim();
  }

  Future<void> addCertificate({
    required String name,
    required String expiryDate,
    String certType = '证件/保单',
    int remindDaysBefore = 30,
  }) async {
    await _optimisticUpsert('certificates', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'cert_type': certType.trim(),
      'expiry_date': expiryDate.trim(),
      'remind_days_before': remindDaysBefore,
    });
  }

  Future<void> confirmTransaction(Map<String, dynamic> tx) async {
    await _optimisticUpsert('transactions', {
      'id': tx['id'],
      'confirm_status': 'confirmed',
    });
  }

  Future<String> captureYesterdayScreenTime() async {
    final hasPerm = await NativeBridge.hasUsagePermission();
    if (!hasPerm) {
      await NativeBridge.openUsageSettings();
      return '请先在系统设置中授予 LifeOS「使用情况访问权限」，授权后再点一次采集';
    }
    final stats = await NativeBridge.getYesterdayScreenStats();
    if (stats == null) return '未读取到昨日屏幕统计';
    final ownerId = currentMember?['id']?.toString() ?? '';
    final date = stats['metric_date'].toString();
    final mins = (stats['screen_time_min'] as num?)?.toInt() ?? 0;
    await _optimisticUpsert('metrics', {
      'id': '$ownerId|$date',
      'metric_date': date,
      'screen_time_min': mins,
      'top_apps_json': stats['top_apps_json'],
      'source': 'auto',
    });
    return '已采集 $date 屏幕时长：${(mins / 60).toStringAsFixed(1)} 小时';
  }

  Future<int> syncPendingPaymentNotifications() async {
    if (!isConfigured) return 0;
    final items = await NativeBridge.drainPendingPayments();
    // 当前活跃成员 id 的现有字段是 currentMember['id']（AppState 没有单独的 activeMemberId 字段）。
    final activeMemberId = currentMember?['id']?.toString() ?? '';
    int imported = 0;
    int failed = 0;

    // 金额优先取原生结构化字段 amount_cents（整数分）；缺失/非数值时才回退旧字段 amount（元）。
    int? amountCentsOf(Map<String, dynamic> item) {
      final rawCents = item['amount_cents'];
      if (rawCents is num && rawCents.isFinite) return rawCents.round();
      final rawAmount = item['amount'];
      if (rawAmount is num && rawAmount.isFinite) {
        return (rawAmount * 100).round();
      }
      return null;
    }

    String noteOf(Map<String, dynamic> item, {required bool isRefund}) {
      final baseNote = item['note']?.toString().trim() ?? '';
      if (!isRefund) return baseNote;
      final merchant = item['merchant']?.toString().trim() ?? '';
      // 退款本轮映射成 income + 分类「退款」，把原备注与商户信息一起带上，
      // note 前缀「退款待核对」提示用户确认（confirm_status 仍为 pending）。
      return <String>[
        '退款待核对',
        if (baseNote.isNotEmpty) baseNote,
        if (merchant.isNotEmpty && !baseNote.contains(merchant)) merchant,
      ].join(' · ');
    }

    for (final item in items) {
      final rawHash = item['dedup_hash']?.toString() ?? '';
      // 没有 dedup_hash 无法去重也无法 ack，只能留在队列并计失败。
      if (rawHash.isEmpty) {
        failed++;
        continue;
      }
      final needsReview =
          item['needs_review'] == true || item['needs_review'] == 'true';
      final cents = amountCentsOf(item);
      final rawType = item['type']?.toString() ?? '';
      final typeOk =
          rawType == 'expense' || rawType == 'income' || rawType == 'refund';
      // 防御性跳过不可导入项：needs_review、金额缺失/<=0、未知方向都绝不入账。
      // 原生端已把歧义项放进物理隔离的 review_queue_json（不会出现在 queue_json），
      // 正常数据不会走到这里；若历史/异常数据出现，直接 ack 从 queue_json 移除，
      // 避免它每次同步都被重新读出成为毒丸、阻塞后续通知入账。
      // ackPayment 只删除 queue_json 中的原始 hash 项，不会动 review_queue_json。
      if (needsReview || cents == null || cents <= 0 || !typeOk) {
        await NativeBridge.ackPayment(rawHash);
        continue;
      }
      final isRefund = rawType == 'refund';
      // 服务端 transactions.type 目前只允许 expense/income：refund 映射为 income + 分类「退款」，
      // 金额按正数计入收入；note 写「退款待核对 · 原备注 · 商户」，等待人工确认。
      final payload = <String, dynamic>{
        'id': _uuid.v4(),
        // 以整数分换算回元，避免 0.1+0.2 之类的浮点累计误差参与金额比较。
        'amount': cents / 100,
        'type': isRefund ? 'income' : rawType,
        'category': isRefund ? '退款' : (item['category'] ?? '自动记账'),
        'note': noteOf(item, isRefund: isRefund),
        'source': 'auto_notification',
        // 服务端 ux_transactions_dedup 是全局唯一索引：写入时带上活跃成员前缀做作用域隔离，
        // 不同成员收到同一笔通知（原生 hash 相同）不会互相误判为重复。
        // ackPayment 仍传原生队列键（未加前缀的 rawHash）。
        'dedup_hash': '$activeMemberId|$rawHash',
        'confirm_status': 'pending',
        'occurred_at': item['occurred_at'],
      };
      try {
        await client.upsertResource('transactions', payload);
        imported += 1;
      } catch (e) {
        if (e is! ApiException ||
            e.statusCode != 409 ||
            !e.message.contains('transactions.dedup_hash')) {
          failed++;
          continue;
        }
      }
      await NativeBridge.ackPayment(rawHash);
    }
    if (imported > 0) await syncAll();
    if (failed > 0) {
      lastError = '已导入 $imported 笔，$failed 笔仍在本机，联网后请重新导入';
      notifyListeners();
      return -1;
    }
    return imported;
  }

  Future<Map<String, dynamic>> runRulesAndSync() async {
    final res = await client.runRules();
    await syncAll();
    return res;
  }

  Future<void> generateWeeklyReport() async {
    if (!isConfigured || isGeneratingReport) return;
    isGeneratingReport = true;
    notifyListeners();
    try {
      await client.generateWeeklyReport();
      await syncAll();
    } finally {
      isGeneratingReport = false;
      notifyListeners();
    }
  }

  // --- 家庭留言板（支持附图） ---

  /// 留言排序：置顶在前，其余按 created_at 倒序（与服务端 orderBy 一致）。
  void _sortMessagesForDisplay() {
    int ts(Map<String, dynamic> m) =>
        parseServerTime(m['created_at'])?.millisecondsSinceEpoch ?? 0;
    messages.sort((a, b) {
      final ap = a['is_pinned'] == 1 ? 0 : 1;
      final bp = b['is_pinned'] == 1 ? 0 : 1;
      if (ap != bp) return ap - bp;
      return ts(b).compareTo(ts(a));
    });
  }

  Future<void> postFamilyMessage(
    String content, {
    String? imageUrl,
    bool pinned = false,
  }) async {
    final clean = content.trim();
    final id = _uuid.v4();
    final stamp = DateTime.now().toUtc().toIso8601String();
    final row = <String, dynamic>{
      'id': id,
      'content': clean.isEmpty ? '[图片]' : clean,
      'image_url': ?imageUrl,
      'is_pinned': pinned ? 1 : 0,
      'owner_id': currentMember?['id'],
      'author_name': currentMember?['name']?.toString() ?? '我',
      'created_at': stamp,
      'updated_at': stamp,
      '_local_pending': true,
    };
    // 乐观插入：先把消息显示出来，只等「这一条」的 upsert，不再等全量 syncAll。
    messages = [row, ...messages];
    _sortMessagesForDisplay();
    notifyListeners();
    await _saveCache();
    try {
      final res = await client.upsertResource('messages', {
        'id': id,
        'content': row['content'],
        'image_url': ?imageUrl,
        'is_pinned': row['is_pinned'],
      });
      final rawRow = res['row'] ?? res['message'];
      final serverRow = rawRow is Map
          ? rawRow.map((k, v) => MapEntry(k.toString(), v))
          : null;
      final idx = messages.indexWhere((m) => m['id'] == id);
      if (idx >= 0) {
        final merged = <String, dynamic>{
          ...messages[idx],
          ...?serverRow,
          if (res['id'] != null) 'id': res['id'],
          if (res['created_at'] != null) 'created_at': res['created_at'],
          if (res['updated_at'] != null) 'updated_at': res['updated_at'],
        }..remove('_local_pending');
        messages[idx] = merged;
        _sortMessagesForDisplay();
        notifyListeners();
        await _saveCache();
      }
      // 后台只拉一次 messages 校正服务端真实 created_at / author_name，不阻塞发送完成。
      unawaited(_refreshMessages());
    } catch (e) {
      // 发送失败：撤回乐观消息并落盘，再把错误抛给页面提示。
      messages = messages.where((m) => m['id'] != id).toList();
      notifyListeners();
      await _saveCache();
      rethrow;
    }
  }

  Future<void> togglePinMessage(Map<String, dynamic> msg) async {
    final id = msg['id']?.toString();
    if (id == null || id.isEmpty) return;
    final next = msg['is_pinned'] == 1 ? 0 : 1;
    final idx = messages.indexWhere((m) => m['id']?.toString() == id);
    final prev = idx >= 0 ? Map<String, dynamic>.from(messages[idx]) : null;
    // 乐观更新：先改本地置顶态与顺序，只发这一条 upsert，不触发全量同步。
    if (idx >= 0) {
      messages[idx] = {...messages[idx], 'is_pinned': next};
      _sortMessagesForDisplay();
      notifyListeners();
      await _saveCache();
    }
    try {
      await client.upsertResource('messages', {'id': id, 'is_pinned': next});
    } catch (e) {
      final cur = messages.indexWhere((m) => m['id']?.toString() == id);
      if (cur >= 0) {
        messages[cur] =
            prev ?? {...messages[cur], 'is_pinned': msg['is_pinned']};
        _sortMessagesForDisplay();
        notifyListeners();
        await _saveCache();
      }
      rethrow;
    }
  }

  int _messagesRefreshSeq = 0;

  /// 只刷新 messages 单资源（不触发全量 syncAll、不置 isSyncing）。
  /// 发出请求后本地仍在发送中的乐观消息会保留；失败只打日志，保留现有本地消息。
  Future<void> _refreshMessages() async {
    if (!isConfigured) return;
    final seq = ++_messagesRefreshSeq;
    try {
      final rows = await client.listResource('messages');
      if (seq != _messagesRefreshSeq) return;
      final serverIds = {for (final r in rows) r['id']?.toString()};
      final pending = messages
          .where(
            (m) =>
                m['_local_pending'] == true &&
                !serverIds.contains(m['id']?.toString()),
          )
          .toList();
      messages = [...rows, ...pending];
      _sortMessagesForDisplay();
      notifyListeners();
      await _saveCache();
    } catch (e) {
      debugPrint('刷新家庭留言失败：$e');
    }
  }

  // ===== v3 P1：课表 / 考试 / 月度预算 / 收件箱转化 / 订阅续费转记账 / 个人设置 =====

  /// 2026-2027 中国法定节假日静态兜底表（课表自动跳过法定假日）
  static const Set<String> kCnHolidays = {
    '2026-01-01',
    '2026-01-02',
    '2026-01-03',
    '2026-02-15',
    '2026-02-16',
    '2026-02-17',
    '2026-02-18',
    '2026-02-19',
    '2026-02-20',
    '2026-02-21',
    '2026-02-22',
    '2026-02-23',
    '2026-04-04',
    '2026-04-05',
    '2026-04-06',
    '2026-05-01',
    '2026-05-02',
    '2026-05-03',
    '2026-05-04',
    '2026-05-05',
    '2026-06-19',
    '2026-06-20',
    '2026-06-21',
    '2026-09-25',
    '2026-09-26',
    '2026-09-27',
    '2026-10-01',
    '2026-10-02',
    '2026-10-03',
    '2026-10-04',
    '2026-10-05',
    '2026-10-06',
    '2026-10-07',
    '2027-01-01',
    '2027-01-02',
    '2027-01-03',
  };

  /// 每节课参考开始/结束时间（第 1~12 节），数据源统一在 utils/course_time.dart；
  /// 保留这两个字段名供 schedule_page / today_page 直接读取。
  static const Map<int, String> kPeriodStartTimes = ct.kPeriodStartTimes;
  static const Map<int, String> kPeriodEndTimes = ct.kPeriodEndTimes;

  int get currentWeekNumber => ct.weekNumberFor(DateTime.now(), termStartDate);

  bool get isTodayHoliday => ct.isHoliday(DateTime.now(), kCnHolidays);

  /// 当前成员本人的课程列表（用于今日页下一节课提示）
  List<Map<String, dynamic>> get myCourses {
    final myId = currentMember?['id']?.toString();
    if (myId == null) return courses;
    final mine = courses
        .where((c) => c['owner_id']?.toString() == myId)
        .toList();
    return mine.isNotEmpty ? mine : courses;
  }

  /// 今日有效课程（按当前周次与单双周过滤，法定节假日返回空）
  List<Map<String, dynamic>> get todayCourses => ct.coursesForDay(
    now: DateTime.now(),
    courses: myCourses,
    termStartDate: termStartDate,
    holidays: kCnHolidays,
  );

  /// 当前正在上的课（连堂课按「起始节开始 ~ 结束节结束」判定，课间不切换）。
  Map<String, dynamic>? get nowCourseToday {
    final list = todayCourses;
    if (list.isEmpty) return null;
    return ct.ongoingCourseAt(list, ct.minuteOfDay(DateTime.now()));
  }

  /// 今日下一节课（正在上课时返回当前这门，直到结束节结束时刻才切换；
  /// 缺作息表时返回节次信息而不虚构 08:00）。
  Map<String, dynamic>? get nextCourseToday {
    final list = todayCourses;
    if (list.isEmpty) return null;
    return ct.nextCourseAt(list, ct.minuteOfDay(DateTime.now()));
  }

  Future<void> addCourse({
    required String name,
    String teacher = '',
    String location = '',
    required int weekday,
    required int startPeriod,
    required int endPeriod,
    int startWeek = 1,
    int endWeek = 18,
    String parity = 'all',
    String color = '#1E6F5C',
  }) async {
    await _optimisticUpsert('courses', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'teacher': teacher.trim(),
      'location': location.trim(),
      'weekday': weekday,
      'start_period': startPeriod,
      'end_period': endPeriod,
      'start_week': startWeek,
      'end_week': endWeek,
      'parity': parity,
      'color': color,
    });
  }

  Future<void> addExam({
    required String name,
    required String examDate,
    String notes = '',
  }) async {
    await _optimisticUpsert('exams', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'exam_date': examDate.trim(),
      'notes': notes.trim(),
    });
  }

  /// 未过期的考试，按日期升序
  List<Map<String, dynamic>> get upcomingExams {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final list = exams.where((e) {
      final d = DateTime.tryParse((e['exam_date'] ?? '').toString());
      return d != null && !d.isBefore(today);
    }).toList();
    list.sort(
      (a, b) => (a['exam_date'] ?? '').toString().compareTo(
        (b['exam_date'] ?? '').toString(),
      ),
    );
    return list;
  }

  /// 当前本地账期键 `YYYY-MM`（按设备本地时区，而非 UTC 字符串前缀）。
  String get currentMonthKey => monthKeyLocal(DateTime.now());

  Future<void> upsertBudget({
    required String month,
    required String category,
    required double amount,
  }) async {
    if (!amount.isFinite || amount <= 0) throw ArgumentError('预算金额必须大于零');
    final monthKey = normalizeMonthKey(month);
    if (monthKey == null) throw ArgumentError('预算月份无效');
    final cents = toCents(amount);
    if (cents <= 0) throw ArgumentError('预算金额必须大于零');
    final existing = budgets
        .where(
          (b) =>
              normalizeMonthKey((b['month'] ?? '').toString()) == monthKey &&
              b['category'] == category,
        )
        .toList();
    await _optimisticUpsert('budgets', {
      'id': existing.isNotEmpty ? existing.first['id'] : _uuid.v4(),
      'month': monthKey,
      'category': category.trim(),
      'amount': fromCents(cents),
    });
  }

  /// 本月已确认支出（整数分，按分类汇总；'总预算' 键为当月总支出）。
  /// 账期按设备本地时区的 [月初 00:00, 下月初 00:00) 转 UTC 区间筛选 occurred_at。
  Map<String, int> get currentMonthExpenseCentsByCategory =>
      monthlyExpenseCentsByCategory(transactions, DateTime.now());

  /// 本月已确认支出（元，按分类汇总，含 '总预算' 键表示本月总支出）。
  /// 以整数分聚合后再转回元，避免 0.1+0.2 的浮点累积误差。
  Map<String, double> get currentMonthExpenseByCategory {
    final cents = currentMonthExpenseCentsByCategory;
    return {for (final e in cents.entries) e.key: fromCents(e.value)};
  }

  /// 收件箱条目一键转为待办并标记已处理
  Future<void> convertInboxToTodo(Map<String, dynamic> item) async {
    final content = (item['content'] ?? '').toString().trim();
    if (content.isEmpty) return;
    await _optimisticUpsert('todos', {
      'id': _uuid.v4(),
      'title': content.length > 60 ? '${content.substring(0, 60)}...' : content,
      'source_type': 'manual',
      'is_top_focus': 0,
      'is_completed': 0,
    }, triggerFlush: false);
    await _optimisticUpsert('inbox', {
      'id': item['id'],
      'processed_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  /// 收件箱条目一键转为里程碑目标并标记已处理
  Future<void> convertInboxToGoal(Map<String, dynamic> item) async {
    final content = (item['content'] ?? '').toString().trim();
    if (content.isEmpty) return;
    await _optimisticUpsert('goals', {
      'id': _uuid.v4(),
      'title': content.length > 40 ? '${content.substring(0, 40)}...' : content,
      'goal_type': 'milestone',
      'target_value': 1,
      'unit': '项',
      'status': 'active',
    }, triggerFlush: false);
    await _optimisticUpsert('inbox', {
      'id': item['id'],
      'processed_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  /// 订阅续费一键转记账，并自动顺延下次扣费日期
  Future<bool> renewSubscriptionToLedger(Map<String, dynamic> sub) async {
    final result = await client.commitAction({
      'kind': 'renew',
      'id': sub['id'],
      'date': sub['next_billing_date'],
    });
    await syncAll();
    return result['repeated'] != true;
  }

  /// 保存个人档案配置并同步到服务端（换机登录自动恢复）
  Future<bool> scheduleReminders({DateTime? now}) async {
    final plan = planReminders(
      now ?? DateTime.now(),
      reminderTypes(memberSettings),
      memberSettings?['quiet_hours'] ?? '22:00-08:00',
      {
        'todos': todos,
        'subscriptions': subscriptions,
        'certificates': certificates,
        'exams': exams,
        'medications': medicationSlots,
        'packages': packages,
        'chores': chores,
      },
      currentMember?['id'] ?? '',
      currentMember?['name'] ?? '',
    );
    return NativeBridge.setReminders(plan);
  }

  Future<bool> saveReminders(Set<String> enabled, String quiet) async {
    final config = {
      'notify_prefs_json': jsonEncode({
        for (final kind in reminderLabels.keys) kind: enabled.contains(kind),
      }),
      'quiet_hours': quiet,
    };
    await client.upsertResource('member-settings', config);
    memberSettings = {...?memberSettings, ...config};
    notifyListeners();
    if (enabled.isNotEmpty) await NativeBridge.enableReminders();
    return scheduleReminders();
  }

  Future<void> saveMemberSettings({
    String? nextSceneMode,
    double? nextFontScale,
    String? nextTermStartDate,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (nextSceneMode != null) {
      sceneMode = nextSceneMode;
      await prefs.setString('scene_mode', sceneMode);
      if (nextFontScale == null) {
        fontScale = sceneMode == 'elder' ? 1.22 : 1.0;
        await prefs.setDouble('font_scale', fontScale);
      }
    }
    if (nextFontScale != null) {
      fontScale = nextFontScale;
      await prefs.setDouble('font_scale', fontScale);
    }
    if (nextTermStartDate != null && nextTermStartDate.length == 10) {
      termStartDate = nextTermStartDate;
      await prefs.setString('term_start_date', termStartDate);
    }
    notifyListeners();

    if (isConfigured) {
      await client.upsertResource('member-settings', {
        'scene_mode': sceneMode,
        'font_scale': fontScale,
        'term_start_date': termStartDate,
        'weather_city': regionWeatherCity(region),
        'interest_tags_json': jsonEncode(customBriefingTopics),
      });
    }
  }

  /// 保存用户自定义简报抓取配置（主题 + 条数 + 自定义链接）并同步云端
  Future<void> saveCustomBriefingConfig({
    required List<String> topics,
    required List<String> urls,
    required int newsCount,
  }) async {
    customBriefingTopics = topics
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toSet()
        .toList();
    customBriefingUrls = urls
        .map((u) => u.trim())
        .where((u) => u.startsWith('http'))
        .toSet()
        .toList();
    briefingNewsCount = newsCount.clamp(6, 25);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('custom_briefing_topics', customBriefingTopics);
    await prefs.setStringList('custom_briefing_urls', customBriefingUrls);
    await prefs.setInt('briefing_news_count', briefingNewsCount);
    notifyListeners();
    if (isConfigured) {
      await client.upsertResource('member-settings', {
        'interest_tags_json': jsonEncode(customBriefingTopics),
      });
    }
  }

  /// 批量导入 AI 识图提取出的课表
  Future<int> importRecognizedCourses(List<Map<String, dynamic>> list) async {
    const palette = [
      '#1E6F5C',
      '#2E7D32',
      '#1565C0',
      '#6A1B9A',
      '#D84315',
      '#00838F',
    ];
    int count = 0;
    for (int i = 0; i < list.length; i++) {
      final c = list[i];
      final name = (c['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      await _optimisticUpsert('courses', {
        'id': _uuid.v4(),
        'name': name,
        'teacher': (c['teacher'] ?? '').toString(),
        'location': (c['location'] ?? '').toString(),
        'weekday': (c['weekday'] as num?)?.toInt() ?? 1,
        'start_period': (c['start_period'] as num?)?.toInt() ?? 1,
        'end_period': (c['end_period'] as num?)?.toInt() ?? 2,
        'start_week': (c['start_week'] as num?)?.toInt() ?? 1,
        'end_week': (c['end_week'] as num?)?.toInt() ?? 18,
        'parity': (c['parity'] ?? 'all').toString(),
        'color': palette[i % palette.length],
      }, triggerFlush: false);
      count++;
    }
    if (count > 0) _flushOutboxInBackground();
    return count;
  }

  // ===== v3 P2：心愿单 / 共享日历 / 购物清单 / 家务轮值 / 成绩 GPA =====

  Future<void> addWishlistItem({
    required String title,
    String url = '',
    String platform = '',
    double? currentPrice,
    double? targetPrice,
  }) async {
    await _optimisticUpsert('wishlist', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'url': url.trim(),
      'platform': platform.trim(),
      'current_price': ?currentPrice,
      'target_price': ?targetPrice,
      'status': 'watching',
    });
  }

  Future<void> updateWishlistPrice(
    Map<String, dynamic> item,
    double nextPrice,
  ) async {
    await _optimisticUpsert('wishlist', {
      'id': item['id'],
      'current_price': nextPrice,
      'price_history_json': jsonEncode([
        if (item['price_history_json'] != null)
          ...jsonDecode(item['price_history_json']) as List
        else if (item['current_price'] != null)
          {
            'price': item['current_price'],
            'at': item['last_checked_at'] ?? item['created_at'],
          },
        {'price': nextPrice, 'at': DateTime.now().toUtc().toIso8601String()},
      ]),
      'last_checked_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Future<bool> buyWishlistToLedger(Map<String, dynamic> item) async {
    final result = await client.commitAction({'kind': 'buy', 'id': item['id']});
    await syncAll();
    return result['repeated'] != true;
  }

  Future<void> addFamilyEvent({
    required String title,
    required String eventDate,
    bool repeatYearly = true,
    String category = '纪念日',
    String notes = '',
  }) async {
    await _optimisticUpsert('events', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'event_date': eventDate.trim(),
      'repeat_yearly': repeatYearly ? 1 : 0,
      'category': category,
      'notes': notes.trim(),
    });
  }

  Future<void> addShoppingItem(String title, {String qty = ''}) async {
    await _optimisticUpsert('shopping', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'qty': qty.trim(),
      'added_by': currentMember?['name']?.toString() ?? '家人',
      'is_done': 0,
    });
  }

  Future<void> toggleClaimShopping(Map<String, dynamic> item) async {
    final myName = "id:${currentMember!['id']}";
    final cur = (item['claimed_by'] ?? '').toString();
    await _optimisticUpsert('shopping', {
      'id': item['id'],
      'claimed_by': cur.isNotEmpty ? '' : myName,
    });
  }

  Future<void> toggleDoneShopping(Map<String, dynamic> item) async {
    await _optimisticUpsert('shopping', {
      'id': item['id'],
      'is_done': item['is_done'] == 1 ? 0 : 1,
    });
  }

  String memberDisplay(String value) {
    if (!value.startsWith('id:')) return value;
    for (final m in familyMembers) {
      if (m['id'] == value.substring(3)) return m['name'] ?? '家人';
    }
    return '原成员';
  }

  String memberReference(String value) {
    final matches = familyMembers.where((m) => m['name'] == value);
    return matches.length == 1 ? "id:${matches.single['id']}" : value;
  }

  Future<void> addChore({
    required String title,
    required List<String> rotation,
    String notes = '',
  }) async {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    final anchor =
        '${monday.year}-${monday.month.toString().padLeft(2, '0')}-${monday.day.toString().padLeft(2, '0')}';
    await _optimisticUpsert('chores', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'rotation_json': jsonEncode(rotation.map(memberReference).toList()),
      'week_anchor': anchor,
      'notes': notes.trim(),
    });
  }

  Future<void> addGrade({
    required String courseName,
    required double score,
    required double credit,
    String semester = '2026秋',
  }) async {
    await _optimisticUpsert('grades', {
      'id': _uuid.v4(),
      'course_name': courseName.trim(),
      'score': score,
      'credit': credit,
      'semester': semester.trim(),
    });
  }

  // ===== 用药提醒 / 快递包裹 / 24 节气 / 月度洞察 =====

  /// 2026-2027 二十四节气静态表（零网络依赖）
  static const List<(String, String)> kSolarTerms = [
    ('2026-12-22', '冬至'),
    ('2027-01-05', '小寒'),
    ('2027-01-20', '大寒'),
    ('2027-02-04', '立春'),
    ('2027-02-19', '雨水'),
    ('2027-03-06', '惊蛰'),
    ('2027-03-21', '春分'),
    ('2027-04-05', '清明'),
    ('2027-04-20', '谷雨'),
    ('2027-05-06', '立夏'),
    ('2027-05-21', '小满'),
    ('2027-06-06', '芒种'),
    ('2027-06-21', '夏至'),
  ];

  String get upcomingSolarTermHint {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    for (final t in kSolarTerms) {
      final dt = DateTime.tryParse(t.$1);
      if (dt != null && !dt.isBefore(today)) {
        final diff = dt.difference(today).inDays;
        return diff == 0 ? '今日节气：${t.$2}' : '距「${t.$2}」还有 $diff 天（${t.$1}）';
      }
    }
    return '';
  }

  static List<String> medicationTimes(String raw) => raw
      .split(RegExp(r'[,，、;\s]+'))
      .where((v) => v.isNotEmpty)
      .toSet()
      .toList();

  List<Map<String, dynamic>> get medicationSlots {
    final result = <Map<String, dynamic>>[];
    for (final row in medications) {
      if (row['is_active'] == 0) continue;
      Map<String, dynamic> slots = {};
      try {
        slots =
            jsonDecode(row['taken_slots_json'] ?? '{}') as Map<String, dynamic>;
      } catch (_) {}
      final times = medicationTimes(row['schedule_time'].toString());
      for (final time in times) {
        result.add({
          ...row,
          'schedule_time': time,
          '_times': times,
          '_legacy_day': row['last_taken_date'],
          'last_taken_date': slots[time] ?? row['last_taken_date'],
        });
      }
    }
    return result;
  }

  Future<void> addMedication({
    required String personName,
    required String medName,
    String dosage = '',
    required String scheduleTime,
    String notes = '',
  }) async {
    await _optimisticUpsert('medications', {
      'id': _uuid.v4(),
      'person_name': personName.trim(),
      'med_name': medName.trim(),
      'dosage': dosage.trim(),
      'schedule_time': scheduleTime.trim(),
      'notes': notes.trim(),
      'is_active': 1,
    });
  }

  Future<void> toggleMedicationTakenToday(Map<String, dynamic> med) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final already = med['last_taken_date']?.toString() == today;
    final times = med['_times'] as List<String>;
    final slots =
        jsonDecode(med['taken_slots_json'] ?? '{}') as Map<String, dynamic>;
    for (final time in times) {
      slots.putIfAbsent(time, () => med['_legacy_day'] ?? '');
    }
    slots[med['schedule_time']] = already ? '' : today;
    await _optimisticUpsert('medications', {
      'id': med['id'],
      'last_taken_date': times.every((t) => slots[t] == today) ? today : '',
      'taken_slots_json': jsonEncode(slots),
    });
  }

  Future<Map<String, dynamic>?> addPackage({
    required String title,
    String carrier = '',
    required String trackingNo,
    String notes = '',
  }) async {
    final id = _uuid.v4();
    await _optimisticUpsert('packages', {
      'id': id,
      'title': title.trim(),
      'carrier': carrier.trim(),
      'tracking_no': trackingNo.trim(),
      'status': 'in_transit',
      'notes': notes.trim(),
    }, triggerFlush: false);
    // 先确保新增行送达服务端，再触发物流查询（查询结果写回该包裹行）。
    try {
      await flushOutbox(includeFailed: false);
    } catch (e) {
      debugPrint('新增包裹后发送写队列失败：$e');
    }
    Map<String, dynamic>? tracked;
    try {
      tracked = await client.trackPackage(trackingNo.trim(), packageId: id);
    } catch (_) {}
    await syncResource('packages');
    return tracked;
  }

  Future<Map<String, dynamic>> refreshPackageTracking(
    Map<String, dynamic> pkg,
  ) async {
    final res = await client.trackPackage(
      (pkg['tracking_no'] ?? '').toString(),
      packageId: pkg['id']?.toString(),
    );
    await syncResource('packages');
    return res;
  }

  Future<void> updatePackageStatus(
    Map<String, dynamic> pkg,
    String status,
  ) async {
    await _optimisticUpsert('packages', {'id': pkg['id'], 'status': status});
  }

  Future<void> generateMonthlyInsight() async {
    if (!isConfigured || isGeneratingReport) return;
    isGeneratingReport = true;
    notifyListeners();
    try {
      final memberId = currentMember?['id'];
      final result = await client.generateMonthlyInsight();
      if (memberId != currentMember?['id']) return;
      latestMonthlyInsight = result;
      if (memberId != null) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('insight_$memberId', jsonEncode(result));
      }
    } finally {
      isGeneratingReport = false;
      notifyListeners();
    }
  }

  // ===== 1.4.9：家庭厨房（冰箱库存 / 菜谱 / 餐单 / 食材别名） =====

  /// 无 id 时自动补 uuid；返回补全后的行副本，不改调用方传入的 map。
  Map<String, dynamic> _withKitchenId(Map<String, dynamic> item) {
    final row = Map<String, dynamic>.from(item);
    if ((row['id']?.toString() ?? '').isEmpty) row['id'] = _uuid.v4();
    return row;
  }

  /// 新增 / 编辑一条冰箱库存；本地立即乐观 upsert（同 id 合并、新行插入头部）并入 outbox。
  Future<void> savePantryItem(Map<String, dynamic> item) async {
    final row = _withKitchenId(item);
    await _optimisticUpsert('pantry-items', row);
  }

  /// 新增 / 编辑一条菜谱；[ingredients_json] 应为 JSON 字符串（传 List 时自动编码兜底）。
  Future<void> saveRecipe(Map<String, dynamic> item) async {
    final row = _withKitchenId(item);
    if (row['ingredients_json'] is List) {
      row['ingredients_json'] = jsonEncode(row['ingredients_json']);
    }
    await _optimisticUpsert('recipes', row);
  }

  /// 新增 / 编辑一条餐单；本地立即乐观 upsert 并入 outbox。
  Future<void> saveMealPlan(Map<String, dynamic> item) async {
    final row = _withKitchenId(item);
    await _optimisticUpsert('meal-plans', row);
  }

  /// 新增 / 编辑一条食材别名（alias → canonical）；[id] 缺省为新 uuid。
  Future<void> saveIngredientAlias({
    required String alias,
    required String canonical,
    String? id,
  }) async {
    final row = <String, dynamic>{
      'id': (id == null || id.isEmpty) ? _uuid.v4() : id,
      'alias': alias.trim(),
      'canonical': canonical.trim(),
    };
    await _optimisticUpsert('ingredient-aliases', row);
  }

  Future<void> deletePantryItem(String id) => deleteItem('pantry-items', id);

  Future<void> deleteRecipe(String id) => deleteItem('recipes', id);

  Future<void> deleteMealPlan(String id) => deleteItem('meal-plans', id);

  Future<void> deleteIngredientAlias(String id) =>
      deleteItem('ingredient-aliases', id);

  /// 菜谱缺料分析（转发 client；失败向上抛，由页面提示）。
  Future<Map<String, dynamic>> analyzeRecipeMissing(
    String recipeId, {
    bool useAi = true,
  }) => client.analyzeRecipeMissing(recipeId, useAi: useAi);

  /// 把菜谱缺料加入购物清单；成功后刷新购物清单本地缓存，返回服务端结果。
  Future<Map<String, dynamic>> addRecipeMissingToShopping(
    String recipeId, {
    List<Map<String, dynamic>>? items,
    bool useAi = true,
  }) async {
    final res = await client.addMissingToShopping(
      recipeId,
      items: items,
      useAi: useAi,
    );
    shopping = await client.listResource('shopping');
    await _saveCache();
    notifyListeners();
    return res;
  }

  /// 库存批量入库；成功后把服务端返回的已入库行 upsert 到本地列表头部并写缓存。
  Future<Map<String, dynamic>> addPantryItemsBatch(
    List<Map<String, dynamic>> items,
  ) async {
    final res = await client.addPantryBatch(items);
    final addedRows = (res['items'] as List<dynamic>? ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((e) => (e['id']?.toString() ?? '').isNotEmpty)
        .toList();
    if (addedRows.isNotEmpty) {
      final addedIds = addedRows.map((e) => e['id'].toString()).toSet();
      pantryItems.removeWhere((e) => addedIds.contains(e['id']?.toString()));
      pantryItems.insertAll(0, addedRows);
    }
    await _saveCache();
    notifyListeners();
    return res;
  }

  // ===== 1.5.1：周期账 / 账单导入 / 家庭相册 / 专注记录 =====

  static num _numField(dynamic v, String field) {
    if (v is num) return v;
    final parsed = num.tryParse(v?.toString().trim() ?? '');
    if (parsed == null) throw FormatException('$field 不是有效数字');
    return parsed;
  }

  static int _intField(dynamic v, String field) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    final parsed = int.tryParse(v?.toString().trim() ?? '');
    if (parsed == null) throw FormatException('$field 不是有效整数');
    return parsed;
  }

  static int _activeFlag(dynamic v) {
    if (v == null) return 1;
    if (v is bool) return v ? 1 : 0;
    if (v is num) return v == 0 ? 0 : 1;
    final t = v.toString().trim().toLowerCase();
    if (t == '0' || t == 'false' || t == 'no' || t == 'off') return 0;
    return 1;
  }

  static String _dateOnly(dynamic v) {
    if (v is DateTime) {
      final m = v.month.toString().padLeft(2, '0');
      final d = v.day.toString().padLeft(2, '0');
      return '${v.year.toString().padLeft(4, '0')}-$m-$d';
    }
    return v?.toString() ?? '';
  }

  /// 新增 / 编辑周期账规则：字段类型规范化后本地乐观 upsert 并入 outbox。
  Future<void> saveRecurringRule(Map<String, dynamic> rule) async {
    final row = Map<String, dynamic>.from(rule);
    if ((row['id']?.toString() ?? '').isEmpty) row['id'] = _uuid.v4();
    row['owner_id'] = currentMember?['id'] ?? row['owner_id'];
    row['amount'] = _numField(row['amount'], 'amount');
    row['day_of_month'] = _intField(row['day_of_month'], 'day_of_month');
    row['is_active'] = _activeFlag(row['is_active']);
    row['start_date'] = _dateOnly(row['start_date']);
    if (row.containsKey('end_date')) {
      final end = row['end_date'];
      if (end == null || end.toString().trim().isEmpty) {
        row['end_date'] = null;
      } else {
        row['end_date'] = _dateOnly(end);
      }
    }
    await _optimisticUpsert('recurring-rules', row);
  }

  Future<void> deleteRecurringRule(String id) =>
      deleteItem('recurring-rules', id);

  /// 立即生成周期账；成功后刷新交易列表并返回 `{created, skipped}`。
  Future<Map<String, dynamic>> runRecurringNow() async {
    final res = await client.runRecurringNow();
    await syncResource('transactions');
    return res;
  }

  /// 导入 CSV 账单；成功后刷新交易列表并返回 `{imported, skipped, errors}`。
  Future<Map<String, dynamic>> importTransactionsCsv(String csv) async {
    final res = await client.importTransactionsCsv(csv);
    await syncResource('transactions');
    return <String, dynamic>{
      ...res,
      'imported': res['imported'] ?? 0,
      'skipped': res['skipped'] ?? 0,
      'errors': res['errors'] ?? <dynamic>[],
    };
  }

  /// 上传家庭相册照片，返回可访问的 photo_url；上传失败向上抛异常。
  Future<String> uploadFamilyPhoto(
    String base64, {
    String mime = 'image/jpeg',
  }) async {
    final res = await client.uploadPhoto(base64, mime: mime);
    final url = res['url']?.toString() ?? '';
    if (url.isEmpty) {
      throw ApiException(500, '上传失败：响应缺少 url');
    }
    return url;
  }

  /// 新增 / 编辑一张家庭相册照片（id 为空则新建）；本地乐观 upsert 并入 outbox。
  Future<void> saveFamilyPhoto({
    String? id,
    required String photoUrl,
    String? caption,
    String? takenAt,
  }) async {
    final row = <String, dynamic>{
      'id': (id == null || id.isEmpty) ? _uuid.v4() : id,
      'owner_id': currentMember?['id'],
      'photo_url': photoUrl,
      'caption': ?caption,
      if (takenAt != null && takenAt.trim().isNotEmpty) 'taken_at': takenAt,
    };
    await _optimisticUpsert('family-photos', row);
  }

  Future<void> deleteFamilyPhoto(String id) => deleteItem('family-photos', id);

  /// 保存一次已完成的专注记录；起止时间统一存 UTC ISO 字符串。
  Future<void> saveFocusSession({
    String? task,
    required DateTime startedAt,
    required DateTime endedAt,
    required int durationSec,
    String? note,
  }) async {
    final cleanTask = task?.trim() ?? '';
    final cleanNote = note?.trim() ?? '';
    final row = <String, dynamic>{
      'id': _uuid.v4(),
      'owner_id': currentMember?['id'],
      'started_at': startedAt.toUtc().toIso8601String(),
      'ended_at': endedAt.toUtc().toIso8601String(),
      'duration_sec': durationSec,
      if (cleanTask.isNotEmpty) 'task': cleanTask,
      if (cleanNote.isNotEmpty) 'note': cleanNote,
    };
    await _optimisticUpsert('focus-sessions', row);
  }

  /// 新增 / 更新一条交易（1.5.1）：更新时仅合并传入键，传 `'split_json': null` 可清空分摊
  /// （null 保留在 payload 里，服务端写 NULL）；新建（无 id）时自动补 id / source /
  /// confirm_status / occurred_at；owner_id 缺省取当前成员。
  Future<void> saveTransaction(Map<String, dynamic> tx) async {
    final row = Map<String, dynamic>.from(tx);
    final isNew = (row['id']?.toString() ?? '').isEmpty;
    if (isNew) {
      row['id'] = _uuid.v4();
      row['source'] ??= 'manual';
      row['confirm_status'] ??= 'confirmed';
      if ((row['occurred_at']?.toString().trim() ?? '').isEmpty) {
        row.remove('occurred_at');
      }
    }
    if ((row['owner_id']?.toString() ?? '').isEmpty) {
      final me = currentMember?['id']?.toString() ?? '';
      if (me.isNotEmpty) {
        row['owner_id'] = me;
      } else {
        row.remove('owner_id');
      }
    }
    final rawAmount = row['amount'];
    if (rawAmount != null) {
      final amount = _numField(rawAmount, 'amount');
      if (!amount.isFinite || amount <= 0) {
        throw ArgumentError('金额必须大于零');
      }
      row['amount'] = fromCents(toCents(amount.toDouble()));
    }
    // occurred_at：'YYYY-MM-DD' 是自然日，落在当地正午避免时区换算跨天；
    // ISO 字符串 / DateTime 统一转 UTC ISO。空串视为未传（更新时不动原值）。
    final rawOccurred = row['occurred_at'];
    if (rawOccurred == null) {
      // 新建时补当前时间；更新时未传则不动原值，显式传 null 原样透传。
      if (isNew) {
        row['occurred_at'] = DateTime.now().toUtc().toIso8601String();
      }
    } else if (rawOccurred is DateTime) {
      row['occurred_at'] = rawOccurred.toUtc().toIso8601String();
    } else {
      final rawText = rawOccurred.toString().trim();
      if (rawText.isEmpty || rawText == 'null') {
        row.remove('occurred_at');
      } else if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(rawText)) {
        final d = DateTime.tryParse(rawText);
        if (d == null || d.toIso8601String().substring(0, 10) != rawText) {
          throw ArgumentError('日期无效');
        }
        row['occurred_at'] = DateTime(
          d.year,
          d.month,
          d.day,
          12,
        ).toUtc().toIso8601String();
      } else {
        final parsed = DateTime.tryParse(rawText);
        if (parsed == null) throw ArgumentError('日期无效');
        row['occurred_at'] = parsed.toUtc().toIso8601String();
      }
    }
    await _optimisticUpsert('transactions', row);
  }
}
