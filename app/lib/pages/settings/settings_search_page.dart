// v2.0 P3-1：「全部设置」扁平化搜索页。
//
// 设计目标：不改动「我的」一级页的 3 区块结构（保留 profile-slim 约定），
// 通过独立的二级搜索页把所有设置入口拉平成一页，输入即筛，点一下直达对应二级页。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'ai_assistant_settings_page.dart';
import 'appearance_home_settings_page.dart';
import 'backup_export_page.dart';
import 'connection_and_account_page.dart';
import 'feedback_page.dart';
import 'health_center_page.dart';
import 'privacy_sharing_settings_page.dart';
import 'reminder_autorecord_settings_page.dart';
import 'settings_ui.dart';
import 'sources_management_page.dart';
import 'version_sync_diagnostics_page.dart';
import '../../pages/anniversary_page.dart';
import '../../pages/life_planner/bill_import_page.dart';
import '../../pages/life_planner/course_materials_page.dart';
import '../../pages/life_planner/handover_notes_page.dart';
import '../../pages/life_planner/mistake_book_page.dart';
import '../../pages/life_planner/student_schedule_page.dart';
import '../../pages/life_planner/work_reminders_page.dart';
import '../../pages/life_planner/budget_period_page.dart';
import '../../pages/life_planner/campus_cards_page.dart';
import '../../pages/life_planner/gifts_page.dart';
import '../../pages/life_planner/insurance_policies_page.dart';
import '../../pages/life_planner/life_planner_page.dart';
import '../../pages/life_planner/loans_page.dart';
import '../../pages/life_planner/rental_contracts_page.dart';
import '../../pages/life_planner/savings_goals_page.dart';
import '../../pages/life_planner/social_insurance_page.dart';
import '../../pages/life_planner/subscriptions_page.dart';
import '../../pages/life_planner/trip_import_page.dart';
import '../../pages/life_planner/vehicles_page.dart';
import '../../pages/personal_extras_page.dart';
import '../../pages/schedule_page.dart';
import '../../pages/txn_rules_page.dart';
import '../../pages/admin_console_page.dart';
import '../../pages/admin/admin_elevation_page.dart';
import '../../pages/admin/admin_weekly_report_page.dart';
import '../../pages/persona_settings_page.dart';
import 'family_feedback_inbox_page.dart';

class SettingsSearchEntry {
  const SettingsSearchEntry({
    required this.group,
    required this.icon,
    required this.title,
    required this.summary,
    required this.keywords,
    required this.builder,
  });

  final String group;
  final IconData icon;
  final String title;
  final String summary;
  final String keywords;
  final WidgetBuilder builder;

  bool matches(String q) {
    final query = q.trim().toLowerCase();
    if (query.isEmpty) return true;
    return title.toLowerCase().contains(query) ||
        summary.toLowerCase().contains(query) ||
        group.toLowerCase().contains(query) ||
        keywords.toLowerCase().contains(query);
  }
}

/// 全部设置索引（供搜索页与后续「功能地图」复用）。
List<SettingsSearchEntry> buildSettingsSearchEntries(
  AppState state, {
  void Function(Widget page)? open,
  bool includeFamilySettings = true,
}) {
  WidgetBuilder nav(Widget Function() build) => (ctx) => build();

  return <SettingsSearchEntry>[
    SettingsSearchEntry(
      group: '外观与首页',
      icon: Icons.palette_outlined,
      title: '外观与首页',
      summary: '主题配色 · 深浅模式 · 字号 · 场景模式 · 首页入口',
      keywords: '主题 配色 深色 浅色 字号 字体 场景 模式 外观 首页 偏好',
      builder: nav(() => AppearanceHomeSettingsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '外观与首页',
      icon: Icons.dashboard_customize_outlined,
      title: '首页与共享偏好',
      summary: '模块管理 · 拖拽排序 · 尺寸 S/M/L · 场景预设',
      keywords: '首页 卡片 模块 排序 隐藏 尺寸 预设 密度 首页偏好',
      builder: nav(() => AppearanceHomeSettingsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: 'AI',
      icon: Icons.auto_awesome_outlined,
      title: 'AI 助手与记忆',
      summary: 'AI 人设 · 长期记忆 · 模型与个人 Key',
      keywords: 'ai 助手 模型 记忆 人设 key 密钥 温度 上下文',
      builder: nav(() => AiAssistantSettingsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: 'AI',
      icon: Icons.psychology_outlined,
      title: 'AI 人设与记忆',
      summary: '语气、称呼、习惯与长期记忆管理',
      keywords: 'ai 人设 记忆 人格 persona',
      builder: nav(() => PersonaSettingsPage(client: state.client)),
    ),
    SettingsSearchEntry(
      group: '提醒与记账',
      icon: Icons.notifications_none_rounded,
      title: '提醒与自动记账',
      summary: '通知权限 · 支付监听 · 分类规则 · 提醒类型',
      keywords: '提醒 通知 自动记账 支付 监听 分类 规则 权限',
      builder: nav(() => ReminderAutorecordSettingsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '提醒与记账',
      icon: Icons.rule_rounded,
      title: '记账分类规则',
      summary: '自定义规则 · 关键词匹配 · 规则命中次数',
      keywords: '记账 分类 规则 商户 关键词 自动归类 txn rules',
      builder: nav(() => const TxnRulesPage()),
    ),
    if (includeFamilySettings)
      SettingsSearchEntry(
        group: '家庭与隐私',
        icon: Icons.lock_outline_rounded,
        title: '家庭共享与隐私',
        summary: '共享开关 · 历史收回 · 厨房显示',
        keywords: '隐私 共享 家庭 权限 历史 收回 厨房',
        builder: nav(() => PrivacySharingSettingsPage(state: state)),
      ),
    if (includeFamilySettings)
      SettingsSearchEntry(
        group: '家庭与隐私',
        icon: Icons.cake_outlined,
        title: '纪念日与提醒',
        summary: '生日/纪念日 · 农历支持 · 提前提醒',
        keywords: '纪念日 生日 倒数 农历 提醒 节日',
        builder: nav(() => const AnniversaryPage()),
      ),
    SettingsSearchEntry(
      group: '数据',
      icon: Icons.backup_outlined,
      title: '数据备份与导出',
      summary: '导出 JSON / 账单 CSV · 云端快照',
      keywords: '备份 导出 导入 json csv 云端 快照 数据',
      builder: nav(() => BackupExportPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '数据',
      icon: Icons.school_outlined,
      title: '成绩 / 快递 / 服药 / 心愿',
      summary: '个人扩展：GPA · 快递取件码 · 服药打卡 · 心愿单',
      keywords: '成绩 gpa 快递 包裹 服药 用药 心愿 购物 个人',
      builder: nav(() => PersonalExtrasPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.event_note_outlined,
      title: '生活规划',
      summary: '订阅 · 五险一金与个税 · 预算周期 · 账单/行程导入 · 校园卡 · 租房 · 贷款 · 保单 · 人情 · GPA',
      keywords: '生活规划 订阅 续费 五险一金 个税 预算 校园卡 租房 贷款 保单 人情 账单导入 行程导入 gpa 考试节点 储蓄',
      builder: nav(() => LifePlannerPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.subscriptions_outlined,
      title: '订阅续费',
      summary: '视频/音乐/云盘/软件会员 · 扣费与试用提醒',
      keywords: '订阅 续费 会员 自动续费 试用 subscription',
      builder: nav(() => SubscriptionsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.account_balance_outlined,
      title: '五险一金与个税',
      summary: '缴费基数/比例 · 累计预扣 · 年度汇算补退税',
      keywords: '五险一金 社保 公积金 个税 汇算 累计预扣 专项附加扣除',
      builder: nav(() => SocialInsurancePage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.pie_chart_outline_rounded,
      title: '预算周期',
      summary: '月/周/学期周期 · 分类预算 · 建议值一键采用',
      keywords: '预算 周预算 学期预算 生活费 建议 周期 budget',
      builder: nav(() => BudgetPeriodPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.receipt_long_outlined,
      title: '账单导入向导',
      summary: '微信/支付宝/银行/通用 CSV 预览、去重与导入',
      keywords: '账单导入 微信 支付宝 银行流水 csv 预览 去重',
      builder: nav(() => BillImportPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.card_giftcard_outlined,
      title: '人情往来',
      summary: '随礼/份子钱/红包 · 收送净额 · 待还礼提醒',
      keywords: '人情 随礼 份子钱 红包 还礼 往来 gift',
      builder: nav(() => GiftsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.school_outlined,
      title: '成绩与 GPA',
      summary: '目标 GPA/保研线 · 成绩粘贴导入 · 学分进度',
      keywords: '成绩 gpa 绩点 学分 保研 奖学金 导入',
      builder: nav(() => PersonalExtrasPage(state: state, initialTab: 1)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.credit_card_outlined,
      title: '校园卡包',
      summary: '饭卡/水卡/电费/借阅余额 · 低余额与到期提醒',
      keywords: '校园卡 饭卡 水卡 电费 借阅 图书馆 余额',
      builder: nav(() => CampusCardsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.event_note_outlined,
      title: '考试节点',
      summary: '报名/缴费/准考证打印/考试节点倒计时',
      keywords: '考试 节点 报名 缴费 准考证 倒计时 exam',
      builder: nav(() => SchedulePage(state: state, initialTab: 1)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.home_work_outlined,
      title: '租房合同与押金',
      summary: '合同到期提醒 · 押金已付/待退/已退',
      keywords: '租房 合同 押金 退租 房租 到期',
      builder: nav(() => RentalContractsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.request_quote_outlined,
      title: '贷款与家庭大额',
      summary: '等额本息/本金 · 月供与总利息 · 提前还款测算',
      keywords: '贷款 房贷 车贷 等额本息 等额本金 提前还款 月供',
      builder: nav(() => LoansPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.directions_car_outlined,
      title: '车辆全生命周期',
      summary: '保险/年检/ETC/保养日期与里程 · 违章',
      keywords: '车辆 保养 年检 保险 etc 违章 里程',
      builder: nav(() => VehiclesPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.shield_outlined,
      title: '保单汇总',
      summary: '家庭保单 · 年度保费合计 · 续保提醒',
      keywords: '保单 保险 续保 年保费 重疾 医疗 意外',
      builder: nav(() => InsurancePoliciesPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.savings_outlined,
      title: '储蓄目标',
      summary: '攒钱进度与里程碑 · 52 周/12 月挑战',
      keywords: '储蓄 攒钱 目标 52周 12月 挑战 saving',
      builder: nav(() => SavingsGoalsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '生活规划',
      icon: Icons.train_outlined,
      title: '行程导入',
      summary: '粘贴 12306 / 机票文本解析预览并导入足迹',
      keywords: '行程导入 12306 机票 航班 火车 短信 粘贴 行程',
      builder: nav(() => TripImportPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '系统',
      icon: Icons.dns_outlined,
      title: '服务器连接与切换',
      summary: 'Server Base URL · X-API-Key · 账号切换',
      keywords: '服务器 连接 切换 账号 url key api 同步',
      builder: nav(() => ConnectionAndAccountPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '系统',
      icon: Icons.sync_outlined,
      title: '版本与同步诊断',
      summary: '版本号 · 同步游标 · outbox 状态',
      keywords: '版本 同步 诊断 outbox 日志 更新',
      builder: nav(() => VersionSyncDiagnosticsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '系统',
      icon: Icons.monitor_heart_outlined,
      title: '系统健康与数据体检',
      summary: '服务器 · 同步 · 待发队列 · 备份 · 本地数据 · 权限 · 版本',
      keywords: '健康 体检 状态 队列 积压 备份 权限 版本 崩溃 异常 报障 体检',
      builder: nav(() => HealthCenterPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '系统',
      icon: Icons.feedback_outlined,
      title: '意见反馈与报障',
      summary: '离线预览 · 复制 · 导出反馈（默认不上传）',
      keywords: '反馈 报障 故障 建议 意见 异常 崩溃 bug 诊断',
      builder: nav(() => FeedbackPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '长辈关怀',
      icon: Icons.elderly_outlined,
      title: '长辈简洁首页',
      summary: '大字号大按钮首页 · 今天要做什么 · 家里消息 · 语音说一句',
      keywords: '长辈 老人 简洁 大字 大字号 首页 语音 说一句 简单模式 elder',
      builder: nav(() => AppearanceHomeSettingsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '长辈关怀',
      icon: Icons.contact_phone_outlined,
      title: '紧急联系人',
      summary: '首页一键拨号 · 一键联系家人 · 仅保存在本机',
      keywords: '紧急联系人 联系人 电话 打电话 一键拨号 一键联系 拨号 长辈 求助',
      builder: nav(() => AppearanceHomeSettingsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '搜索与来源',
      icon: Icons.hub_outlined,
      title: '来源管理',
      summary: '信息源 · RSS / RSSHub · SearXNG · 垂类适配器 · 授权导入',
      keywords:
          '来源管理 信息源 rss rsshub searxng 搜索来源 订阅 folo miniflux freshrss 热榜 优惠 授权导入 核验 垂类 天气 油价 汇率 快递 学术 政策 药品',
      builder: nav(() => SourcesManagementPage(state: state)),
    ),
    // v1.6 §13.3 / §13.5 / §5.4：仅管理员可见管理条目；普通成员保留家庭意见箱。
    if (state.isAdmin)
      SettingsSearchEntry(
        group: '治理与维护',
        icon: Icons.verified_user_outlined,
        title: '管理员提权与审计',
        summary: '临时提权 · 二次校验 · 审计日志与导出',
        keywords: '管理员 提权 审计 elevation audit 临时 二次校验 会话 留痕 导出 诊断 续期 撤销',
        builder: nav(() => AdminElevationPage()),
      ),
    SettingsSearchEntry(
      group: '治理与维护',
      icon: Icons.inbox_outlined,
      title: '家庭意见箱',
      summary: '故障 · 想法 · 好用 · 希望更方便 · 我的提交与审阅状态',
      keywords: '家庭意见箱 意见 反馈 故障 想法 好用 希望更方便 建议 审阅 状态 inbox feedback',
      builder: nav(() => FamilyFeedbackInboxPage(state: state)),
    ),
    if (state.isAdmin)
      SettingsSearchEntry(
        group: '治理与维护',
        icon: Icons.event_note_outlined,
        title: '每周维护报告',
        summary: '确定性统计 · AI 建议 · 人工审阅 · 导出 · 暂停自动生成',
        keywords: '每周 维护报告 周报 weekly 统计 异常 最慢 积压 容量 费用 重复反馈 审阅 ai 导出 暂停',
        builder: nav(() => AdminWeeklyReportPage()),
      ),
    if (state.isAdmin)
      SettingsSearchEntry(
        group: '治理与维护',
        icon: Icons.science_outlined,
        title: '功能实验范围',
        summary: '查看与调整新增写能力及存量功能的生效范围',
        keywords: '功能实验 实验范围 门禁 开关 运维 feature experiment write',
        builder: nav(() => AdminConsolePage(state: state, initialTabIndex: 4)),
      ),
    SettingsSearchEntry(
      group: '人群与提醒',
      icon: Icons.library_books_outlined,
      title: '课程资料库',
      summary: '课程链接/笔记/文件资料 · 按课程与类型筛选',
      keywords: '课程资料 资料库 课件 课程笔记 course material',
      builder: nav(() => CourseMaterialsPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '人群与提醒',
      icon: Icons.bookmark_add_outlined,
      title: '错题本',
      summary: '错题记录 · 原因/正解/掌握状态 · 间隔复习提醒',
      keywords: '错题 错题本 复习 掌握 mistake',
      builder: nav(() => MistakeBookPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '人群与提醒',
      icon: Icons.event_available_outlined,
      title: '考试日程与作业指令',
      summary: '合并考试/作业日程 · 一句话添加多条作业/考试',
      keywords: '考试日程 作业 复合指令 学生 schedule homework',
      builder: nav(() => StudentSchedulePage(state: state)),
    ),
    SettingsSearchEntry(
      group: '人群与提醒',
      icon: Icons.work_history_outlined,
      title: '工作与提醒',
      summary: '发薪日 · 信用卡账单/还款 · 话费水电余额 · 通勤 · 限行',
      keywords: '工作提醒 发薪日 信用卡 还款 余额预警 话费 水电 通勤 限行 轮班 忙闲',
      builder: nav(() => WorkRemindersPage(state: state)),
    ),
    SettingsSearchEntry(
      group: '人群与提醒',
      icon: Icons.assignment_outlined,
      title: '到期交接',
      summary: '到期事项交接人/材料位置/备注 · 需要留意提醒',
      keywords: '交接 到期 租房 保单 车辆 订阅 handover',
      builder: nav(() => HandoverNotesPage(state: state)),
    ),
  ];
}

class SettingsSearchPage extends StatefulWidget {
  const SettingsSearchPage({super.key, required this.state});

  final AppState state;

  @override
  State<SettingsSearchPage> createState() => _SettingsSearchPageState();
}

class _SettingsSearchPageState extends State<SettingsSearchPage> {
  final TextEditingController _ctrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _open(SettingsSearchEntry entry) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: entry.builder));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: widget.state,
      builder: (context, _) {
        final all = buildSettingsSearchEntries(widget.state);
        final hits = all.where((e) => e.matches(_query)).toList(growable: false);
        final grouped = <String, List<SettingsSearchEntry>>{};
        for (final e in hits) {
          grouped.putIfAbsent(e.group, () => <SettingsSearchEntry>[]).add(e);
        }

        return Scaffold(
          appBar: AppBar(title: const Text('全部设置')),
          body: SafeArea(
            top: false,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: TextField(
                    key: const ValueKey('settings_search_input'),
                    controller: _ctrl,
                    autofocus: false,
                    onChanged: (v) => setState(() => _query = v),
                    decoration: InputDecoration(
                      isDense: true,
                      prefixIcon: const Icon(Icons.search_rounded, size: 20),
                      hintText: '搜索设置，例如：主题 / 备份 / 提醒 / 分类规则',
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              key: const ValueKey('settings_search_clear'),
                              tooltip: '清空搜索',
                              icon: const Icon(Icons.close_rounded, size: 18),
                              onPressed: () {
                                _ctrl.clear();
                                setState(() => _query = '');
                              },
                            ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: hits.isEmpty
                      ? Center(
                          key: const ValueKey('settings_search_empty'),
                          child: Text(
                            '没有匹配的设置项',
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        )
                      : ListView(
                          key: const ValueKey('settings_search_list'),
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                          children: [
                            for (final g in grouped.entries) ...[
                              SettingsSectionLabel(g.key),
                              SettingsCard(
                                children: [
                                  for (final e in g.value)
                                    SettingsRow(
                                      key: ValueKey('settings_search_item_${e.title}'),
                                      icon: e.icon,
                                      title: e.title,
                                      summary: e.summary,
                                      onTap: () => _open(e),
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
