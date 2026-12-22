// LifeOS v2.0 · 功能目录（Feature Catalog）
//
// 方案 §4.5.7 A/B/C：为「全部功能」面板与「功能地图」共用的一份功能注册表 / 元数据：
//  - label / icon / keywords / 分组（通用 / 学生 / 工作 / 轮班 / 家庭 / 个人 / 长辈）
//  - 适用角色集合（roles，含 'all' 表示通用）
//  - 前置条件说明（requirement）与一键开启所需信息（switchScene / requiresMetrics / requiresKitchen）
//  - 入口 key（稳定英文 key，供测试与后续路由接线）
//
// 本文件不引用任何页面，只描述元数据；各页面在组装入口时按 label 取元数据即可。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 功能角色（与 AppState.sceneMode 兼容：student / work / shift / family / personal / elder）。
class FeatureRoles {
  FeatureRoles._();

  static const String all = 'all';
  static const String common = 'common';
  static const String student = 'student';
  static const String work = 'work';
  static const String shift = 'shift';
  static const String family = 'family';
  static const String personal = 'personal';
  static const String elder = 'elder';

  /// 角色筛选顺序（feature map 顶部筛选 chips）。
  static const List<String> filterOrder = <String>[
    all,
    common,
    student,
    work,
    shift,
    family,
    personal,
    elder,
  ];

  /// 角色（不含 all/common）顺序。
  static const List<String> realRoles = <String>[
    student,
    work,
    shift,
    family,
    personal,
    elder,
  ];
}

/// 功能分组（功能地图按角色分组展示）。
class FeatureGroups {
  FeatureGroups._();

  static const String common = 'common';
  static const String student = 'student';
  static const String work = 'work';
  static const String shift = 'shift';
  static const String family = 'family';
  static const String personal = 'personal';
  static const String elder = 'elder';

  static const List<String> order = <String>[
    common,
    student,
    work,
    shift,
    family,
    personal,
    elder,
  ];

  static const Map<String, String> labels = <String, String>{
    common: '通用',
    student: '学生',
    work: '工作',
    shift: '轮班',
    family: '家庭',
    personal: '个人',
    elder: '长辈',
  };

  static const Map<String, IconData> icons = <String, IconData>{
    common: Icons.apps_rounded,
    student: Icons.school_outlined,
    work: Icons.work_outline_rounded,
    shift: Icons.badge_outlined,
    family: Icons.home_outlined,
    personal: Icons.self_improvement_outlined,
    elder: Icons.elderly_outlined,
  };
}

/// 将任意 sceneMode / 角色别名归一为 catalog 角色 id。
String featureRoleOfScene(String? sceneMode) {
  final v = (sceneMode ?? '').trim().toLowerCase();
  switch (v) {
    case 'student':
    case 'study':
    case 'school':
      return FeatureRoles.student;
    case 'work':
    case 'intern':
    case 'office':
    case 'worker':
      return FeatureRoles.work;
    case 'shift':
    case 'shift_worker':
    case 'parttime':
    case 'part_time':
    case 'night_shift':
      return FeatureRoles.shift;
    case 'family':
    case 'care':
    case 'caregiver':
    case 'parent':
      return FeatureRoles.family;
    case 'elder':
    case 'senior':
      return FeatureRoles.elder;
    case 'personal':
    case 'standard':
    case 'alone':
    case 'solo':
    default:
      return FeatureRoles.personal;
  }
}

/// 角色 id → 中文短标签（学生 / 工作 / 轮班 / 家庭 / 个人 / 长辈 / 通用）。
String featureRoleLabel(String role) {
  switch (role) {
    case FeatureRoles.all:
      return '通用';
    case FeatureRoles.common:
      return '通用';
    case FeatureRoles.student:
      return '学生';
    case FeatureRoles.work:
      return '工作';
    case FeatureRoles.shift:
      return '轮班';
    case FeatureRoles.family:
      return '家庭';
    case FeatureRoles.personal:
      return '个人';
    case FeatureRoles.elder:
      return '长辈';
    default:
      return role;
  }
}

/// 角色 id → 场景模式中文名（学生模式 / 工作模式 …）。
String featureRoleModeLabel(String role) {
  switch (role) {
    case FeatureRoles.student:
      return '学生模式';
    case FeatureRoles.work:
      return '工作模式';
    case FeatureRoles.shift:
      return '轮班模式';
    case FeatureRoles.family:
      return '家庭模式';
    case FeatureRoles.personal:
      return '个人模式';
    case FeatureRoles.elder:
      return '长辈模式';
    default:
      return '通用';
  }
}

/// 一条功能元数据。
class FeatureCatalogItem {
  const FeatureCatalogItem({
    required this.key,
    required this.label,
    required this.icon,
    required this.keywords,
    required this.group,
    this.roles = const <String>[FeatureRoles.all],
    this.requirement = '',
    this.switchScene,
    this.requiresMetrics = false,
    this.requiresKitchen = false,
    this.comingSoon = false,
  });

  /// 稳定入口 key（测试与后续路由接线用）。
  final String key;
  final String label;
  final IconData icon;
  final String keywords;

  /// 功能地图中的角色分组 id（见 [FeatureGroups]）。
  final String group;

  /// 适用角色集合；空或含 'all' 表示通用。
  final List<String> roles;

  /// 前置条件说明（如「需开启健康数据」「需家庭成员」「需开启厨房显示」）。
  final String requirement;

  /// 当前角色不适用时，一键开启要切换到的 sceneMode；
  /// 为空时取第一个非 all 角色。
  final String? switchScene;

  /// 是否需要开启「健康数据（作息与屏幕监测）」。
  final bool requiresMetrics;

  /// 是否需要开启「厨房显示」。
  final bool requiresKitchen;

  /// 占位 / 即将上线（扩展点，不引用不存在的页面）。
  final bool comingSoon;

  bool get isUniversal =>
      roles.isEmpty || roles.contains(FeatureRoles.all);

  bool appliesTo(String role) => isUniversal || roles.contains(role);

  String get rolesLabel =>
      isUniversal ? '通用' : roles.map(featureRoleLabel).join(' / ');

  /// 一键切换目标角色（非通用功能）。
  String get targetRole => switchScene ?? (roles.isEmpty ? FeatureRoles.personal : roles.first);

  String get groupLabel => FeatureGroups.labels[group] ?? '通用';
}

/// 功能目录唯一定义（顺序即功能地图默认展示顺序）。
class FeatureCatalog {
  FeatureCatalog._();

  static const List<FeatureCatalogItem> items = <FeatureCatalogItem>[
    // ------------------------------------------------------------------ 通用
    FeatureCatalogItem(
      key: 'travel_map',
      label: '足迹地图',
      icon: Icons.map_outlined,
      keywords: '旅行 旅游 行程 城市 省份 点亮 足迹 地图 travel trip map',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'quick_expense',
      label: '记一笔',
      icon: Icons.edit_note_rounded,
      keywords: '记账 记帐 支出 收入 流水 花费 expense',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'quick_todo',
      label: '添待办',
      icon: Icons.add_task_rounded,
      keywords: '待办 任务 重点 todo task',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'ask_ai',
      label: '问 AI',
      icon: Icons.auto_awesome_outlined,
      keywords: 'ai 助手 提问 聊天 智能',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'today_briefing',
      label: '今日简报',
      icon: Icons.article_outlined,
      keywords: '简报 日报 新闻 资讯 摘要',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'todo_goals',
      label: '待办与目标',
      icon: Icons.checklist_rounded,
      keywords: '待办 目标 任务 清单 计划',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'wish_package',
      label: '心愿与快递',
      icon: Icons.redeem_outlined,
      keywords: '心愿 愿望 快递 包裹 取件 物流',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'trends_budget',
      label: '趋势与预算',
      icon: Icons.insights_outlined,
      keywords: '趋势 预算 统计 图表 花销 支出',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'switch_region',
      label: '切换地区',
      icon: Icons.location_on_outlined,
      keywords: '地区 城市 定位 地点',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'oil_price',
      label: '完整油价',
      icon: Icons.local_gas_station_outlined,
      keywords: '油价 汽油 92 95 0号 柴油',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'weather_detail',
      label: '天气详情',
      icon: Icons.wb_sunny_outlined,
      keywords: '天气 温度 湿度 体感 预报',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'today_timeline',
      label: '今日时间线',
      icon: Icons.schedule_rounded,
      keywords: '时间线 时间轴 日程 今天',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'add_metric',
      label: '录入作息',
      icon: Icons.bedtime_outlined,
      keywords: '作息 睡眠 睡觉 健康 指标',
      group: FeatureGroups.common,
      requirement: '需开启健康数据（作息与屏幕监测）',
      requiresMetrics: true,
    ),
    FeatureCatalogItem(
      key: 'refresh_now',
      label: '立即刷新',
      icon: Icons.refresh_rounded,
      keywords: '刷新 同步 更新 重载',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'auto_record_guide',
      label: '自动记账健康',
      icon: Icons.health_and_safety_outlined,
      keywords: '自动记账 通知使用权 电池优化 自启动 权限 最近捕获 健康检查 capture',
      group: FeatureGroups.common,
      requirement: '需开启自动记账通知使用权',
    ),
    FeatureCatalogItem(
      key: 'health_trends',
      label: '健康趋势',
      icon: Icons.monitor_heart_outlined,
      keywords: '健康 步数 静息心率 睡眠评分 体重 血压 趋势 health',
      group: FeatureGroups.common,
      requirement: '需开启健康数据（作息与屏幕监测）',
      requiresMetrics: true,
    ),
    FeatureCatalogItem(
      key: 'price_tracker',
      label: '价格追踪',
      icon: Icons.price_change_outlined,
      keywords: '价格追踪 心愿 历史最低 目标价 降价提醒 条码 查价 price',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'anniversary',
      label: '纪念日',
      icon: Icons.cake_outlined,
      keywords: '纪念日 倒数日 生日 周年 提醒 anniversary',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'ai_report',
      label: 'AI 报告',
      icon: Icons.summarize_outlined,
      keywords: '报告 周报 月报 年度 AI 历史版本 report',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'txn_rules',
      label: '记账规则',
      icon: Icons.rule_rounded,
      keywords: '记账 分类 规则 商户 关键词 自动归类 未分类 txn rules',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'asset_depreciation',
      label: '资产折旧',
      icon: Icons.trending_down_rounded,
      keywords: '资产 折旧 家电 设备 二手 残值 摊销',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'reconcile',
      label: '对账',
      icon: Icons.balance_outlined,
      keywords: '对账 核对 账单 流水 reconcile',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'fixed_costs',
      label: '固定支出',
      icon: Icons.receipt_long_outlined,
      keywords: '固定支出 固定成本 房租 续费 订阅 fixed costs',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'week_view',
      label: '本周视图',
      icon: Icons.view_week_outlined,
      keywords: '本周 周视图 一周 安排 week',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'home_preferences',
      label: '首页偏好',
      icon: Icons.tune_rounded,
      keywords: '首页 偏好 卡片 顺序 隐藏 固定 密度 home prefs',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'recycle_bin',
      label: '回收站',
      icon: Icons.delete_outline_rounded,
      keywords: '回收站 恢复 删除 找回 还原 垃圾',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'calendar_subscribe',
      label: '日历订阅',
      icon: Icons.event_repeat_outlined,
      keywords: '日历 订阅 ics 订阅地址 看板 dashboard 导出 calendar subscribe',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'settings',
      label: '设置',
      icon: Icons.settings_outlined,
      keywords: '设置 偏好 主题 账号',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'drawer_menu',
      label: '侧边菜单',
      icon: Icons.menu_rounded,
      keywords: '菜单 导航 侧栏 全部页面',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'feature_map',
      label: '功能地图',
      icon: Icons.explore_outlined,
      keywords: '功能地图 能力清单 有什么功能 需要什么模式 引导 feature map',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'message_center',
      label: '消息中心',
      icon: Icons.notifications_none_rounded,
      keywords: '消息中心 公告 通知 维护 重要 message center announcement',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'life_plan',
      label: '生活规划',
      icon: Icons.event_note_outlined,
      keywords:
          '生活规划 计划 长期目标 规划 life plan 订阅 续费 五险一金 个税 预算 校园卡 租房 贷款 保单 人情 账单导入 行程导入 GPA 考试节点 储蓄 课程资料 错题本 发薪日 信用卡 限行 违章 交接',
      group: FeatureGroups.common,
      requirement: '打开生活规划中心（新功能不占首页卡片，统一从二级页进入）',
    ),
    FeatureCatalogItem(
      key: 'subscriptions',
      label: '订阅续费',
      icon: Icons.subscriptions_outlined,
      keywords: '订阅 续费 会员 自动续费 试用 视频 音乐 云盘 健身 软件 subscription',
      group: FeatureGroups.common,
      requirement: '需连接服务器才能使用「记账」写入账本，离线可本地管理',
    ),
    FeatureCatalogItem(
      key: 'social_insurance',
      label: '五险一金与个税',
      icon: Icons.account_balance_outlined,
      keywords: '五险一金 社保 公积金 医保 个税 个税汇算 累计预扣 专项附加扣除 tax social insurance',
      group: FeatureGroups.common,
      requirement: '缴费基数与比例可配置，按官方累计预扣法估算',
    ),
    FeatureCatalogItem(
      key: 'budget_period',
      label: '预算周期',
      icon: Icons.pie_chart_outline_rounded,
      keywords: '预算 周预算 学期预算 生活费 预算建议 周期 budget period',
      group: FeatureGroups.common,
      requirement: '复用记账预算模型，支持月/周/学期周期',
    ),
    FeatureCatalogItem(
      key: 'bill_import',
      label: '账单导入向导',
      icon: Icons.receipt_long_outlined,
      keywords: '账单导入 微信账单 支付宝账单 银行流水 csv 导入 账单 预览 bill import',
      group: FeatureGroups.common,
      requirement: '确认导入需连接服务器，导入前可在本地预览校验',
    ),
    FeatureCatalogItem(
      key: 'gifts',
      label: '人情往来',
      icon: Icons.card_giftcard_outlined,
      keywords: '人情 随礼 份子钱 红包 借还 还礼 往来 gift',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'grade_gpa',
      label: '成绩与 GPA',
      icon: Icons.school_outlined,
      keywords: '成绩 gpa 绩点 学分 保研 奖学金 成绩导入 grade gpa',
      group: FeatureGroups.common,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'campus_cards',
      label: '校园卡包',
      icon: Icons.credit_card_outlined,
      keywords: '校园卡 饭卡 水卡 电费 借阅 图书馆 余额 campus card',
      group: FeatureGroups.common,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'exam_nodes',
      label: '考试节点',
      icon: Icons.event_note_outlined,
      keywords: '考试节点 报名 缴费 准考证 考试 倒计时 exam',
      group: FeatureGroups.common,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'rental_contracts',
      label: '租房合同与押金',
      icon: Icons.home_work_outlined,
      keywords: '租房 合同 押金 退租 房租 到期 remind rent lease',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'loans',
      label: '贷款与家庭大额',
      icon: Icons.request_quote_outlined,
      keywords: '贷款 房贷 车贷 等额本息 等额本金 提前还款 月供 利息 loan',
      group: FeatureGroups.common,
      roles: <String>[
        FeatureRoles.work,
        FeatureRoles.family,
        FeatureRoles.personal,
      ],
      requirement: '需要工作 / 家庭 / 个人模式',
      switchScene: FeatureRoles.work,
    ),
    FeatureCatalogItem(
      key: 'vehicles',
      label: '车辆全生命周期',
      icon: Icons.directions_car_outlined,
      keywords: '车辆 保养 年检 保险 违章 etc 里程 vehicle car',
      group: FeatureGroups.common,
      roles: <String>[
        FeatureRoles.work,
        FeatureRoles.family,
        FeatureRoles.personal,
      ],
      requirement: '需要工作 / 家庭 / 个人模式',
      switchScene: FeatureRoles.work,
    ),
    FeatureCatalogItem(
      key: 'insurance_policies',
      label: '保单汇总',
      icon: Icons.shield_outlined,
      keywords: '保单 保险 续保 年保费 重疾 医疗 意外 policy insurance',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'savings_goals',
      label: '储蓄目标',
      icon: Icons.savings_outlined,
      keywords: '储蓄 攒钱 目标 52周 12月 挑战 saving goal',
      group: FeatureGroups.common,
    ),
    FeatureCatalogItem(
      key: 'trip_import',
      label: '行程导入',
      icon: Icons.train_outlined,
      keywords: '行程导入 12306 机票 航班 火车 短信 粘贴 行程 trip import',
      group: FeatureGroups.common,
    ),

    // ------------------------------------------------------------------ 学生
    FeatureCatalogItem(
      key: 'homework_helper',
      label: '作业助手',
      icon: Icons.assignment_outlined,
      keywords: '作业 作业本 截止 交作业 课程 homework',
      group: FeatureGroups.student,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'schedule_all',
      label: '全部课表',
      icon: Icons.calendar_month_outlined,
      keywords: '课表 课程 上课 时间表 学生',
      group: FeatureGroups.student,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'course_materials',
      label: '课程资料库',
      icon: Icons.folder_copy_outlined,
      keywords: '课程资料 资料库 课件 链接 笔记 资料文本 按课程归档 material course library',
      group: FeatureGroups.student,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式；资料按当前成员保存在本机',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'mistake_book',
      label: '错题本',
      icon: Icons.book_outlined,
      keywords: '错题 错题本 错因 正解 标签 待复习 已掌握 间隔复习 mistake',
      group: FeatureGroups.student,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式；错题与复习计划按当前成员保存在本机',
      switchScene: FeatureRoles.student,
    ),
    FeatureCatalogItem(
      key: 'student_schedule',
      label: '考试日程与作业指令',
      icon: Icons.event_available_outlined,
      keywords: '考试日程 考试 作业 复合指令 批量 预览 明天交数学作业 英语单词 exam schedule compound',
      group: FeatureGroups.student,
      roles: <String>[FeatureRoles.student],
      requirement: '需要学生模式；只汇总本人考试、待提交作业与本人课程',
      switchScene: FeatureRoles.student,
    ),

    // ------------------------------------------------------------------ 工作
    FeatureCatalogItem(
      key: 'handoffs',
      label: '任务交接',
      icon: Icons.swap_horiz_rounded,
      keywords: '交接 接手 转交 移交 handoff',
      group: FeatureGroups.work,
      roles: <String>[
        FeatureRoles.work,
        FeatureRoles.family,
        FeatureRoles.personal,
        FeatureRoles.shift,
      ],
      requirement: '需要工作 / 家庭 / 个人 / 轮班模式',
      switchScene: FeatureRoles.work,
    ),
    FeatureCatalogItem(
      key: 'work_reminders',
      label: '工作与提醒',
      icon: Icons.work_outline_rounded,
      keywords: '发薪日 工资日 信用卡 账单日 还款日 话费 水电 燃气 余额预警 通勤 出发 限行 尾号 payroll credit card commute traffic',
      group: FeatureGroups.work,
      roles: <String>[
        FeatureRoles.work,
        FeatureRoles.shift,
        FeatureRoles.family,
        FeatureRoles.personal,
      ],
      requirement: '需要工作 / 轮班 / 家庭 / 个人模式；本机手工记录，非实时查询',
      switchScene: FeatureRoles.work,
    ),

    // ------------------------------------------------------------------ 轮班
    FeatureCatalogItem(
      key: 'work_shift',
      label: '我的排班',
      icon: Icons.event_available_outlined,
      keywords: '排班 倒班 班次 早班 晚班 轮班 换班 shift',
      group: FeatureGroups.shift,
      roles: <String>[FeatureRoles.shift, FeatureRoles.work],
      requirement: '需要轮班 / 工作模式',
      switchScene: FeatureRoles.shift,
    ),

    // ------------------------------------------------------------------ 家庭
    FeatureCatalogItem(
      key: 'family_hub',
      label: '家庭协作',
      icon: Icons.diversity_3_outlined,
      keywords: '家庭 家务 成员 协作 分担',
      group: FeatureGroups.family,
      requirement: '需家庭成员',
    ),
    FeatureCatalogItem(
      key: 'family_kitchen',
      label: '家庭厨房',
      icon: Icons.kitchen_outlined,
      keywords: '厨房 食材 菜谱 做饭 库存 餐单',
      group: FeatureGroups.family,
      requirement: '需开启厨房显示',
      requiresKitchen: true,
    ),
    FeatureCatalogItem(
      key: 'family_space',
      label: '家庭空间',
      icon: Icons.family_restroom_outlined,
      keywords: '家庭 空间 成员 邀请 加入',
      group: FeatureGroups.family,
      requirement: '需家庭成员',
    ),
    FeatureCatalogItem(
      key: 'family_album',
      label: '家庭相册',
      icon: Icons.photo_library_outlined,
      keywords: '相册 照片 图片 影像 回忆 影集 album photo',
      group: FeatureGroups.family,
      requirement: '需家庭成员',
    ),
    FeatureCatalogItem(
      key: 'family_chat',
      label: '家庭聊天',
      icon: Icons.chat_bubble_outline_rounded,
      keywords: '家庭 聊天 群聊 消息 chat message',
      group: FeatureGroups.family,
      requirement: '需家庭成员',
    ),
    FeatureCatalogItem(
      key: 'family_medication',
      label: '家庭用药',
      icon: Icons.medication_outlined,
      keywords: '用药 药品 服药 提醒 家庭 medication',
      group: FeatureGroups.family,
      requirement: '需家庭成员',
    ),
    FeatureCatalogItem(
      key: 'vehicle_violations',
      label: '违章登记',
      icon: Icons.gavel_rounded,
      keywords: '违章 违章登记 罚款 扣分 车辆 手工记录 交管 violation',
      group: FeatureGroups.family,
      roles: <String>[
        FeatureRoles.work,
        FeatureRoles.family,
        FeatureRoles.personal,
      ],
      requirement: '需要工作 / 家庭 / 个人模式；未配置授权查询源，手工登记并显示记录时间',
      switchScene: FeatureRoles.family,
    ),
    FeatureCatalogItem(
      key: 'handover_notes',
      label: '到期交接',
      icon: Icons.swap_horiz_rounded,
      keywords: '到期交接 交接 家人 到期 保单 租房 车辆 订阅 联系人 资料位置 handover',
      group: FeatureGroups.family,
      roles: <String>[
        FeatureRoles.work,
        FeatureRoles.family,
        FeatureRoles.personal,
      ],
      requirement: '需要工作 / 家庭 / 个人模式；交接清单按当前成员保存在本机',
      switchScene: FeatureRoles.family,
    ),

    // ------------------------------------------------------------------ 个人
    FeatureCatalogItem(
      key: 'focus_timer',
      label: '专注计时',
      icon: Icons.timer_outlined,
      keywords: '专注 番茄钟 番茄 计时 倒计时 学习 focus timer pomodoro',
      group: FeatureGroups.personal,
      roles: <String>[
        FeatureRoles.student,
        FeatureRoles.work,
        FeatureRoles.personal,
      ],
      requirement: '需要学生 / 工作 / 个人模式',
      switchScene: FeatureRoles.personal,
    ),
    FeatureCatalogItem(
      key: 'music_library',
      label: '本地音乐',
      icon: Icons.headphones_outlined,
      keywords: '音乐 听歌 本地音频 mp3 歌单 播放队列 听书 music audio',
      group: FeatureGroups.personal,
    ),
    FeatureCatalogItem(
      key: 'reader_library',
      label: '本地阅读',
      icon: Icons.menu_book_outlined,
      keywords: '阅读 小说 书架 txt 电子书 书签 章节 reader book',
      group: FeatureGroups.personal,
    ),
    FeatureCatalogItem(
      key: 'image_extract',
      label: '取字与识码',
      icon: Icons.document_scanner_outlined,
      keywords: '截图 取字 识别文字 ocr 二维码 条形码 扫码 本机 离线 scan qr',
      group: FeatureGroups.personal,
    ),
  ];

  static final Map<String, FeatureCatalogItem> _byLabel = <String, FeatureCatalogItem>{
    for (final it in items) it.label: it,
  };

  static final Map<String, FeatureCatalogItem> _byKey = <String, FeatureCatalogItem>{
    for (final it in items) it.key: it,
  };

  static FeatureCatalogItem? byLabel(String label) => _byLabel[label];

  static FeatureCatalogItem? byKey(String key) => _byKey[key];

  /// 某角色下「适用」的全部功能（用于功能地图筛选与角色统计）。
  static List<FeatureCatalogItem> forRole(String role) {
    if (role == FeatureRoles.all) return List<FeatureCatalogItem>.of(items);
    if (role == FeatureRoles.common) {
      return items.where((it) => it.isUniversal).toList(growable: false);
    }
    return items.where((it) => it.appliesTo(role)).toList(growable: false);
  }
}

// ---------------------------------------------------------------------------
// 使用频率 / 常用晋升（本地 SharedPreferences：feature_usage_counts_v1）
// ---------------------------------------------------------------------------

/// 本地使用次数记录 key：label → 使用次数（JSON map）。
const String kFeatureUsageCountsPrefsKey = 'feature_usage_counts_v1';

/// 频率晋升阈值：用过 ≥ 3 次的入口进入「常用」区（方案 §4.5.1 第 5 条）。
const int kFeatureFrequentThreshold = 3;

/// 读取使用次数（容错：坏 JSON / 非数字一律忽略）。
Future<Map<String, int>> loadFeatureUsageCounts() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kFeatureUsageCountsPrefsKey);
    if (raw == null || raw.trim().isEmpty) return <String, int>{};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return <String, int>{};
    final out = <String, int>{};
    decoded.forEach((key, value) {
      final n = value is int ? value : (value is num ? value.toInt() : int.tryParse('$value'));
      if (n != null && n > 0) out['$key'] = n;
    });
    return out;
  } catch (_) {
    return <String, int>{};
  }
}

/// 保存使用次数（失败静默：只是快捷方式，不影响入口）。
Future<void> saveFeatureUsageCounts(Map<String, int> counts) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kFeatureUsageCountsPrefsKey, jsonEncode(counts));
  } catch (_) {}
}

/// 记录一次使用并返回更新后的计数表。
Future<Map<String, int>> recordFeatureUsage(String label) async {
  final counts = await loadFeatureUsageCounts();
  counts[label] = (counts[label] ?? 0) + 1;
  await saveFeatureUsageCounts(counts);
  return counts;
}
