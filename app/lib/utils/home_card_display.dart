// v2.3 H8/H10：首页卡片显示规则（纯 Dart，无 Flutter / AppState 依赖）。
//
// ignore_for_file: unused_element

import 'dart:convert' show jsonDecode;

//
// 两处编辑器（首页内编辑 `home_view.dart` 与模块管理 `home_preferences_page.dart`）
// 以及首页模型 `home_dashboard_model.dart` 共用这一份规则，禁止各自分叉：
//  - 按卡片 id 保存展示偏好：`display: {cardId: 'always'}`；未标明 = 旧行为的 `auto`。
//  - `auto`：按需卡（requiresData）只有存在数据时才出现在首页；
//  - `always`：用户手动添加的默认值，空卡也出现在首页并按实际占用计入高度。
//  - 家庭动态还受「在首页显示家庭共享动态」开关约束；关闭时不可添加，
//    给出原因与显式开启入口，不暗改隐私开关。
//  - 固定尺寸卡（date）由注册表 supportedSizes.length == 1 判定。

/// 显示模式常量与纯函数工具。
abstract final class HomeCardDisplay {
  static const String auto = 'auto';
  static const String always = 'always';

  /// 按需卡片 id（与 HomeCardMeta.requiresData 保持一致）。
  static const Set<String> onDemandCardIds = <String>{
    'reminders',
    'family',
    'footprint',
    'package',
    'health',
  };

  /// 固定尺寸卡片 id（尺寸不可切换，编辑器里标明“固定位置”而不显示缩放胶囊）。
  static const Set<String> fixedSizeCardIds = <String>{'date'};

  /// 解析 `display` 字段（Map 或 JSON 字符串）。非法值/未知键丢弃；只保留 `always`，
  /// `auto` 或缺省都不落盘，保证旧配置与新默认往返 JSON 稳定。
  static Map<String, String> parse(Object? raw) {
    dynamic v = raw;
    if (v is String) {
      final t = v.trim();
      if (t.isEmpty) return const <String, String>{};
      try {
        v = jsonDecode(t);
      } catch (_) {
        return const <String, String>{};
      }
    }
    if (v is! Map) return const <String, String>{};
    final out = <String, String>{};
    v.forEach((k, value) {
      final id = k.toString().trim();
      if (id.isEmpty) return;
      final m = normalizeMode(value);
      if (m == always) out[id] = always;
    });
    return out;
  }

  /// 把任意输入归一为 `always` / `auto`；无法识别时返回 `auto`（旧行为）。
  static String normalizeMode(Object? raw) {
    if (raw == true) return always;
    if (raw == null || raw == false) return auto;
    final s = raw.toString().trim().toLowerCase();
    if (const <String>{
      'always',
      'always_show',
      'alwaysshow',
      'manual',
      'pinned',
      '常驻',
      '始终显示',
      '总是显示',
      '一直显示',
    }.contains(s)) {
      return always;
    }
    return auto;
  }

  static bool isAlways(Map<String, String> display, String cardId) =>
      display[cardId] == always;

  static String modeOf(Map<String, String> display, String cardId) =>
      isAlways(display, cardId) ? always : auto;

  /// 返回新的 display 映射：切到 `always` 写入，切回 `auto` 删除该键。
  static Map<String, String> withMode(
    Map<String, String> display,
    String cardId,
    String mode,
  ) {
    final next = Map<String, String>.of(display);
    if (normalizeMode(mode) == always) {
      next[cardId] = always;
    } else {
      next.remove(cardId);
    }
    return next;
  }

  /// 保存到 JSON 的形态：只写 `always` 的卡片；全为 auto 时为空 Map（序列化时省略）。
  static Map<String, String> toJson(Map<String, String> display) => <String, String>{
        for (final e in display.entries)
          if (e.value == always) e.key: always,
      };

  /// 手动添加到首页时的默认模式（H8：默认“始终显示”）。
  static const String manualAddMode = always;

  static String modeLabel(String mode) =>
      normalizeMode(mode) == always ? '始终显示' : '有内容时显示';

  /// 「有内容时显示」的触发条件说明（两处编辑器共用）。
  static String triggerFor(String cardId) {
    switch (cardId) {
      case 'reminders':
        return '有待核对账目或到期提醒时显示';
      case 'family':
        return '家人在家庭动态发布内容时显示（需开启「在首页显示家庭共享动态」）';
      case 'footprint':
        return '有已完成的旅程足迹时显示';
      case 'package':
        return '有未取件/在途快递时显示';
      case 'health':
        return '有用药计划或健康记录时显示';
      default:
        return '';
    }
  }

  /// 编辑器里卡片摘要（替换旧“有内容才出现”的模糊说法）。
  static String summaryFor(
    String cardId, {
    required bool isAlways,
    required bool isFixedSize,
  }) {
    if (isAlways) {
      return isFixedSize ? '固定尺寸 · 始终显示（空卡也占位）' : '始终显示（空卡也占位）';
    }
    final trigger = triggerFor(cardId);
    if (trigger.isNotEmpty) return '有内容时显示：$trigger';
    return '有内容时显示';
  }

  /// 家庭动态关闭时的原因说明（不暗改隐私）。
  static const String familyOffReason =
      '「在首页显示家庭共享动态」已关闭，家庭动态不会出现在首页，也不能添加。开启后才会显示，不会自动改动你的隐私设置。';

  // ----- 空态文案（H8：最终首页可见的真实卡片里使用） -----
  static const String emptyReminders = '暂无提醒 · 查看提醒';
  static const String emptyFamily = '暂无家庭动态 · 去家庭看看';
  static const String emptyFootprint = '暂无足迹 · 去点亮第一座城';
  static const String emptyPackage = '暂无在途快递 · 添加';
  static const String emptyHealth = '暂无健康记录 · 去记录';

  /// 空卡在首页上的短副文案（编辑器预览行复用）。
  static const String emptySummary = '暂无内容 · 点按查看或添加';

  /// 各卡空态文案；非按需卡返回空串。
  static String emptyTextFor(String cardId) {
    switch (cardId) {
      case 'reminders':
        return emptyReminders;
      case 'family':
        return emptyFamily;
      case 'footprint':
        return emptyFootprint;
      case 'package':
        return emptyPackage;
      case 'health':
        return emptyHealth;
      default:
        return '';
    }
  }

  /// 该卡是否可由用户手动添加（家庭动态关闭时不可添加）。
  static bool canAdd(String cardId, {required bool showFamilyOnHome}) {
    if (cardId == 'family' && !showFamilyOnHome) return false;
    return true;
  }

  /// 不可添加时的原因（null = 可添加）。
  static String? blockReason(String cardId, {required bool showFamilyOnHome}) {
    if (cardId == 'family' && !showFamilyOnHome) return familyOffReason;
    return null;
  }
}
