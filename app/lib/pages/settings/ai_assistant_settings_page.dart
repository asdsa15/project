// v1.8 profile-slim：「AI 助手与记忆」二级页。
//
// 承载：
//  - AI 助手设置（个人大模型 API Key → AiSettingsPage，key: profile_ai_settings_entry）；
//  - AI 人设与记忆（沿用 key: profile_persona_entry → PersonaSettingsPage）；
//  - 管理员可见的 LLM 路由占位入口（key: profile_v18_llm_admin）。第二波 ai-app 会创建
//    LlmAdminPage 并接线：宿主可通过 [onOpenLlmAdmin] 回调打开；未接线时给出占位提示。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../ai_settings_page.dart';
import '../home_preferences_page.dart' show AppStateRegistry;
import '../persona_settings_page.dart';
import 'settings_ui.dart';

class AiAssistantSettingsPage extends StatelessWidget {
  final AppState state;

  /// 管理员 LLM 路由面板的打开回调；缺省时点击占位入口只给出提示。
  final VoidCallback? onOpenLlmAdmin;

  const AiAssistantSettingsPage({
    super.key,
    required this.state,
    this.onOpenLlmAdmin,
  });

  @override
  Widget build(BuildContext context) {
    AppStateRegistry.current = state;
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final s = state;
        return SettingsScaffold(
          title: 'AI 助手与记忆',
          children: [
            const SettingsSectionLabel('助手与记忆'),
            SettingsCard(
              children: [
                ListTile(
                  key: const ValueKey('profile_ai_settings_entry'),
                  leading: Icon(Icons.auto_awesome_outlined, color: cs.primary),
                  title: const Text('AI 助手设置'),
                  subtitle: const Text('每个人可用自己的大模型 API Key'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => AiSettingsPage(client: s.client),
                    ),
                  ),
                ),
                ListTile(
                  key: const ValueKey('profile_persona_entry'),
                  leading: Icon(Icons.psychology_alt_outlined, color: cs.primary),
                  title: const Text('AI 人设与记忆'),
                  subtitle: const Text('调整助手性格、称呼与记忆边界，仅本人可见'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => PersonaSettingsPage(client: s.client),
                    ),
                  ),
                ),
              ],
            ),
            if (s.isAdmin) ...[
              const SettingsSectionLabel('管理员'),
              SettingsCard(
                children: [
                  ListTile(
                    key: const ValueKey('profile_v18_llm_admin'),
                    leading: Icon(Icons.route_outlined, color: cs.primary),
                    title: const Text('LLM 路由与管理员面板'),
                    subtitle: const Text('服务端模型路由、可用模型与共享 Key 统一管理'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      final open = onOpenLlmAdmin;
                      if (open != null) {
                        open();
                        return;
                      }
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(
                          const SnackBar(
                            content: Text('管理员 LLM 路由面板即将开放，可先在「AI 助手设置」中配置个人 Key'),
                          ),
                        );
                    },
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('AI 人设、显式记忆与个人 Key 仅对本人可见；设置后由你的账号独立生效，不影响家人。'),
            ),
          ],
        );
      },
    );
  }
}
