// v1.8 profile-slim：「家庭共享与隐私」二级页。
//
// 承载：
//  - 家庭共享入口（沿用 key: profile_family_sharing_entry → FamilySharingPage）：
//    三类共享开关（分享我新建的内容 / 在我的首页显示家庭共享动态 / 通知我）、
//    历史分享管理与按年收回足迹、家庭共享账单；
//  - 「显示厨房」本机 Feature Flag 开关（沿用 key: profile_kitchen_feature_switch）；
//  - 证件与敏感资料保险箱（沿用 key: profile_sensitive_docs_entry → SensitiveDocsPage）。
//    该页此前只从「我的」进入，瘦身后必须在这里保留可达路径。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/kitchen_feature_flag.dart';
import '../../services/sensitive_docs_service.dart';
import '../family_sharing_page.dart';
import '../home_preferences_page.dart' show AppStateRegistry;
import '../sensitive_docs_page.dart';
import 'settings_ui.dart';

class PrivacySharingSettingsPage extends StatefulWidget {
  final AppState state;

  /// 厨房显示开关；缺省使用进程内共享的 [KitchenFeatureFlag.instance]（测试可注入）。
  final KitchenFeatureFlag? kitchenFlag;
  const PrivacySharingSettingsPage({
    super.key,
    required this.state,
    this.kitchenFlag,
  });

  @override
  State<PrivacySharingSettingsPage> createState() =>
      _PrivacySharingSettingsPageState();
}

class _PrivacySharingSettingsPageState
    extends State<PrivacySharingSettingsPage> {
  late final KitchenFeatureFlag _kitchenFlag;
  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _kitchenFlag = widget.kitchenFlag ?? KitchenFeatureFlag.instance;
    _kitchenFlag.addListener(_onKitchenFlagChanged);
    _kitchenFlag.ensureLoaded();
  }

  void _onKitchenFlagChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _kitchenFlag.removeListener(_onKitchenFlagChanged);
    super.dispose();
  }

  /// 批次 0.8：切换厨房显示开关，立即生效并持久化到本机。
  Future<void> _toggleKitchenFeature(bool value) async {
    final ok = await _kitchenFlag.setEnabled(value);
    if (!mounted) return;
    final String message;
    if (!ok) {
      message = '设置保存失败，已恢复默认显示厨房，请稍后重试';
    } else if (value) {
      message = '已重新显示厨房入口，可从「全部功能 › 家庭 › 家庭厨房」进入';
    } else {
      message = '已隐藏厨房入口，厨房数据与库存不会被删除，可随时重新开启';
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  Widget build(BuildContext context) {
    AppStateRegistry.current = s;
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[s, _kitchenFlag]),
      builder: (context, _) {
        return SettingsScaffold(
          title: '家庭共享与隐私',
          children: [
            const SettingsSectionLabel('家庭共享'),
            SettingsCard(
              children: [
                ListTile(
                  key: const ValueKey('profile_family_sharing_entry'),
                  leading: Icon(Icons.group_outlined, color: cs.primary),
                  title: const Text('家庭共享'),
                  subtitle: const Text('各模块的分享、首页展示与通知；按年收回足迹；家人共享账单'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => FamilySharingPage(state: s),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('进入「家庭共享」可管理三类共享开关：分享我新建的内容、在我的首页显示家庭共享动态、通知我，以及按年收回历史和家人共享账单。'),
            ),
            const SettingsSectionLabel('显示偏好'),
            SettingsCard(
              children: [
                SwitchListTile(
                  key: const ValueKey('profile_kitchen_feature_switch'),
                  secondary: Icon(Icons.kitchen_outlined, color: cs.primary),
                  title: const Text('显示厨房'),
                  subtitle: const Text('关闭后隐藏厨房入口，数据与库存不会被删除，可随时重新开启'),
                  value: _kitchenFlag.enabled,
                  onChanged: _toggleKitchenFeature,
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('厨房开关只影响本机入口显示，不会删除任何厨房、购物或库存数据，也不会停止已有提醒。'),
            ),
            const SettingsSectionLabel('隐私与敏感资料'),
            SettingsCard(
              children: [
                ListTile(
                  key: const ValueKey('profile_sensitive_docs_entry'),
                  leading: Icon(
                    Icons.verified_user_outlined,
                    color: cs.primary,
                  ),
                  title: const Text('证件与敏感资料保险箱'),
                  subtitle: const Text('证件号码、保单与敏感文件加密保存，仅本人可见'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => SensitiveDocsPage(
                        api: SensitiveDocsService(
                          baseUrl: s.serverUrl,
                          apiKey: s.apiKey,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}
