import 'package:flutter/material.dart';
import '../services/app_state.dart';
import '../utils/time_format.dart';

class FamilyBoardPage extends StatefulWidget {
  final AppState state;
  const FamilyBoardPage({super.key, required this.state});

  @override
  State<FamilyBoardPage> createState() => _FamilyBoardPageState();
}

class _FamilyBoardPageState extends State<FamilyBoardPage> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _ctrl.text.trim();
    if (text.isEmpty) return;
    // 立即清空并乐观上屏，不等全量同步，也不拦下一条文字。
    _ctrl.clear();
    try {
      await widget.state.postFamilyMessage(text);
    } catch (e) {
      if (!mounted) return;
      if (_ctrl.text.trim().isEmpty) _ctrl.text = text;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('发送失败：$e')));
    }
  }

  Future<void> _togglePin(Map<String, dynamic> m) async {
    final s = widget.state;
    try {
      await s.togglePinMessage(m);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('置顶操作失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final myId = s.currentMember?['id']?.toString();

    return Scaffold(
      appBar: AppBar(
        title: const Text('家庭留言板'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: s.isSyncing ? null : () => s.syncAll(),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: s,
        builder: (context, _) => Column(
          children: [
            Expanded(
              child: s.messages.isEmpty
                  ? const Center(child: Text('还没有家庭留言，发一条给家人吧～'))
                  : RefreshIndicator(
                      onRefresh: s.syncAll,
                      child: ListView.builder(
                        padding: const EdgeInsets.all(12),
                        itemCount: s.messages.length,
                        itemBuilder: (_, i) {
                          final m = s.messages[i];
                          final isMine = m['owner_id']?.toString() == myId;
                          final pinned = m['is_pinned'] == 1;
                          final timeLabel = formatMessageTime(m['created_at']);
                          return Card(
                            color: pinned ? Theme.of(context).colorScheme.primaryContainer : null,
                            child: ListTile(
                              leading: CircleAvatar(
                                child: Text(
                                  (m['author_name']?.toString() ?? '家').substring(0, 1),
                                ),
                              ),
                              title: Row(
                                children: [
                                  Text(
                                    m['author_name']?.toString() ?? '家人',
                                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(timeLabel, style: const TextStyle(fontSize: 11, color: Colors.grey)),
                                  if (pinned) ...[
                                    const SizedBox(width: 6),
                                    const Icon(Icons.push_pin, size: 14),
                                  ],
                                ],
                              ),
                              subtitle: Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(m['content']?.toString() ?? ''),
                              ),
                              trailing: PopupMenuButton<String>(
                                onSelected: (act) async {
                                  if (act == 'pin') {
                                    await _togglePin(m);
                                  } else if (act == 'del') {
                                    await s.deleteItem('messages', m['id'].toString());
                                  }
                                },
                                itemBuilder: (_) => [
                                  PopupMenuItem(value: 'pin', child: Text(pinned ? '取消置顶' : '置顶留言')),
                                  if (isMine || s.isAdmin)
                                    const PopupMenuItem(value: 'del', child: Text('删除')),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
            ),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _ctrl,
                        minLines: 1,
                        maxLines: 3,
                        decoration: const InputDecoration(
                          hintText: '给家人留句话（买菜/提醒/日常沟通）…',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: s.isConfigured ? _send : null,
                      icon: const Icon(Icons.send, size: 18),
                      label: const Text('发送'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
