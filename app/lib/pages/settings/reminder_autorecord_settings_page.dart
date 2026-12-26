// v1.8 profile-slim：「提醒与自动记账」二级页。
//
// 承载原 ProfilePage 的：
//  - 自动记账健康横幅（AutoRecordHealthBanner）与安卓原生采集权限状态；
//  - 自动记账健康引导（key: profile_auto_record_health_entry → AutoRecordGuidePage）；
//  - 支付事件收件箱（key: profile_payment_inbox_entry → PaymentInboxPage）；
//  - 记账分类规则（key: profile_txn_rules_entry → TxnRulesPage）；
//  - 日常提醒与静默时段（本地通知排程）、使用情况访问 / 通知使用权授权引导。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/native_bridge.dart';
import '../../services/reminders.dart';
import '../../theme/tokens.dart';
import '../auto_record_guide_page.dart';
import '../payment_inbox_page.dart';
import '../txn_rules_page.dart';
import 'reminder_center_page.dart';
import 'settings_ui.dart';

class ReminderAutorecordSettingsPage extends StatefulWidget {
  final AppState state;
  const ReminderAutorecordSettingsPage({super.key, required this.state});

  @override
  State<ReminderAutorecordSettingsPage> createState() =>
      _ReminderAutorecordSettingsPageState();
}

class _ReminderAutorecordSettingsPageState
    extends State<ReminderAutorecordSettingsPage> {
  bool _hasUsagePerm = false;
  bool _hasNotifPerm = false;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _refreshPermissions();
  }

  Future<void> _refreshPermissions() async {
    final u = await NativeBridge.hasUsagePermission();
    final n = await NativeBridge.hasNotificationPermission();
    if (mounted) {
      setState(() {
        _hasUsagePerm = u;
        _hasNotifPerm = n;
      });
    }
  }

  Future<void> _configureReminders() async {
    final enabled = reminderTypes(s.memberSettings);
    final quiet = s.memberSettings?['quiet_hours']?.toString() ?? '22:00-08:00';
    final parts = quiet.split('-');
    int hour(String p, int fallback) =>
        (int.tryParse(p.split(':').first) ?? fallback).clamp(0, 23);
    int start = hour(parts.first, 22), end = hour(parts.last, 8);
    String label(int n) => "${n.toString().padLeft(2, '0')}:00";
    final save = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('日常提醒'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('同步后在本机安排。静默时段内的提醒顺延，系统省电可能造成延迟。用药和轮值每次排未来 30 天。'),
                for (final e in reminderLabels.entries)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(e.value),
                    value: enabled.contains(e.key),
                    onChanged: (v) => update(() {
                      if (v == true) {
                        enabled.add(e.key);
                      } else {
                        enabled.remove(e.key);
                      }
                    }),
                  ),
                const Text('静默时段（起止相同表示关闭）'),
                Wrap(
                  spacing: 12,
                  children: [
                    for (final first in [true, false])
                      DropdownButton<int>(
                        value: first ? start : end,
                        items: [
                          for (int i = 0; i < 24; i++)
                            DropdownMenuItem(value: i, child: Text(label(i))),
                        ],
                        onChanged: (v) => update(() {
                          if (first) {
                            start = v!;
                          } else {
                            end = v!;
                          }
                        }),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (save != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final ok = await s.saveReminders(
        enabled,
        '${label(start)}-${label(end)}',
      );
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            ok || enabled.isEmpty ? '提醒设置已保存' : '设置已保存，请允许 LifeOS 发送通知',
          ),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('提醒设置未完成：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        return SettingsScaffold(
          title: '提醒与自动记账',
          children: [
            // 自动记账健康提醒（仅在未开启 / 尚未捕获 / 超过 24 小时无捕获时出现，可关闭）
            const AutoRecordHealthBanner(),
            const SettingsSectionLabel('安卓原生自动采集'),
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '安卓原生自动采集',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新权限状态',
                      icon: const Icon(Icons.refresh, size: 18),
                      onPressed: _refreshPermissions,
                    ),
                  ],
                ),
                ListTile(
                  key: const ValueKey('profile_auto_record_health_entry'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.track_changes_outlined),
                  title: const Text('自动记账健康'),
                  subtitle: const Text('通知使用权、电池优化、自启动与最近捕获检查'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const AutoRecordGuidePage(),
                      ),
                    );
                    if (mounted) await _refreshPermissions();
                  },
                ),
                ListTile(
                  key: const ValueKey('profile_payment_inbox_entry'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.receipt_long_outlined),
                  title: const Text('支付事件收件箱'),
                  subtitle: const Text('红包待补金额、退款、转账与内部划转独立留痕'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const PaymentInboxPage(),
                    ),
                  ),
                ),
                ListTile(
                  key: const ValueKey('profile_txn_rules_entry'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.auto_fix_high_outlined),
                  title: const Text('记账分类规则'),
                  subtitle: const Text('商户或备注包含关键词即自动归类；先预览再应用到未分类交易'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => TxnRulesPage(),
                    ),
                  ),
                ),
                ListTile(
                  key: const ValueKey('profile_reminder_schedule_entry'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.notifications_outlined),
                  title: const Text('日常提醒与静默时段'),
                  subtitle: Text(
                    s.currentMember == null
                        ? '请先连接服务器'
                        : '已选择 ${reminderTypes(s.memberSettings).length} 类 · 在本机提醒',
                  ),
                  onTap: s.currentMember == null ? null : _configureReminders,
                  trailing: const Icon(Icons.chevron_right),
                ),
                ListTile(
                  key: const ValueKey('profile_reminder_center_entry'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.fact_check_outlined),
                  title: const Text('提醒中心 · 来源与关闭方式'),
                  subtitle: const Text('查看提醒来源、仅本机排程与最近同步时间'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ReminderCenterPage(state: s),
                    ),
                  ),
                ),
                // v2.0：低风险自动确认开关（默认开启；关闭后所有通知账单都进入待核对）。
                SwitchListTile(
                  key: const ValueKey('auto_confirm_payments_switch'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  secondary: const Icon(Icons.bolt_outlined),
                  title: const Text('低风险自动确认'),
                  subtitle: const Text('金额 < ¥50、分类高置信度且非首次商户时自动入账；其余仍需核对'),
                  value: s.autoConfirmPayments,
                  onChanged: (v) async {
                    await s.patchMemberSettings(
                      <String, dynamic>{'auto_confirm_payments': v},
                    );
                  },
                ),
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    _hasUsagePerm ? Icons.check_circle : Icons.warning_amber,
                    color: _hasUsagePerm ? kSuccess : kWarning,
                  ),
                  title: const Text('屏幕时长采集（使用情况访问）'),
                  subtitle: Text(_hasUsagePerm ? '已授权' : '未授权，点击前往开启'),
                  trailing: TextButton(
                    onPressed: () async {
                      await NativeBridge.openUsageSettings();
                      await _refreshPermissions();
                    },
                    child: const Text('去设置'),
                  ),
                ),
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    _hasNotifPerm ? Icons.check_circle : Icons.warning_amber,
                    color: _hasNotifPerm ? kSuccess : kWarning,
                  ),
                  title: const Text('微信/支付宝通知记账（本地解析）'),
                  subtitle: Text(
                    _hasNotifPerm ? '已授权，仅提取金额进入待确认队列' : '未授权，点击前往开启',
                  ),
                  trailing: TextButton(
                    onPressed: () async {
                      await NativeBridge.openNotificationSettings();
                      await _refreshPermissions();
                    },
                    child: const Text('去设置'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('通知使用权用于本地解析微信 / 支付宝支付通知，使用情况访问用于作息与屏幕统计；授权均在系统设置中完成，可随时撤回。'),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote(
                '权限状态：通知使用权${_hasNotifPerm ? '已授权' : '未授权'} · 使用情况访问${_hasUsagePerm ? '已授权' : '未授权'}',
              ),
            ),
          ],
        );
      },
    );
  }
}
