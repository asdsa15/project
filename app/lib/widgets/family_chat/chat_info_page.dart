import 'dart:io';

import 'package:flutter/material.dart';

import '../../pages/settings/reminder_autorecord_settings_page.dart';
import '../../services/app_state.dart';
import '../../services/reminders.dart';

/// 聊天信息页里「可见消息」的口径：有 id、不是本机待发占位、未被软删。
/// 与服务端返回的可见性保持一致：被删除 / 过期 / 无权查看的行不会出现在
/// 当前 [AppState.messages] 中，因此也不会进入成员、置顶或媒体列表。
bool chatInfoRowVisible(Map<String, dynamic> m) {
  final id = (m['id'] ?? '').toString().trim();
  if (id.isEmpty) return false;
  if (m['_local_pending'] == true) return false;
  if (m['deleted_at'] != null || m['_deleted'] == true) return false;
  return true;
}

DateTime? _pinnedAt(Map<String, dynamic> m) {
  final raw = (m['pinned_at'] ?? '').toString().trim();
  final parsed = raw.isEmpty ? null : DateTime.tryParse(raw);
  if (parsed != null) return parsed;
  final created = (m['created_at'] ?? '').toString().trim();
  return created.isEmpty ? null : DateTime.tryParse(created);
}

/// 置顶消息：只取当前已加载且可见的行，按置顶时间倒序（缺省按创建时间）。
List<Map<String, dynamic>> chatInfoPinnedMessages(
  List<Map<String, dynamic>> messages,
) {
  final out = messages
      .where((m) => chatInfoRowVisible(m) && m['is_pinned'] == 1)
      .toList(growable: false);
  final sorted = [...out]..sort((a, b) {
      final ta = _pinnedAt(a)?.millisecondsSinceEpoch ?? 0;
      final tb = _pinnedAt(b)?.millisecondsSinceEpoch ?? 0;
      return tb.compareTo(ta);
    });
  return sorted;
}

/// 共享图片：只取当前已加载且可见、带远端图片地址或本机图片引用的消息，最新在前。
///
/// 仅代表「本机已加载的消息」，不是服务端媒体分页；未加载的历史图片不会出现在这里。
List<Map<String, dynamic>> chatInfoImageMessages(
  List<Map<String, dynamic>> messages,
) {
  final out = <Map<String, dynamic>>[];
  for (final m in messages.reversed) {
    if (!chatInfoRowVisible(m)) continue;
    final url = (m['image_url'] ?? '').toString().trim();
    final local = (m['_local_media_path'] ?? '').toString().trim();
    if (url.isNotEmpty || local.isNotEmpty) out.add(m);
  }
  return out;
}

/// 成员列表去重（按 id），仅用于只读展示。
List<Map<String, dynamic>> chatInfoMembers(
  List<Map<String, dynamic>> members,
) {
  final seen = <String>{};
  final out = <Map<String, dynamic>>[];
  for (final m in members) {
    final id = (m['id'] ?? '').toString().trim();
    if (id.isNotEmpty && !seen.add(id)) continue;
    out.add(m);
  }
  return out;
}

/// 聊天信息：成员（只读）、置顶消息、共享图片（仅已加载）、提醒设置（本机）。
///
/// 通过 `Navigator.push<String>` 打开；点按置顶消息或图片时 pop 对应消息 id，
/// 由聊天页在原聊天内定位并高亮（不重新压入聊天页）。
class ChatInfoPage extends StatelessWidget {
  const ChatInfoPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final members = chatInfoMembers(state.familyMembers);
    final pinned = chatInfoPinnedMessages(state.messages);
    final images = chatInfoImageMessages(state.messages);
    return Scaffold(
      appBar: AppBar(title: const Text('聊天信息')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              key: const Key('chat_info_list'),
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              children: [
                _section(
                  context,
                  key: const Key('chat_info_members'),
                  title: '家庭成员',
                  subtitle: '仅展示当前成员，成员管理请前往「账号与家庭成员管理」',
                  children: members.isEmpty
                      ? [
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: Text(
                              '暂无可展示的家庭成员，请先在同步中心同步。',
                              key: const Key('chat_info_members_empty'),
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ]
                      : [
                          for (final m in members)
                            _memberTile(context, m),
                        ],
                ),
                _section(
                  context,
                  key: const Key('chat_info_pinned'),
                  title: '置顶消息',
                  subtitle: '点按可回到聊天中查看原消息',
                  children: pinned.isEmpty
                      ? [
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: Text(
                              '暂无置顶消息。在聊天中长按任意消息，选择「置顶」即可。',
                              key: const Key('chat_info_pinned_empty'),
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ]
                      : [
                          for (final m in pinned) _pinnedTile(context, m),
                        ],
                ),
                _section(
                  context,
                  key: const Key('chat_info_media'),
                  title: '已加载的图片',
                  subtitle: '仅展示当前已加载消息中的图片（含本机待传图片引用），'
                      '不包含尚未加载的历史图片，也不是服务端媒体分页。',
                  children: images.isEmpty
                      ? [
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: Text(
                              '当前已加载的消息里还没有图片。',
                              key: const Key('chat_info_media_empty'),
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ]
                      : [
                          GridView.count(
                            key: const Key('chat_info_media_grid'),
                            crossAxisCount: 3,
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            mainAxisSpacing: 6,
                            crossAxisSpacing: 6,
                            children: [
                              for (final m in images) _mediaTile(context, m),
                            ],
                          ),
                        ],
                ),
                _reminderSection(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------- 成员（只读） ----------

  Widget _memberTile(BuildContext context, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final id = (m['id'] ?? '').toString().trim();
    final name = (m['name'] ?? '').toString().trim();
    final display = name.isEmpty ? '家人' : name;
    final isAdmin = m['role'] == 'admin';
    final isMe = id.isNotEmpty && id == state.currentMember?['id']?.toString();
    return ListTile(
      key: ValueKey('chat_info_member_$id'),
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 6),
      leading: CircleAvatar(
        radius: 16,
        child: Text(String.fromCharCode(display.runes.first)),
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              display,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14),
            ),
          ),
          if (isMe) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '我',
                style: TextStyle(fontSize: 11, color: cs.onPrimaryContainer),
              ),
            ),
          ],
        ],
      ),
      subtitle: Text(
        isAdmin ? '管理员 · 只读' : '家庭成员 · 只读',
        style: const TextStyle(fontSize: 12),
      ),
    );
  }

  // ---------- 置顶 ----------

  Widget _pinnedTile(BuildContext context, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final id = (m['id'] ?? '').toString();
    final body = _summary(m);
    return ListTile(
      key: ValueKey('chat_info_pinned_$id'),
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 6),
      leading: Icon(Icons.push_pin_outlined, size: 18, color: cs.primary),
      title: Text(
        '${_authorName(m)}：$body',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 13),
      ),
      trailing: Icon(Icons.my_location, size: 16, color: cs.onSurfaceVariant),
      onTap: () => Navigator.of(context).pop(id),
    );
  }

  // ---------- 图片 ----------

  Widget _mediaTile(BuildContext context, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final id = (m['id'] ?? '').toString();
    final url = (m['image_url'] ?? '').toString().trim();
    final local = (m['_local_media_path'] ?? '').toString().trim();
    final hasLocal = local.isNotEmpty && File(local).existsSync();
    Widget broken(BuildContext c, Object e, StackTrace? st) => ColoredBox(
          color: cs.surfaceContainerHighest,
          child: Center(
            child: Icon(
              Icons.broken_image_outlined,
              color: cs.onSurfaceVariant,
              size: 26,
            ),
          ),
        );
    Widget image;
    if (hasLocal) {
      image = Image.file(File(local), fit: BoxFit.cover, errorBuilder: broken);
    } else if (url.isNotEmpty) {
      image = Image.network(
        state.client.fullUrl(url),
        headers: state.client.authHeaders,
        fit: BoxFit.cover,
        errorBuilder: broken,
      );
    } else {
      image = broken(context, StateError('missing image'), null);
    }
    return Semantics(
      button: true,
      label: '查看 ${_authorName(m)} 发送的图片',
      child: Material(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('chat_info_media_$id'),
          onTap: () => Navigator.of(context).pop(id),
          child: image,
        ),
      ),
    );
  }

  // ---------- 提醒设置（本机已有设置，只读摘要 + 入口） ----------

  Widget _reminderSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final settings = state.memberSettings;
    final enabled = reminderTypes(settings);
    final quiet = (settings?['quiet_hours'] ?? '22:00-08:00').toString().trim();
    final names = reminderLabels.entries
        .where((e) => enabled.contains(e.key))
        .map((e) => e.value)
        .toList(growable: false);
    return _section(
      context,
      key: const Key('chat_info_reminders'),
      title: '提醒设置',
      subtitle: '以下为本机已有的日常提醒设置，不是聊天通知开关',
      children: [
        ListTile(
          key: const Key('chat_info_reminder_summary'),
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 6),
          leading: Icon(
            names.isEmpty
                ? Icons.notifications_off_outlined
                : Icons.notifications_active_outlined,
            size: 20,
            color: cs.primary,
          ),
          title: Text(
            names.isEmpty ? '日常提醒：未开启' : '日常提醒：已开启 ${names.length} 项',
            style: const TextStyle(fontSize: 14),
          ),
          subtitle: Text(
            names.isEmpty ? '当前未开启日常提醒' : names.join('、'),
            style: const TextStyle(fontSize: 12),
          ),
        ),
        ListTile(
          key: const Key('chat_info_reminder_quiet'),
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 6),
          leading: Icon(
            Icons.do_not_disturb_on_outlined,
            size: 20,
            color: cs.primary,
          ),
          title: const Text('静默时段', style: TextStyle(fontSize: 14)),
          subtitle: Text(
            quiet.isEmpty ? '22:00-08:00' : quiet,
            style: const TextStyle(fontSize: 12),
          ),
        ),
        const Divider(height: 1),
        ListTile(
          key: const Key('chat_info_reminder_settings'),
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 6),
          leading: Icon(Icons.tune, size: 20, color: cs.primary),
          title: const Text('调整日常提醒与静默时段', style: TextStyle(fontSize: 14)),
          trailing: Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => ReminderAutorecordSettingsPage(state: state),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 6, 6, 4),
          child: Text(
            '以上仅影响本机日常提醒的排程；家庭聊天暂不支持会话级免打扰，'
            '因此这里不提供免打扰开关。',
            key: const Key('chat_info_reminder_note'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  // ---------- 通用 ----------

  Widget _section(
    BuildContext context, {
    required Key key,
    required String title,
    String? subtitle,
    required List<Widget> children,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        key: key,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Card(
            margin: EdgeInsets.zero,
            elevation: 0,
            color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(children: children),
            ),
          ),
        ],
      ),
    );
  }

  String _authorName(Map<String, dynamic> m) {
    final direct = (m['author_name'] ?? '').toString().trim();
    if (direct.isNotEmpty) return direct;
    final ownerId = (m['owner_id'] ?? '').toString().trim();
    for (final member in state.familyMembers) {
      if ((member['id'] ?? '').toString().trim() == ownerId) {
        final name = (member['name'] ?? '').toString().trim();
        if (name.isNotEmpty) return name;
      }
    }
    return '家人';
  }

  String _summary(Map<String, dynamic> m) {
    final text = (m['content'] ?? '').toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isNotEmpty) return text;
    final hasImage = (m['image_url'] ?? '').toString().trim().isNotEmpty ||
        (m['_local_media_path'] ?? '').toString().trim().isNotEmpty;
    return hasImage ? '[图片]' : '（无文字内容）';
  }
}
