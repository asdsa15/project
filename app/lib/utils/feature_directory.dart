// 功能目录（v2.3 H3）：把 `FeatureCatalog` 的稳定登记重新组织成四个面向用户的
// 分组「个人 / 家庭 / 学习与工作 / 管理」，并补齐每个功能的「用途」「适用条件」
// 「打开 / 配置」动作与搜索同义词。纯函数，无 UI 依赖，便于单测。
import 'package:flutter/material.dart';

import 'feature_catalog.dart';

/// 目录的四个分组 id（顺序即展示顺序）。
class FeatureDirectorySections {
  FeatureDirectorySections._();

  static const String personal = '个人';
  static const String family = '家庭';
  static const String studyWork = '学习与工作';
  static const String management = '管理';

  static const List<String> order = <String>[
    personal,
    family,
    studyWork,
    management,
  ];

  static IconData iconOf(String section) {
    switch (section) {
      case family:
        return Icons.home_outlined;
      case studyWork:
        return Icons.school_outlined;
      case management:
        return Icons.tune_rounded;
      case personal:
      default:
        return Icons.person_outline_rounded;
    }
  }

  static String subtitleOf(String section) {
    switch (section) {
      case family:
        return '家人共享的空间与事务';
      case studyWork:
        return '学习、排班与工作提醒';
      case management:
        return '账本、资产与系统管理';
      case personal:
      default:
        return '每天都会用到的贴身工具';
    }
  }
}

/// 稳定功能 key → 目录分组。全部 [FeatureCatalog.items] 必须落在这四组之一。
const Map<String, String> kFeatureSectionByKey = <String, String>{
  // ---------------------------------------------------------------- 个人
  'quick_expense': FeatureDirectorySections.personal,
  'quick_todo': FeatureDirectorySections.personal,
  'ask_ai': FeatureDirectorySections.personal,
  'today_briefing': FeatureDirectorySections.personal,
  'todo_goals': FeatureDirectorySections.personal,
  'wish_package': FeatureDirectorySections.personal,
  'trends_budget': FeatureDirectorySections.personal,
  'health_trends': FeatureDirectorySections.personal,
  'price_tracker': FeatureDirectorySections.personal,
  'anniversary': FeatureDirectorySections.personal,
  'ai_report': FeatureDirectorySections.personal,
  'txn_rules': FeatureDirectorySections.personal,
  'asset_depreciation': FeatureDirectorySections.personal,
  'travel_map': FeatureDirectorySections.personal,
  'focus_timer': FeatureDirectorySections.personal,
  'music_library': FeatureDirectorySections.personal,
  'reader_library': FeatureDirectorySections.personal,
  'image_extract': FeatureDirectorySections.personal,
  'calendar_subscribe': FeatureDirectorySections.personal,
  'message_center': FeatureDirectorySections.personal,
  'home_preferences': FeatureDirectorySections.personal,
  'life_plan': FeatureDirectorySections.personal,
  // ---------------------------------------------------------------- 家庭
  'family_hub': FeatureDirectorySections.family,
  'family_chat': FeatureDirectorySections.family,
  'family_album': FeatureDirectorySections.family,
  'family_space': FeatureDirectorySections.family,
  'family_kitchen': FeatureDirectorySections.family,
  'family_medication': FeatureDirectorySections.family,
  'vehicle_violations': FeatureDirectorySections.family,
  'handover_notes': FeatureDirectorySections.family,
  'handoffs': FeatureDirectorySections.family,
  'rental_contracts': FeatureDirectorySections.family,
  'loans': FeatureDirectorySections.family,
  'insurance_policies': FeatureDirectorySections.family,
  // ---------------------------------------------------------- 学习与工作
  'homework_helper': FeatureDirectorySections.studyWork,
  'schedule_all': FeatureDirectorySections.studyWork,
  'course_materials': FeatureDirectorySections.studyWork,
  'mistake_book': FeatureDirectorySections.studyWork,
  'student_schedule': FeatureDirectorySections.studyWork,
  'grade_gpa': FeatureDirectorySections.studyWork,
  'campus_cards': FeatureDirectorySections.studyWork,
  'exam_nodes': FeatureDirectorySections.studyWork,
  'work_shift': FeatureDirectorySections.studyWork,
  'work_reminders': FeatureDirectorySections.studyWork,
  // ---------------------------------------------------------------- 管理
  'reconcile': FeatureDirectorySections.management,
  'fixed_costs': FeatureDirectorySections.management,
  'week_view': FeatureDirectorySections.management,
  'subscriptions': FeatureDirectorySections.management,
  'social_insurance': FeatureDirectorySections.management,
  'budget_period': FeatureDirectorySections.management,
  'bill_import': FeatureDirectorySections.management,
  'gifts': FeatureDirectorySections.management,
  'vehicles': FeatureDirectorySections.management,
  'savings_goals': FeatureDirectorySections.management,
  'trip_import': FeatureDirectorySections.management,
  'switch_region': FeatureDirectorySections.management,
  'oil_price': FeatureDirectorySections.management,
  'weather_detail': FeatureDirectorySections.management,
  'today_timeline': FeatureDirectorySections.management,
  'add_metric': FeatureDirectorySections.management,
  'refresh_now': FeatureDirectorySections.management,
  'auto_record_guide': FeatureDirectorySections.management,
  'recycle_bin': FeatureDirectorySections.management,
  'settings': FeatureDirectorySections.management,
  'drawer_menu': FeatureDirectorySections.management,
  'feature_map': FeatureDirectorySections.management,
};

/// 稳定功能 key → 一句话用途（展示在目录每一项、首次推荐与固定常用时）。
const Map<String, String> kFeaturePurposeByKey = <String, String>{
  'travel_map': '点亮去过的城市，看看自己的足迹地图。',
  'quick_expense': '随手记一笔支出或收入。',
  'quick_todo': '马上添加一条待办，稍后再做。',
  'ask_ai': '用一句话问 AI，让它帮你出主意。',
  'today_briefing': '看今天的天气、油价与日程简报。',
  'todo_goals': '待办、目标与进度放在一处。',
  'wish_package': '记下想买的心愿和待取的快递。',
  'trends_budget': '看消费趋势与预算使用情况。',
  'switch_region': '换城市后重新匹配天气与油价。',
  'oil_price': '查看所在地区的今日油价。',
  'weather_detail': '看温度、湿度与未来几天的预报。',
  'today_timeline': '按时间顺序看今天的安排。',
  'add_metric': '手工记睡眠、步数等作息数据。',
  'refresh_now': '立刻和服务器同步一次数据。',
  'auto_record_guide': '检查自动记账的通知权限与健康状态。',
  'health_trends': '看步数、睡眠与体重的变化趋势。',
  'price_tracker': '查历史价格、设目标价，降价时提醒。',
  'anniversary': '记生日与周年，提前收到提醒。',
  'ai_report': '生成周报、月报，回看历史版本。',
  'txn_rules': '按商户或关键词自动给账单分类。',
  'asset_depreciation': '估算家电、设备的二手残值。',
  'reconcile': '把本机待核对、待确认流水与账本逐笔核对。',
  'fixed_costs': '记下每月固定要付的房租、话费等。',
  'week_view': '把一周的安排放在同一个视图里看。',
  'home_preferences': '调整首页卡片的顺序、显隐与密度。',
  'recycle_bin': '找回误删的账单、待办等内容。',
  'calendar_subscribe': '订阅日历，把外面的日程同步进来。',
  'settings': '账号、主题、字号与同步等全局设置。',
  'drawer_menu': '从侧栏快速跳到各个主要页面。',
  'feature_map': '看全部功能、适用模式与开启条件。',
  'message_center': '看公告、维护通知与重要消息。',
  'life_plan': '生活规划中心：保险、贷款等长期计划。',
  'subscriptions': '记订阅与续费日，到期前提醒。',
  'social_insurance': '按缴费基数估算五险一金与个税。',
  'budget_period': '按月、周或学期设置预算周期。',
  'bill_import': '导入微信、支付宝账单并预览校验。',
  'gifts': '记人情往来，谁送过什么一目了然。',
  'grade_gpa': '记各科成绩，自动算 GPA。',
  'campus_cards': '管饭卡、水卡等校园卡余额。',
  'exam_nodes': '记考试日期与关键节点，提前准备。',
  'rental_contracts': '记租约、租金与押金到期日。',
  'loans': '记贷款月供与大额支出计划。',
  'vehicles': '记年检、保险、保养与里程。',
  'insurance_policies': '汇总家庭保单与续保日期。',
  'savings_goals': '给每个储蓄目标记下进度。',
  'trip_import': '把行程单导入成旅行日程。',
  'homework_helper': '记作业与截止时间，不遗漏提交。',
  'schedule_all': '看全部课程表与上课时间。',
  'course_materials': '按课程存课件与复习资料。',
  'mistake_book': '收集错题，安排复习计划。',
  'student_schedule': '汇总本人考试、待交作业与课程。',
  'handoffs': '把交接班事项写清楚，下一班看得到。',
  'work_reminders': '设发薪日、信用卡还款日与通勤日提醒。',
  'work_shift': '记排班表，提前知道哪天上班。',
  'family_hub': '家务分工、家庭事务一起协作。',
  'family_kitchen': '记食材库存、菜谱与餐单。',
  'family_space': '查看家庭成员，邀请家人加入。',
  'family_album': '把家庭照片收进共享相册。',
  'family_chat': '一家人在一起聊天，记录日常。',
  'family_medication': '给家人记服药时间与用药提醒。',
  'vehicle_violations': '手工登记违章与处理状态。',
  'handover_notes': '把到期要交接的事项列成清单。',
  'focus_timer': '用番茄钟专注一段时间。',
  'music_library': '管理本机音频、喜欢与播放队列（仅存本机）。',
  'reader_library': '导入本地 TXT，自动分章、书签与记住进度。',
  'image_extract': '本机离线识别截图文字与二维码，不走云端。',
};

/// 搜索同义词：用户嘴里的说法 → 应命中的稳定功能 key。
/// 键是功能 key，值是空格分隔的别名短语；别名整词命中或用户输入包含别名都算命中。
const Map<String, String> kFeatureSearchAliases = <String, String>{
  'reconcile': '转账找不到 找不到转账 待核对 待核对转账 对账 核账 支付收件箱',
  'work_reminders':
      '还卡 还信用卡 信用卡提醒 信用卡 还款 还钱 发薪 发薪日 发工资 工资 通勤 上班 通勤提醒 限行 上班提醒',
  'work_shift': '上班 排班 排班表 上班表 轮班 值班 倒班',
  'mistake_book': '考试 复习 错题 错题本 备考 刷题',
  'course_materials': '考试 复习 资料 课件 课程资料 课程课件 讲义',
  'student_schedule': '考试 考试安排 作业 作业提醒 上课 日程',
  'exam_nodes': '考试 考试节点 备考 倒数日',
  'homework_helper': '作业 交作业 截止 作业截止',
  'schedule_all': '课表 上课 课程表 全部课表',
  'family_medication': '吃药 用药 服药 服药提醒 吃药提醒',
  'savings_goals': '存钱 攒钱 储蓄 存钱目标',
  'bill_import': '导入账单 微信账单 支付宝账单 账单导入',
  'home_preferences': '首页卡片 首页排序 隐藏卡片 首页偏好 常用工具',
  'feature_map': '有什么功能 全部功能 功能清单 功能目录',
  'week_view': '这周 本周 本周安排 一周安排',
  'fixed_costs': '固定支出 房租 月租 固定开销',
  'subscriptions': '会员 续费 自动续费 订阅',
  'refresh_now': '同步 刷新 重试 重新同步',
  'today_briefing': '简报 今日简报 今天怎么样',
  'ask_ai': 'AI 对话 人工智能 问答 助手',
  'quick_expense': '记账 记帐 支出 收入 流水',
  'quick_todo': '待办 任务 提醒',
  'travel_map': '足迹 地图 去过哪些城市 旅行地图',
  'price_tracker': '查价 比价 历史价格 降价',
  'family_chat': '聊天 家庭群 家人聊天',
  'handover_notes': '到期 交接 到期交接 清单',
  'vehicle_violations': '违章 罚单 违章查询',
  'add_metric': '作息 睡眠 录入睡眠 健康数据',
  'music_library': '音乐 听歌 歌单 音频 mp3 听书 播客',
  'reader_library': '看书 小说 书架 电子书 txt 章节 书签',
  'image_extract': '取字 截图识别 ocr 二维码 扫码 条形码 离线识字',
};

/// 需要「去配置」而不是「打开页面」的功能：它们本身就是配置动作。
const Set<String> _kConfigKeys = <String>{
  'add_metric',
  'health_trends',
  'home_preferences',
  'settings',
  'switch_region',
  'auto_record_guide',
};

/// 搜索归一化时剔除的标点/空白（普通字符串写法，避免 raw string 中无法转义引号）。
final RegExp _kNormalizeNoise = RegExp(
  '[\\s，。、,.!?！？:：;；"“”\'‘’（）()\\[\\]【】]',
);

String _normalize(String raw) =>
    raw.trim().toLowerCase().replaceAll(_kNormalizeNoise, '');

/// 功能所属的目录分组；未知 key 归入「个人」（不丢入口）。
String featureSectionOfKey(String key) =>
    kFeatureSectionByKey[key] ?? FeatureDirectorySections.personal;

String featureSectionOf(FeatureCatalogItem item) => featureSectionOfKey(item.key);

/// 用途文案；目录没有登记时回退到 catalog 关键词（绝不显示空白）。
String featurePurposeOf(FeatureCatalogItem item) =>
    kFeaturePurposeByKey[item.key] ?? '${item.label}：${item.keywords}';

/// 适用条件（直接复用功能登记里的 requirement；通用且无条件时给明确说明）。
String featureConditionText(FeatureCatalogItem item) {
  final req = item.requirement.trim();
  if (req.isNotEmpty) return req;
  if (item.isUniversal) return '所有模式可用';
  return item.rolesLabel;
}

/// 是否需要先满足条件（用于目录里高亮提示）。
bool featureNeedsSetup(FeatureCatalogItem item) =>
    item.requirement.trim().isNotEmpty;

/// 动作按钮文案：配置类 → 「配置」，配置未开 → 「去开启」，其它 → 「打开」。
String featureActionLabel(
  FeatureCatalogItem item, {
  bool kitchenEnabled = true,
  bool metricsEnabled = false,
}) {
  if (_kConfigKeys.contains(item.key)) return '配置';
  if (item.requiresKitchen && !kitchenEnabled) return '去开启';
  if (item.requiresMetrics && !metricsEnabled) return '去开启';
  return '打开';
}

/// 仅按隐私 / 显隐硬门槛过滤：厨房显示关闭时绝不出现厨房；即将上线的占位不出现在目录。
bool featureVisibleInDirectory(
  FeatureCatalogItem item, {
  required bool kitchenEnabled,
}) {
  if (item.comingSoon) return false;
  if (item.key == 'family_kitchen' && !kitchenEnabled) return false;
  if (item.requiresKitchen == true && !kitchenEnabled) return false;
  return true;
}

/// 搜索匹配：label / keywords / 分组 / 用途 / 同义词别名。不做角色过滤（找不到时
/// 反而要告诉用户「需要学生模式」），但厨房等显隐硬门槛仍然生效。
bool featureMatchesQuery(
  FeatureCatalogItem item,
  String query, {
  required bool kitchenEnabled,
}) {
  if (!featureVisibleInDirectory(item, kitchenEnabled: kitchenEnabled)) {
    return false;
  }
  final q = _normalize(query);
  if (q.isEmpty) return true;
  final haystack = _normalize(<String>[
    item.label,
    item.keywords,
    item.groupLabel,
    featureSectionOf(item),
    featurePurposeOf(item),
    kFeatureSearchAliases[item.key] ?? '',
  ].join(' '));
  if (haystack.contains(q)) return true;
  final aliases = (kFeatureSearchAliases[item.key] ?? '').split(' ');
  for (final alias in aliases) {
    final a = _normalize(alias);
    if (a.length < 2) continue;
    // 双向包含：用户输入「转账找不到怎么办」也能命中「转账找不到」。
    if (q.contains(a) || (q.length >= 2 && a.contains(q))) return true;
  }
  return false;
}

/// 目录顺序（分组顺序 → 功能登记顺序）。
List<FeatureCatalogItem> get featureDirectoryOrder {
  final out = <FeatureCatalogItem>[];
  for (final section in FeatureDirectorySections.order) {
    for (final item in FeatureCatalog.items) {
      if (featureSectionOf(item) == section) out.add(item);
    }
  }
  return out;
}

/// 某个分组下当前可见的功能。
/// - 浏览（[includeOtherRoles] == false）：只列当前角色适用的功能；
/// - 「显示全部」与搜索：列出其它角色功能，由 [featureConditionText] 标明条件。
List<FeatureCatalogItem> featureDirectoryInSection(
  String section, {
  required String role,
  required bool kitchenEnabled,
  bool includeOtherRoles = false,
}) {
  return <FeatureCatalogItem>[
    for (final item in featureDirectoryOrder)
      if (featureSectionOf(item) == section &&
          featureVisibleInDirectory(item, kitchenEnabled: kitchenEnabled) &&
          (includeOtherRoles || item.appliesTo(role)))
        item,
  ];
}

/// 搜索目录：返回命中的功能（搜索不受当前角色限制，但厨房等硬门槛仍生效）。
List<FeatureCatalogItem> searchFeatureDirectory(
  String query, {
  required bool kitchenEnabled,
}) {
  if (_normalize(query).isEmpty) return const <FeatureCatalogItem>[];
  return <FeatureCatalogItem>[
    for (final item in featureDirectoryOrder)
      if (featureMatchesQuery(item, query, kitchenEnabled: kitchenEnabled)) item,
  ];
}

/// 每个分组在「显示全部」或搜索里可展示的功能总数（含其它角色）。
int featureDirectoryTotalInSection(
  String section, {
  required bool kitchenEnabled,
}) =>
    featureDirectoryInSection(
      section,
      role: FeatureRoles.all,
      kitchenEnabled: kitchenEnabled,
      includeOtherRoles: true,
    ).length;

/// 供测试断言：四个分组必须覆盖登记表里的全部稳定 key，不重不漏。
List<String> featureDirectoryIntegrityProblems() {
  final problems = <String>[];
  final seen = <String>{};
  for (final item in FeatureCatalog.items) {
    final section = kFeatureSectionByKey[item.key];
    if (section == null) {
      problems.add('${item.key} 未分配目录分组');
    } else if (!FeatureDirectorySections.order.contains(section)) {
      problems.add('${item.key} 的分组 $section 不在四组之内');
    }
    if (!seen.add(item.key)) problems.add('${item.key} 重复登记');
    if ((kFeaturePurposeByKey[item.key] ?? '').trim().isEmpty) {
      problems.add('${item.key} 缺少用途说明');
    }
  }
  for (final key in kFeatureSectionByKey.keys) {
    if (FeatureCatalog.byKey(key) == null) {
      problems.add('$key 不在 FeatureCatalog 登记中');
    }
  }
  return problems;
}
