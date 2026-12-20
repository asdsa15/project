import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'pages/action_page.dart';
import 'pages/assets_depreciation_page.dart';
import 'pages/briefing_detail_page.dart';
import 'pages/family_page.dart';
import 'pages/profile_page.dart';
import 'pages/today_page.dart';
import 'pages/trends_page.dart';
import 'pages/weekly_report_detail_page.dart';
import 'services/app_state.dart';
import 'services/shared_text_inbox_watcher.dart';
import 'theme/tokens.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const LifeOsApp());
}

class LifeOsApp extends StatefulWidget {
  const LifeOsApp({super.key});

  @override
  State<LifeOsApp> createState() => _LifeOsAppState();
}

class _LifeOsAppState extends State<LifeOsApp> {
  final AppState _state = AppState();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  late final SharedTextInboxWatcher _shareWatcher;
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _shareWatcher = SharedTextInboxWatcher(
      consume: () => _state.consumeSharedTextToInbox(),
      onSaved: (_) => _showSharedSavedHint(),
    )..attach();
    _state.init().then((_) => _shareWatcher.consumeNow());
  }

  void _showSharedSavedHint() {
    if (!mounted) return;
    // 冷启动时首次消费可能早于首页 Scaffold 挂载：推迟到帧结束后再弹提示。
    showSharedSavedHintAfterFrame(_scaffoldKey);
  }

  @override
  void dispose() {
    _shareWatcher.detach();
    _state.dispose();
    super.dispose();
  }

  void _openDrawer() => _scaffoldKey.currentState?.openDrawer();

  ThemeData _buildTheme(Brightness brightness) {
    final seed = kSeedColorOf(_state.themeKey);
    final isDark = brightness == Brightness.dark;
    final cs = ColorScheme.fromSeed(seedColor: seed, brightness: brightness);

    return ThemeData(
      colorScheme: cs,
      useMaterial3: true,
      scaffoldBackgroundColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF4F6FA),
      appBarTheme: AppBarTheme(
        backgroundColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF4F6FA),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: cs.onSurface,
          fontSize: 20,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.3,
        ),
      ),
      cardTheme: CardThemeData(
        color: isDark ? const Color(0xFF1E293B) : Colors.white,
        elevation: 0,
        margin: const EdgeInsets.only(bottom: kGapCard),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadiusCard),
          side: BorderSide(color: kCardBorder(cs)),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: isDark ? const Color(0xFF1E293B) : Colors.white,
        elevation: 0,
        height: 66,
        indicatorColor: cs.primary.withValues(alpha: 0.14),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(kRadiusControl),
          borderSide: BorderSide(color: cs.outlineVariant),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _state,
      builder: (context, _) {
        return MaterialApp(
          title: 'LifeOS',
          debugShowCheckedModeBanner: false,
          // 中文优先：日期选择器 / 时间选择器等 Material 内置文案不再显示英文
          // （如 "Sun, Dec 20 / December 2026 / Cancel / OK"）。
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
          localizationsDelegates: const [
            // ignore: deprecated_member_use
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            // ignore: deprecated_member_use
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: _buildTheme(Brightness.light),
          darkTheme: _buildTheme(Brightness.dark),
          themeMode: _state.darkMode ? ThemeMode.dark : ThemeMode.light,
          home: Builder(
            builder: (ctx) {
              final pages = [
                TodayPage(
                  state: _state,
                  onOpenSettings: () => setState(() => _index = 3),
                  onOpenFamily: () => setState(() => _index = 2),
                  onOpenDrawer: _openDrawer,
                ),
                ActionPage(state: _state, onOpenDrawer: _openDrawer),
                FamilyPage(state: _state, onOpenDrawer: _openDrawer),
                ProfilePage(state: _state),
              ];

              final mq = MediaQuery.of(ctx);
              return MediaQuery(
                data: mq.copyWith(textScaler: TextScaler.linear(_state.fontScale)),
                child: Scaffold(
                  key: _scaffoldKey,
                  drawer: _buildDrawer(ctx),
                  body: IndexedStack(index: _index, children: pages),
                  bottomNavigationBar: NavigationBar(
                    selectedIndex: _index,
                    onDestinationSelected: (i) => setState(() => _index = i),
                    destinations: const [
                      NavigationDestination(
                        icon: Icon(Icons.wb_sunny_outlined),
                        selectedIcon: Icon(Icons.wb_sunny),
                        label: '今日',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.task_alt_outlined),
                        selectedIcon: Icon(Icons.task_alt),
                        label: '行动记账',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.home_outlined),
                        selectedIcon: Icon(Icons.home),
                        label: '家庭',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.person_outline),
                        selectedIcon: Icon(Icons.person),
                        label: '我的',
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildDrawer(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final rawName = (_state.currentMember?['name']?.toString() ?? '').trim();
    final memberName = rawName.isEmpty ? '未连接' : rawName;
    final avatarChar = memberName.isNotEmpty ? String.fromCharCode(memberName.runes.first) : '我';
    final roleLabel = _state.isAdmin ? '管理员' : '家庭成员';

    return Drawer(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(20, 52, 20, 20),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [cs.primary, cs.primary.withValues(alpha: 0.78)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  radius: 26,
                  backgroundColor: Colors.white.withValues(alpha: 0.22),
                  child: Text(avatarChar, style: const TextStyle(fontSize: 22, color: Colors.white, fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 12),
                Text('$memberName · $roleLabel', style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold)),
                const SizedBox(height: 2),
                Text('当前地区：${_state.region.label}', style: TextStyle(color: Colors.white.withValues(alpha: 0.85), fontSize: 12)),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.article_outlined),
            title: const Text('今日 AI 简报'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(context, MaterialPageRoute(builder: (_) => BriefingDetailPage(state: _state)));
            },
          ),
          ListTile(
            leading: const Icon(Icons.auto_stories_outlined),
            title: const Text('AI 周报与月度洞察'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(context, MaterialPageRoute(builder: (_) => WeeklyReportDetailPage(state: _state)));
            },
          ),
          ListTile(
            leading: const Icon(Icons.devices_other_outlined),
            title: const Text('大件资产折旧'),
            subtitle: Text('${_state.assets.length} 件大件 · 日均成本'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(context, MaterialPageRoute(builder: (_) => AssetsDepreciationPage(state: _state)));
            },
          ),
          if (_state.enableMetricsTracking)
            ListTile(
              leading: const Icon(Icons.show_chart),
              title: const Text('睡眠 × 屏幕趋势与热力图'),
              onTap: () {
                Navigator.pop(context);
                Navigator.push(context, MaterialPageRoute(builder: (_) => TrendsPage(state: _state)));
              },
            ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
            child: Text('模块开关', style: Theme.of(context).textTheme.labelMedium?.copyWith(color: Colors.grey)),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.watch_outlined),
            title: const Text('作息与屏幕监测'),
            subtitle: const Text('开启后显示卡片，支持手环/系统采集'),
            value: _state.enableMetricsTracking,
            onChanged: (v) => _state.setEnableMetricsTracking(v),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.local_offer_outlined),
            title: const Text('简报 AI 动态'),
            subtitle: const Text('关闭后简报不展示 AI 羊毛区'),
            value: _state.showAiDeals,
            onChanged: (v) => _state.setShowAiDeals(v),
          ),
          if (_state.isAdmin)
            SwitchListTile(
              secondary: const Icon(Icons.account_balance_outlined),
              title: const Text('整合家庭账单（仅管理员）'),
              subtitle: const Text('默认关闭，开启后汇总全家收支'),
              value: _state.showAdminFamilyLedger,
              onChanged: (v) => _state.setShowAdminFamilyLedger(v),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.sync),
            title: const Text('立即全量同步'),
            subtitle: Text(_state.lastSyncTime != null ? '上次：${_state.lastSyncTime}' : '尚未同步'),
            onTap: () {
              Navigator.pop(context);
              _state.syncAll();
            },
          ),
        ],
      ),
    );
  }
}
