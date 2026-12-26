// §5.1「我的 · 怎么找和怎么管」：提醒中心（只读）。
//
// 回答四个问题：某项提醒从哪来、是否仅本机、最后同步时间、如何关闭。
// 仅根据 AppState 与当前时间计算（与 scheduleReminders 共用 AppState.buildReminderPlan），
// 不调用原生、不发请求、不修改设置；开关与静音时段由 ReminderAutorecordSettingsPage 管理。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/reminder_center_model.dart';
import 'reminder_autorecord_settings_page.dart';
import 'settings_ui.dart';

class ReminderCenterPage extends StatelessWidget {
  final AppState state;

  /// 仅用于测试固定“现在”；生产环境为 null，取系统当前时间。
  final DateTime? now;

  const ReminderCenterPage({super.key, required this.state, this.now});

  Future<void> _openReminderSettings(BuildContext context) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ReminderAutorecordSettingsPage(state: state),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final model = ReminderCenterModel.fromState(state, now: now);
        return SettingsScaffold(
          title: '提醒中心',
          bodyKey: const ValueKey('reminder_center_body'),
          children: [
            _IntroCard(model: model),
            const SettingsSectionLabel('当前排程概览'),
            _SummaryCard(model: model),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('reminder_center_manage_button'),
                onPressed: () => _openReminderSettings(context),
                icon: const Icon(Icons.tune, size: 18),
                label: const Text('管理提醒开关'),
              ),
            ),
            const SizedBox(height: 4),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('进入「日常提醒与静默时段」调整提醒分类开关与安静时段；保存后会重新在本机排程。'),
            ),
            if (!model.hasSavedPrefs) ...[
              const SizedBox(height: 10),
              const _NoticeCard(
                icon: Icons.info_outline,
                title: '尚未保存提醒设置',
                lines: [
                  '当前显示的是按现有设置与数据计算的计划。如从未保存过提醒设置，请先点「管理提醒开关」保存一次，计划才会写入本机系统通知。',
                ],
              ),
            ],
            if (!model.hasEnabledTypes) ...[
              const SettingsSectionLabel('尚未开启提醒类型'),
              _EmptyEnabledCard(
                hasPendingReviewPlan: model.rows.any(
                  (row) => row.kind == pendingReviewKind,
                ),
                onManage: () => _openReminderSettings(context),
              ),
            ],
            const SettingsSectionLabel('最近同步'),
            _LastSyncCard(model: model),
            SettingsSectionLabel(
              model.groups.isEmpty ? '按来源查看' : '按来源查看（${model.groups.length}）',
            ),
            if (model.groups.isEmpty)
              const _NoticeCard(
                key: ValueKey('reminder_center_no_plan'),
                icon: Icons.notifications_off_outlined,
                title: '未来暂无计划提醒',
                lines: ['开启提醒类型，或在待办、用药、快递、待核对账单等数据中加入可排程内容后，这里会列出未来的本机提醒。'],
              )
            else
              for (final group in model.groups) ...[
                _SourceGroupCard(group: group),
                const SizedBox(height: 8),
              ],
            const SizedBox(height: 4),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('本页只读，不会修改提醒设置，也不会向服务器写入数据。提醒内容仅用于本机通知排程展示。'),
            ),
          ],
        );
      },
    );
  }
}

class _IntroCard extends StatelessWidget {
  const _IntroCard({required this.model});

  final ReminderCenterModel model;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return SettingsCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      children: [
        Text(
          '这些提醒从哪里来',
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        const SettingsNote('本页按来源列出：按当前提醒设置与已同步数据计算的未来本机提醒计划。它只读展示，不会主动发通知。'),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.phone_android_outlined, size: 18, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                ReminderCenterRow.localOnlyText,
                key: const ValueKey('reminder_center_local_only'),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.4,
                  fontWeight: FontWeight.w600,
                  color: cs.primary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const SettingsNote('当前通道只有本机系统通知：提醒由本机排程，服务器不会主动推送；系统省电策略或通知权限可能影响送达。'),
      ],
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.model});

  final ReminderCenterModel model;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SettingsCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      children: [
        Wrap(
          spacing: 20,
          runSpacing: 12,
          children: [
            _Stat(
              label: '已开启类型',
              value: '${model.enabledTypeCount} / ${model.totalTypeCount} 类',
              valueKey: const ValueKey('reminder_center_enabled_types'),
            ),
            _Stat(
              label: '计划提醒',
              value: '${model.plannedCount} 条',
              valueKey: const ValueKey('reminder_center_planned_count'),
            ),
            _Stat(
              label: '安静时段',
              value: model.quietHoursLabel,
              valueKey: const ValueKey('reminder_center_quiet_hours'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Divider(
          height: 1,
          thickness: 0.6,
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
        ),
        const SizedBox(height: 10),
        Text(
          '下一条提醒',
          style: TextStyle(
            fontSize: 12,
            height: 1.25,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          model.nextLabel ?? '未来暂无计划提醒',
          key: const ValueKey('reminder_center_next'),
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        SettingsNote('安静时段内的普通提醒会顺延到时段结束；已顺延的条目会在下方标注。'),
      ],
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({
    required this.label,
    required this.value,
    required this.valueKey,
  });

  final String label;
  final String value;
  final Key valueKey;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            height: 1.25,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          key: valueKey,
          style: const TextStyle(
            fontSize: 15,
            height: 1.3,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }
}

class _EmptyEnabledCard extends StatelessWidget {
  const _EmptyEnabledCard({
    required this.hasPendingReviewPlan,
    required this.onManage,
  });

  final bool hasPendingReviewPlan;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SettingsCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      children: [
        Text(
          '还没有开启任何提醒类型',
          key: const ValueKey('reminder_center_empty_state'),
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        const SettingsNote(
          '7 个提醒分类全部处于关闭状态，关闭的分类不会在本机排程。前往「日常提醒与静默时段」勾选想接收的类型并保存即可开启。',
        ),
        const SizedBox(height: 4),
        SettingsNote(
          hasPendingReviewPlan
              ? '待核对账单提醒独立于分类开关，目前仍有待核对账单；保存提醒设置后，它仍会按计划在本机排程，处理完所有待核对账单后自动停止。'
              : '待核对账单提醒独立于分类开关：保存提醒设置后，一旦存在待核对账单，仍会排程每日核对提醒。',
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          key: const ValueKey('reminder_center_empty_action'),
          onPressed: onManage,
          icon: const Icon(Icons.tune, size: 18),
          label: const Text('去开启提醒类型'),
        ),
      ],
    );
  }
}

class _LastSyncCard extends StatelessWidget {
  const _LastSyncCard({required this.model});

  final ReminderCenterModel model;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SettingsCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      children: [
        Row(
          children: [
            Icon(
              Icons.sync_outlined,
              size: 18,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '最近同步：${model.lastSyncLabel}',
                key: const ValueKey('reminder_center_last_sync'),
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        const SettingsNote(
          '同步时间指提醒所依据的数据与成员设置最近一次成功同步到本机的时间；本机通知排程本身不会上报服务器，也不代表通知已送达。',
        ),
        const SizedBox(height: 4),
        SettingsNote('配置归属：${model.provenance}'),
      ],
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    super.key,
    required this.icon,
    required this.title,
    required this.lines,
  });

  final IconData icon;
  final String title;
  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SettingsCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        for (final line in lines) ...[
          const SizedBox(height: 6),
          SettingsNote(line),
        ],
      ],
    );
  }
}

class _SourceGroupCard extends StatelessWidget {
  const _SourceGroupCard({required this.group});

  final ReminderCenterGroup group;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Card(
      key: ValueKey('reminder_center_group_${group.kind}'),
      margin: EdgeInsets.zero,
      elevation: 0,
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    group.sourceTitle,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                _StatusBadge(
                  label: group.statusLabel,
                  enabled: group.enabled,
                  automatic: group.enabled && !group.controlledBySwitch,
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (!group.enabled)
              const SettingsNote('已关闭，不会在本机排程。')
            else if (group.enabledButEmpty)
              Padding(
                key: ValueKey('reminder_center_empty_${group.kind}'),
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: const SettingsNote(
                  '已开启，但当前没有可排程的项目（未来 30 天内无到期或待处理内容）。',
                ),
              )
            else
              for (var i = 0; i < group.rows.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 14,
                    thickness: 0.6,
                    color: cs.outlineVariant.withValues(alpha: 0.4),
                  ),
                _ReminderEntry(row: group.rows[i]),
              ],
            const SizedBox(height: 8),
            SettingsNote(group.offHint),
            if (group.rows.isNotEmpty) ...[
              const SizedBox(height: 4),
              SettingsNote(
                '来源：${group.rows.first.provenance} · ${ReminderCenterRow.localOnlyText}',
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({
    required this.label,
    required this.enabled,
    required this.automatic,
  });

  final String label;
  final bool enabled;
  final bool automatic;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = !enabled
        ? cs.onSurfaceVariant
        : (automatic ? cs.tertiary : cs.primary);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          height: 1.2,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _ReminderEntry extends StatelessWidget {
  const _ReminderEntry({required this.row});

  final ReminderCenterRow row;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('reminder_center_row_${row.key}'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.schedule_outlined, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  row.scheduledLabel,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
              ),
            ],
          ),
          if (row.shiftedByQuietHours)
            Padding(
              padding: const EdgeInsets.only(left: 22, top: 2),
              child: Text(
                '在安静时段内，已顺延至 ${row.scheduledClockLabel}',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.3,
                  color: cs.tertiary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.only(left: 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (row.title.isNotEmpty && row.title != row.sourceTitle)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      row.title,
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1.3,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                Text(
                  row.body,
                  style: const TextStyle(fontSize: 14, height: 1.35),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
