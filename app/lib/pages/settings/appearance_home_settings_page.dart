// v1.8 profile-slim：「外观与首页」二级页。
//
// 承载原 ProfilePage 的：
//  - v1.7 「首页与共享偏好」入口（key: profile_home_prefs_entry）与「本周视图」入口
//    （key: profile_week_view_entry），外层卡片沿用 key: profile_v17_home_card；
//  - 主题配色 / 深浅模式 / 场景模式 / 字号 / 作息与屏幕监测。
//
// 原有交互、文案、key 与 AppState 方法均保持不变，只改变了它所在的一级/二级层级。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/elder_mode_store.dart';
import '../../services/home_a11y_prefs.dart';
import '../../utils/home_dashboard_model.dart';
import '../../utils/home_template_prefs.dart';
import '../../theme/tokens.dart';
import '../../theme/template_style.dart';
import '../../utils/scene_inference.dart';
import '../home_preferences_page.dart';
import '../week_view_page.dart';
import 'settings_ui.dart';

class AppearanceHomeSettingsPage extends StatefulWidget {
  final AppState state;
  const AppearanceHomeSettingsPage({super.key, required this.state});

  @override
  State<AppearanceHomeSettingsPage> createState() =>
      _AppearanceHomeSettingsPageState();
}

class _AppearanceHomeSettingsPageState
    extends State<AppearanceHomeSettingsPage> {
  AppState get s => widget.state;
  ElderModeStore get _elder => ElderModeStore.instance;

  @override
  void initState() {
    super.initState();
    // v2.2：懒加载长辈简洁首页开关与紧急联系人（无 prefs 时保持默认且不抛错）。
    unawaited(_elder.load());
    // v2.3：语音优先 / 一键联系独立开关（本机）。
    unawaited(HomeA11yPrefs.instance.load());
    // v2.4：按成员加载首页布局模板与回退快照。
    unawaited(HomeTemplateStore.instance.load(
      (s.currentMember?['id'] ?? '').toString(),
    ));
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// v2.2 长辈简洁首页：添加 / 编辑紧急联系人（姓名 + 电话，校验后写入本机存储）。
  Future<void> _editElderContact({int? index, ElderContact? initial}) async {
    final result = await showDialog<ElderContact>(
      context: context,
      builder: (_) => _ElderContactDialog(initial: initial),
    );
    if (result == null || !mounted) return;
    if (index == null) {
      final added = await _elder.addContact(
        name: result.name,
        phone: result.phone,
      );
      _toast(added == null ? '保存失败：请检查姓名与电话' : '已添加紧急联系人：${added.name}');
    } else {
      final ok = await _elder.updateContact(
        index,
        name: result.name,
        phone: result.phone,
      );
      _toast(ok ? '已更新紧急联系人：${result.name}' : '保存失败：请检查姓名与电话');
    }
  }

  /// 切换场景模式（§10.1 模式与无障碍）：旧 student/standard/elder 归一到角色场景，
  /// 字号作为独立显示配置保留（不因手动切换场景被重置）。
  Future<void> _applySceneMode(String modeKey, String label) async {
    try {
      await s.saveMemberSettings(
        nextSceneMode: modeKey,
        nextFontScale: s.fontScale,
      );
      _toast('已切换为「$label」并同步（字号保持 ${(s.fontScale * 100).round()}%）');
    } catch (e) {
      _toast('「$label」已在本机生效，云端同步失败：$e');
    }
  }

  /// v2.3：场景切换预览（模块组合 / 尺寸 / 快捷动作 / 提醒侧重）；取消不修改任何状态。
  Future<void> _openScenePreview() async {
    var pick = normalizeLifeSceneKey(s.sceneMode);
    final chosen = await showDialog<HomeScenePreview>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final cs = Theme.of(ctx).colorScheme;
          final preview = homeScenePreviewFor(pick);
          String sizeLabel(String size) {
            switch (size) {
              case HomeCardSizes.s:
                return 'S 小';
              case HomeCardSizes.l:
                return 'L 大';
              default:
                return 'M 中';
            }
          }

          final modulesText = preview.modules
              .map((m) => '${m.card.title}(${sizeLabel(m.size)})')
              .join(' · ');
          final sizesText = preview.modules
              .map((m) => '${m.card.title}：${sizeLabel(m.size)}')
              .join('、');
          return AlertDialog(
            key: const ValueKey('scene_preview_dialog'),
            title: const Text('预览场景效果'),
            content: SizedBox(
              width: 380,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '选择要预览的场景（仅预览，点「应用」才会切换）',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final scene in const [
                          ('student', '学习'),
                          ('work', '工作'),
                          ('shift', '轮班'),
                          ('family', '家庭'),
                          ('personal', '个人'),
                        ])
                          ChoiceChip(
                            key: ValueKey('scene_preview_pick_${scene.$1}'),
                            label: Text(scene.$2),
                            selected: pick == scene.$1,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setDialogState(() => pick = scene.$1),
                          ),
                      ],
                    ),
                    const Divider(height: 18),
                    Text(
                      '当前预览：${preview.label}场景',
                      key: const ValueKey('scene_preview_title'),
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '模块组合：$modulesText',
                      key: const ValueKey('scene_preview_modules'),
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '尺寸：$sizesText',
                      key: const ValueKey('scene_preview_sizes'),
                      style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '快捷动作：${preview.shortcuts.join(' / ')}',
                      key: const ValueKey('scene_preview_shortcuts'),
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '提醒侧重：${preview.reminderFocus}',
                      key: const ValueKey('scene_preview_reminders'),
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '字号：保持当前 ${(s.fontScale * 100).round()}%（切换场景不改字号，可在本页单独调整）',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                key: const ValueKey('scene_preview_cancel'),
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('scene_preview_apply'),
                onPressed: () => Navigator.of(ctx).pop(preview),
                child: const Text('应用该场景'),
              ),
            ],
          );
        },
      ),
    );
    if (chosen == null || !mounted) return;
    await _applySceneMode(chosen.sceneKey, '${chosen.label}场景');
  }

  String _sceneInferenceSummary(AppState s) {
    final role = s.inferredRole;
    final ctx = s.inferredContext;
    if (role == null && ctx == null) {
      return '尚未推断：打开首页或重新进入 App 后自动更新（当前场景：${s.sceneMode}）';
    }
    final roleText = role == null
        ? '未推断'
        : '${role.role.label}（${role.reason}）';
    final ctxText = ctx == null
        ? '未推断'
        : '${ctx.context.label} → ${ctx.sceneKey}（${ctx.reason}）';
    final manual = ctx == null ? null : s.manualContextScenes[ctx.context.key];
    final manualText = manual == null ? '' : '\n手动偏好：该情境 → $manual';
    return '推断角色：$roleText\n当前情境：$ctxText$manualText';
  }

  /// 调整字号：0.9 小号 / 1.0 标准 / 1.15 大号 / 1.3 特大，写 AppState.saveMemberSettings 持久化。
  Future<void> _applyFontScale(double scale, String label) async {
    try {
      await s.saveMemberSettings(nextFontScale: scale);
      _toast('字号已设为「$label」${(scale * 100).round()}% 并同步');
    } catch (e) {
      _toast('字号「$label」已在本机生效，云端同步失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    // v1.7：登记当前 AppState，供无参构造的新页面（首页偏好 / 本周视图）回退使用。
    AppStateRegistry.current = s;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        s,
        _elder,
        HomeA11yPrefs.instance,
        HomeTemplateStore.instance,
      ]),
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final memberId = (s.currentMember?['id'] ?? '').toString();
        final tplStore = HomeTemplateStore.instance;
        final savedTpl = tplStore.savedFor(memberId);
        final previewTpl = tplStore.previewTemplate;
        final prevSnapshot = tplStore.snapshotFor(memberId);
        return SettingsScaffold(
          title: '外观与首页',
          children: [
            // v2.4：首页布局模板（三套模板共用同一套功能、数据与权限，支持预览与一键回退）
            SettingsCard(
              key: const ValueKey('home_template_card'),
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(4, 2, 4, 4),
                  child: Text(
                    '全局主题与首页布局',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                  child: Text(
                    previewTpl != null
                        ? '正在预览「${previewTpl.label}」，尚未保存到个人配置。'
                        : '当前使用「${savedTpl.label}」；页面、导航与弹窗同步换色，保留卡片顺序。',
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ),
                for (final tpl in HomeTemplate.values)
                  ListTile(
                    key: ValueKey('home_template_option_${tpl.key}'),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Builder(builder:(ctx){
                    final style=HomeTemplateStyle.of(tpl,dark:s.darkMode);
                    return Container(width:48,height:48,decoration:BoxDecoration(borderRadius:BorderRadius.circular(14),
                      border:Border.all(color:tpl==(previewTpl??savedTpl)?style.accent:style.hairline,width:2),
                      gradient:LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,colors:[style.heroTop,style.pageBg])),
                      child:Icon([Icons.landscape_outlined,Icons.auto_stories_outlined,Icons.headphones_rounded][tpl.index],color:style.accent));
                  }),
                  title: Text(tpl.label),
                    subtitle: Text(tpl.description),
                    trailing: tpl == savedTpl && previewTpl == null
                        ? const Text('当前', style: TextStyle(fontSize: 12))
                        : TextButton(
                            onPressed: () {
                              tplStore.apply(memberId, tpl);
                              _toast('已应用「${tpl.label}」模板');
                            },
                            child: const Text('应用'),
                          ),
                    onTap: () {
                      tplStore.setPreview(tpl);
                      _toast('已切换到「${tpl.label}」全局预览');
                    },
                  ),
                if (previewTpl != null || prevSnapshot != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 4, 4, 2),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        if (previewTpl != null)
                          TextButton(
                            onPressed: () {
                              tplStore.clearPreview();
                              _toast('已退出预览');
                            },
                            child: const Text('退出预览'),
                          ),
                        if (prevSnapshot != null)
                          TextButton.icon(
                            key: const ValueKey('home_template_restore'),
                            onPressed: () async {
                              await tplStore.restoreSnapshot(memberId);
                              _toast('已恢复为「${prevSnapshot.label}」');
                            },
                            icon: const Icon(Icons.restore_rounded, size: 17),
                            label: Text('恢复上一布局（${prevSnapshot.label}）'),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
            // 首页与共享偏好 + 本周视图入口（沿用 v1.7 key）
            SettingsCard(
              key: const ValueKey('profile_v17_home_card'),
              children: [
                ListTile(
                  key: const ValueKey('profile_home_prefs_entry'),
                  leading: Icon(Icons.tune_outlined, color: cs.primary),
                  title: const Text('首页与共享偏好'),
                  subtitle: const Text('首页卡片、场景与字号、本周起始日、家庭共享开关'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    final saved = await Navigator.push<bool>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => HomePreferencesPage(state: s),
                      ),
                    );
                    if (!mounted) return;
                    if (saved == true) _toast('首页与共享偏好已保存');
                  },
                ),
                ListTile(
                  key: const ValueKey('profile_week_view_entry'),
                  leading: Icon(
                    Icons.calendar_view_week_outlined,
                    color: cs.primary,
                  ),
                  title: const Text('本周视图'),
                  subtitle: const Text('一周总览：课程、作业、待办、考试、班次与家庭事件'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => WeekViewPage(state: s)),
                  ),
                ),
              ],
            ),
            const SettingsSectionLabel('外观与显示'),
            // 1.5 外观主题与场景模式（云端同步）
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '主题配色与场景模式',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.dark_mode_outlined, size: 18),
                        Switch(
                          key: const ValueKey('profile_v18_dark_mode_switch'),
                          value: s.darkMode,
                          onChanged: (v) => s.setTheme(nextDarkMode: v),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    for (final item in [
                      ('blue', '跟随模板', HomeTemplateStyle.of(previewTpl ?? savedTpl, dark: s.darkMode).accent),
                      ('indigo', '暮蓝', kSeedColorOf('indigo')),
                      ('amber', '琥珀橙', kSeedColorOf('amber')),
                      ('rose', '陶红', kSeedColorOf('rose')),
                      ('slate', '石墨灰', kSeedColorOf('slate')),
                    ])
                      ChoiceChip(
                        key: ValueKey('profile_v18_theme_${item.$1}'),
                        avatar: CircleAvatar(
                          backgroundColor: item.$3,
                          radius: 7,
                        ),
                        label: Text(
                          item.$2,
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: s.themeKey == item.$1,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => s.setTheme(nextThemeKey: item.$1),
                      ),
                  ],
                ),
                const Divider(height: 20),
                Text(
                  '场景模式（决定首页卡片组合、快捷入口与提醒侧重；字号独立保留）',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final mode in const [
                      ('student', '学生模式'),
                      ('work', '工作模式'),
                      ('shift', '轮班模式'),
                      ('family', '家庭模式'),
                      ('personal', '个人模式'),
                    ])
                      ChoiceChip(
                        key: ValueKey('profile_v18_scene_${mode.$1}'),
                        label: Text(mode.$2),
                        selected: normalizeLifeSceneKey(s.sceneMode) == mode.$1,
                        onSelected: (_) => _applySceneMode(mode.$1, mode.$2),
                      ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Builder(
                    builder: (_) {
                      final active = homeScenePreviewFor(normalizeLifeSceneKey(s.sceneMode));
                      return Text(
                        '当前「${active.label}模式」：重点展示 ${active.modules.map((m) => m.card.title).join(' / ')}；提醒侧重：${active.reminderFocus}。',
                        style: TextStyle(fontSize: 11.5, height: 1.4, color: cs.onSurfaceVariant),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    key: const ValueKey('scene_preview_open'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                    ),
                    onPressed: _openScenePreview,
                    icon: const Icon(Icons.preview_outlined, size: 18),
                    label: const Text('预览场景效果（模块 / 尺寸 / 快捷动作 / 提醒侧重）'),
                  ),
                ),
                if (s.sceneMode == 'standard' || s.sceneMode == 'elder')
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '旧版「${s.sceneMode == 'elder' ? '长辈大字' : '标准'}模式」已归入个人场景，'
                      '字号保留为当前 ${(s.fontScale * 100).round()}%（可在下方单独调整）。',
                      key: const ValueKey('profile_v18_scene_legacy_note'),
                      style: TextStyle(fontSize: 11.5, height: 1.4, color: cs.onSurfaceVariant),
                    ),
                  ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '字号（全 App 即时生效，当前 ${(s.fontScale * 100).round()}%）',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () => _applyFontScale(1.0, '标准'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: const Text('恢复标准', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final size in const [
                      (0.9, '小号'),
                      (1.0, '标准'),
                      (1.15, '大号'),
                      (1.3, '特大'),
                    ])
                      ChoiceChip(
                        key: ValueKey('profile_v18_font_${size.$1}'),
                        label: Text(size.$2),
                        selected: (s.fontScale - size.$1).abs() < 0.02,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => _applyFontScale(size.$1, size.$2),
                      ),
                  ],
                ),
                const Divider(height: 16),
                SwitchListTile(
                  key: const ValueKey('profile_v18_metrics_switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  secondary: const Icon(Icons.watch_outlined),
                  title: const Text('开启作息与屏幕监测'),
                  subtitle: const Text('可接入系统使用时长或后续同步手环/Health Connect'),
                  value: s.enableMetricsTracking,
                  onChanged: (v) => s.setEnableMetricsTracking(v),
                ),
              ],
            ),
            const SettingsSectionLabel('无障碍与长辈关怀（单独开关）'),
            // v2.3 §10.1：长辈大字、语音优先、一键联系分别独立开关；极简首页在上方单独开关。
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
              children: [
                SwitchListTile(
                  key: const ValueKey('elder_big_font_switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  secondary: const Icon(Icons.text_fields_outlined),
                  title: const Text('长辈大字'),
                  subtitle: const Text('字号放大到 122%，全 App 生效；关闭恢复标准字号'),
                  value: s.fontScale >= 1.2,
                  onChanged: (v) => _applyFontScale(v ? 1.22 : 1.0, v ? '特大' : '标准'),
                ),
                const Divider(height: 12),
                SwitchListTile(
                  key: const ValueKey('home_voice_first_switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  secondary: const Icon(Icons.mic_none_outlined),
                  title: const Text('语音优先'),
                  subtitle: const Text('首页快捷动作优先显示「说一句」（语音 / AI 入口排第一）；仅本机'),
                  value: HomeA11yPrefs.instance.voiceFirst,
                  onChanged: (v) => HomeA11yPrefs.instance.setVoiceFirst(v),
                ),
                const Divider(height: 12),
                SwitchListTile(
                  key: const ValueKey('elder_contacts_switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  secondary: const Icon(Icons.phone_in_talk_outlined),
                  title: const Text('一键联系'),
                  subtitle: const Text('长辈简洁首页显示紧急联系人拨号区；关闭后仍保留已存联系人'),
                  value: HomeA11yPrefs.instance.oneTapContacts,
                  onChanged: (v) => HomeA11yPrefs.instance.setOneTapContacts(v),
                ),
                const SettingsNote('以上开关均只保存在本机；关闭任一开关不会撤销任何共享授权或删除数据。'),
              ],
            ),
            const SettingsSectionLabel('长辈简洁首页'),
            // v2.2 P2：长辈简洁首页开关 + 紧急联系人（仅保存在本机，不影响其他家人的界面与数据权限）。
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
              children: [
                SwitchListTile(
                  key: const ValueKey('elder_mode_switch'),
                  contentPadding: EdgeInsets.zero,
                  secondary: const Icon(Icons.elderly_outlined),
                  title: const Text('开启长辈简洁首页'),
                  subtitle: const Text(
                    '开启后首页改为大字号、大按钮的简短页面：今天要做什么、家里消息、本月花了多少、一键联系、语音说一句；关闭立即恢复标准首页。不影响其他家人的界面与数据权限。',
                  ),
                  value: _elder.enabled,
                  onChanged: (v) => _elder.setEnabled(v),
                ),
                const Divider(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '紧急联系人（首页一键拨号）',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    TextButton.icon(
                      key: const ValueKey('elder_add_contact'),
                      onPressed: () => _editElderContact(),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('添加紧急联系人'),
                    ),
                  ],
                ),
                if (_elder.contacts.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      '还没有紧急联系人',
                      key: const ValueKey('elder_contacts_empty_hint'),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  for (var i = 0; i < _elder.contacts.length; i++)
                    ListTile(
                      key: ValueKey('elder_contact_row_$i'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(
                        Icons.phone_in_talk_outlined,
                        color: cs.primary,
                      ),
                      title: Text(
                        _elder.contacts[i].name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        _elder.contacts[i].phone,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            key: ValueKey('elder_contact_edit_$i'),
                            tooltip: '编辑',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.edit_outlined, size: 20),
                            onPressed: () => _editElderContact(
                              index: i,
                              initial: _elder.contacts[i],
                            ),
                          ),
                          IconButton(
                            key: ValueKey('elder_contact_delete_$i'),
                            tooltip: '删除',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.delete_outline, size: 20),
                            onPressed: () async {
                              await _elder.removeContact(i);
                              _toast('已删除紧急联系人');
                            },
                          ),
                        ],
                      ),
                    ),
                const SizedBox(height: 4),
                const SettingsNote('仅保存在本机，用于首页一键拨号；不会上传服务器'),
              ],
            ),
            const SettingsSectionLabel('场景与角色（自动推断）'),
            // v2.0：角色/情境拆分——默认按本地数据与时间自动切换；可关闭、可手选角色。
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
              children: [
                SwitchListTile(
                  key: const ValueKey('scene_auto_switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  secondary: const Icon(Icons.auto_awesome_outlined),
                  title: const Text('自动切换场景'),
                  subtitle: const Text('按时间与本地数据推断情境；切换后首页顶部可撤销'),
                  value: s.sceneAuto,
                  onChanged: (v) => s.setSceneAuto(v),
                ),
                const SizedBox(height: 4),
                Text(
                  '长期角色（选择后优先于自动推断；默认自动推断）',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('scene_role_auto'),
                      label: const Text('自动推断'),
                      selected: s.explicitRole.isEmpty,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => s.setExplicitRole(null),
                    ),
                    for (final role in LifeRole.values)
                      ChoiceChip(
                        key: ValueKey('scene_role_${role.key}'),
                        label: Text(role.label),
                        selected: s.explicitRole == role.key,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => s.setExplicitRole(role.key),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  _sceneInferenceSummary(s),
                  key: const ValueKey('scene_inference_summary'),
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.45,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('外观与首页偏好仅属于你个人；家庭共享开关在「家庭共享与隐私」中单独管理。'),
            ),
          ],
        );
      },
    );
  }
}

/// v2.2 长辈简洁首页：紧急联系人新增/编辑弹窗（姓名 + 电话，校验通过后返回规范化联系人）。
class _ElderContactDialog extends StatefulWidget {
  const _ElderContactDialog({this.initial});

  final ElderContact? initial;

  @override
  State<_ElderContactDialog> createState() => _ElderContactDialogState();
}

class _ElderContactDialogState extends State<_ElderContactDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _phoneCtrl;
  String? _nameError;
  String? _phoneError;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initial?.name ?? '');
    _phoneCtrl = TextEditingController(text: widget.initial?.phone ?? '');
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final name = ElderModeStore.normalizeName(_nameCtrl.text);
    final phone = ElderModeStore.normalizePhone(_phoneCtrl.text);
    setState(() {
      _nameError = name == null
          ? '请填写姓名（不超过 ${ElderModeStore.kNameMaxLength} 个字）'
          : null;
      _phoneError = phone == null ? '请填写电话号码（5–20 位数字，可含 + - 空格）' : null;
    });
    if (name == null || phone == null) return;
    Navigator.of(context).pop(ElderContact(name: name, phone: phone));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.initial == null ? '添加紧急联系人' : '编辑紧急联系人'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('elder_contact_name_field'),
              controller: _nameCtrl,
              autofocus: true,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: '姓名',
                hintText: '例如：女儿 小芳',
                errorText: _nameError,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('elder_contact_phone_field'),
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: InputDecoration(
                labelText: '电话',
                hintText: '例如：138 0013 8000',
                errorText: _phoneError,
              ),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '仅保存在本机，不会上传服务器',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('elder_contact_cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('elder_contact_save'),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
