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
            const SettingsSectionLabel('隐私与数据边界说明'),
            const SettingsCard(
              children: [
                ListTile(
                  key: ValueKey('ai_privacy_cloud_chat'),
                  leading: Icon(Icons.cloud_outlined),
                  title: Text('云端聊天与数据范围'),
                  subtitle: Text(
                    '云端处理表示经发送前检查后的最少必要日常字段会离开家庭服务器（实际处理地域以所选模型供应商为准）。健康、证件与敏感保单永远不进入 AI。',
                  ),
                ),
                ListTile(
                  key: ValueKey('ai_privacy_memory'),
                  leading: Icon(Icons.memory_outlined),
                  title: Text('混合记忆提取'),
                  subtitle: Text(
                    '仅处理智能模式中本人授权消息；纯聊天不参与提取。低风险偏好可提示并撤销，中风险需批量确认，财务与情绪不自动归纳。关闭后停止新提取，已有记录可在记忆页单独清除。',
                  ),
                ),
                ListTile(
                  key: ValueKey('ai_privacy_insights_docs'),
                  leading: Icon(Icons.insights_outlined),
                  title: Text('数据洞察与日常文档'),
                  subtitle: Text(
                    '买菜节奏与续费洞察由家庭服务器本地 SQL 生成并带失效期；日常文档理解仅限允许的普通说明，排除证件、保单、病历与处方。',
                  ),
                ),
              ],
            ),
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
