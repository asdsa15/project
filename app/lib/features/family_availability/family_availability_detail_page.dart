// ignore_for_file: deprecated_member_use
// 家庭空闲（E1）· 约定详情：候选时段、确认邀请、参与人忙闲（只读忙/闲）。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import 'family_availability_support.dart';

class FamilyAvailabilityDetailPage extends StatefulWidget {
  const FamilyAvailabilityDetailPage({
    super.key,
    required this.state,
    required this.pollId,
  });

  final AppState state;
  final String pollId;

  @override
  State<FamilyAvailabilityDetailPage> createState() =>
      _FamilyAvailabilityDetailPageState();
}

class _FamilyAvailabilityDetailPageState
    extends State<FamilyAvailabilityDetailPage> {
  late final FamilyAvailabilityApi _api = FamilyAvailabilityApi(widget.state);

  FaPollDetail? _detail;
  bool _loading = true;
  String? _error;
  String? _busyAction;

  bool get _busy => _busyAction != null;

  String get _myId =>
      widget.state.currentMember?['id']?.toString().trim() ?? '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool showSpinner = false}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final detail = await _api.getPoll(widget.pollId);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = faErrorText(e);
      });
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 同一时刻只允许一个写操作；执行后无论成败都重新拉取详情（权威状态）。
  Future<void> _run(String actionKey, Future<String?> Function() action) async {
    if (_busy) return;
    setState(() => _busyAction = actionKey);
    String? message;
    try {
      message = await action();
    } catch (e) {
      message = faErrorText(e);
    }
    FaPollDetail? fresh;
    try {
      fresh = await _api.getPoll(widget.pollId);
    } catch (_) {
      fresh = null;
    }
    if (!mounted) return;
    setState(() {
      _busyAction = null;
      if (fresh != null) {
        _detail = fresh;
        _error = null;
      }
    });
    final text = message?.trim() ?? '';
    if (text.isNotEmpty) _toast(text);
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String confirmLabel,
  }) async {
    final cs = Theme.of(context).colorScheme;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('再想想'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: cs.error,
              foregroundColor: cs.onError,
            ),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return result == true;
  }

  Future<void> _propose() async {
    if (_busy) return;
    await _run('propose', () async {
      final outcome = await _api.propose(widget.pollId);
      if (outcome.candidateCount <= 0) {
        if (outcome.unknownParticipantCount > 0) {
          return '有 ${outcome.unknownParticipantCount} 位已同意成员的占用资料不完整（例如所选课程缺少节假日安排），暂时不能计算共同空闲';
        }
        return '已同意的成员暂时没有共同空闲时段，可以放宽日期、时长或每日时段后重试';
      }
      return '找到 ${outcome.candidateCount} 个共同空闲时段';
    });
  }

  Future<void> _choose(FaSlot slot) async {
    if (_busy) return;
    final ok = await _confirm(
      title: '选定这个时段？',
      message:
          '将向所有参与成员发送确认邀请：\n${slot.dateTimeLabel}\n\n邀请中只会包含日期与时间，不会包含任何班次详情。',
      confirmLabel: '选定并邀请',
    );
    if (!ok || !mounted || _busy) return;
    await _run('choose', () async {
      await _api.chooseSlot(widget.pollId, slot.id);
      return '已选定时段并发送确认邀请';
    });
  }

  Future<void> _cancelSlot(String slotId) async {
    if (_busy) return;
    final ok = await _confirm(
      title: '取消这个时段？',
      message: '取消后已发出的确认会失效，约定回到“征集中”，可以重新计算或选择其他时段。',
      confirmLabel: '取消该时段',
    );
    if (!ok || !mounted || _busy) return;
    await _run('cancel-slot', () async {
      await _api.cancelSlot(widget.pollId, slotId);
      return '已取消该时段';
    });
  }

  Future<void> _cancelPoll() async {
    if (_busy) return;
    final ok = await _confirm(
      title: '取消整个约定？',
      message: '取消后所有参与者都无法再确认这个约定，且不能恢复。',
      confirmLabel: '取消约定',
    );
    if (!ok || !mounted || _busy) return;
    await _run('cancel-poll', () async {
      await _api.cancelPoll(widget.pollId);
      return '已取消这次约定';
    });
  }

  Future<void> _respond(String invitationId, String action) async {
    if (_busy) return;
    await _run('respond', () async {
      await _api.respond(invitationId, action);
      return action == 'accept' ? '已确认参加' : '已拒绝该时段';
    });
  }

  /// 同意 / 撤回参与，以及本人选用是否合并课程、家庭日程占用。
  Future<void> _setConsent({
    required bool grant,
    bool? shareCourses,
    bool? shareEvents,
  }) async {
    if (_busy) return;
    if (!grant) {
      final ok = await _confirm(
        title: '撤回参与同意？',
        message: '撤回后你的忙闲不再计入共同空闲，已有确认会显示为“需重新确认”，等待邀请也无法直接接受。你仍然可以随时重新同意。',
        confirmLabel: '撤回同意',
      );
      if (!ok || !mounted || _busy) return;
    }
    final updatingShares =
        grant && (shareCourses != null || shareEvents != null);
    await _run('consent', () async {
      await _api.setConsent(
        widget.pollId,
        grant: grant,
        shareCourses: shareCourses,
        shareEvents: shareEvents,
      );
      if (!grant) return '已撤回参与同意';
      return updatingShares ? '已更新共享范围' : '已同意参与';
    });
  }

  String _memberName(FaPollDetail? detail, String memberId) {
    final id = memberId.trim();
    if (id.isEmpty) return '';
    final fromDetail = detail?.memberById(id);
    if (fromDetail != null && fromDetail.name.trim().isNotEmpty) {
      return fromDetail.displayName;
    }
    final cur = widget.state.currentMember;
    if (cur != null && (cur['id']?.toString().trim() ?? '') == id) {
      final n = (cur['name']?.toString() ?? '').trim();
      if (n.isNotEmpty) return n;
    }
    for (final member in widget.state.familyMembers) {
      if ((member['id']?.toString().trim() ?? '') == id) {
        final n = (member['name']?.toString() ?? '').trim();
        if (n.isNotEmpty) return n;
      }
    }
    return '家人';
  }

  /// 我的邀请：受邀人直接看 `my_invitation`；发起人若同时也是参与者，从邀请列表中按自己的成员 ID 查找。
  FaInvitation? _myInvitation(FaPollDetail detail) {
    final selected = detail.selected;
    if (selected == null) return null;
    final direct = selected.myInvitation;
    if (direct != null) return direct;
    if (_myId.isEmpty) return null;
    for (final inv in selected.invitations) {
      if (inv.memberId == _myId) return inv;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    final canCancelPoll =
        detail != null && detail.poll.isCreator && !detail.poll.isCancelled;
    return Scaffold(
      appBar: AppBar(
        title: const Text('空闲约定'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            onPressed: _busy ? null : () => _load(showSpinner: true),
            icon: const Icon(Icons.refresh_rounded),
          ),
          if (canCancelPoll)
            PopupMenuButton<String>(
              tooltip: '更多',
              enabled: !_busy,
              onSelected: (value) {
                if (value == 'cancel-poll') _cancelPoll();
              },
              itemBuilder: (context) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'cancel-poll',
                  child: Row(
                    children: <Widget>[
                      const Icon(
                        Icons.event_busy_rounded,
                        size: 18,
                        color: kDanger,
                      ),
                      const SizedBox(width: 8),
                      const Text('取消约定', style: TextStyle(color: kDanger)),
                    ],
                  ),
                ),
              ],
            ),
        ],
      ),
      body: Stack(
        children: <Widget>[
          RefreshIndicator(
            onRefresh: () => _load(),
            child: _buildBody(context),
          ),
          if (_busy)
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: LinearProgressIndicator(
                minHeight: 3,
                backgroundColor: Colors.transparent,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final detail = _detail;
    if (detail == null) {
      if (_loading) {
        return const Center(child: CircularProgressIndicator());
      }
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 110, 16, 32),
        children: <Widget>[
          FaErrorView(
            message: _error ?? '加载失败',
            onRetry: () => _load(showSpinner: true),
          ),
        ],
      );
    }
    final cs = Theme.of(context).colorScheme;
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 40),
      children: <Widget>[
        if (_error != null) ...<Widget>[
          FaCard(
            padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '刷新失败：$_error',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: cs.error, height: 1.4),
                  ),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _load(showSpinner: true),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        ..._buildSections(context, detail),
      ],
    );
  }

  List<Widget> _buildSections(BuildContext context, FaPollDetail detail) {
    final poll = detail.poll;
    final selected = detail.selected;
    final mine = _myInvitation(detail);
    final myMember = detail.memberById(_myId);
    final children = <Widget>[];

    children.add(_buildHeader(context, detail));
    children.add(const SizedBox(height: 12));

    if (poll.isCancelled) {
      children.add(
        const FaNotice(
          icon: Icons.event_busy_rounded,
          color: Color(0xFF8A8F98),
          text: '这次约定已取消，不再收集确认。',
        ),
      );
      children.add(const SizedBox(height: 12));
    }

    if (myMember != null && myMember.participant) {
      children.add(_buildMyConsent(context, detail, myMember));
      children.add(const SizedBox(height: 12));
    } else if (poll.isCreator) {
      children.add(
        const FaNotice(
          icon: Icons.info_outline_rounded,
          text: '你不是本次约定的参与成员，只查看共同空闲并选定时段；你的日程不会被计入。',
        ),
      );
      children.add(const SizedBox(height: 12));
    }

    final intersection = detail.intersection;
    if (intersection != null) {
      children.add(_buildIntersection(context, detail, intersection));
      children.add(const SizedBox(height: 12));
    }

    if (selected != null && mine != null) {
      children.add(_buildMyInvitation(context, selected, mine));
      children.add(const SizedBox(height: 12));
    }

    if (poll.isCreator && poll.isOpen) {
      children.addAll(_buildCreatorCandidates(context, detail));
      children.add(const SizedBox(height: 12));
    }

    if (poll.isCreator && selected != null) {
      children.add(_buildSelectedSlot(context, selected));
      children.add(const SizedBox(height: 12));
      children.add(_buildInvitationProgress(context, detail, selected));
      children.add(const SizedBox(height: 12));
    }

    if (!poll.isCreator && selected == null && !poll.isCancelled) {
      children.add(
        const FaNotice(
          icon: Icons.hourglass_top_rounded,
          color: kMist,
          text: '发起人还在挑选时间。选定时段后会生成你的确认邀请，请稍后下拉刷新查看。',
        ),
      );
      children.add(const SizedBox(height: 12));
    }

    children.add(_buildMembers(context, detail.members));
    return children;
  }

  Widget _metaRow(BuildContext context, IconData icon, String text) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 16, color: cs.onSurfaceVariant),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: cs.onSurfaceVariant, height: 1.35),
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(BuildContext context, FaPollDetail detail) {
    final poll = detail.poll;
    final theme = Theme.of(context);
    final creator = _memberName(detail, poll.creatorId);
    final roleLabel = poll.isCreator ? '我发起的' : '邀请我的';
    final creatorPart = creator.isEmpty
        ? ''
        : poll.creatorId == _myId
        ? ' · 发起人 我'
        : ' · 发起人 $creator';
    return FaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  poll.displayTitle,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                    height: 1.25,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FaStatusChip(
                label: faPollStatusLabel(poll.status),
                color: faPollStatusColor(poll.status),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _metaRow(
            context,
            Icons.date_range_rounded,
            '${poll.dateFrom} 至 ${poll.dateTo}',
          ),
          const SizedBox(height: 6),
          _metaRow(
            context,
            Icons.timelapse_rounded,
            '每次 ${faDuration(poll.durationMinutes)} · 每日 ${faWindowLabel(poll.earliestTime, poll.latestTime)}',
          ),
          const SizedBox(height: 6),
          _metaRow(
            context,
            Icons.group_outlined,
            '${poll.participantCount} 位参与 · $roleLabel$creatorPart',
          ),
        ],
      ),
    );
  }

  Widget _buildMyConsent(
    BuildContext context,
    FaPollDetail detail,
    FaMemberAvailability me,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final status = me.consentStatus;
    final granted = status == 'granted';
    final inactive = status == 'inactive';
    final cancelled = detail.poll.isCancelled;
    final canEdit = !cancelled && !inactive;
    final String explanation;
    switch (status) {
      case 'granted':
        explanation = '你已同意参与：你的忙闲会计入共同空闲。默认只共享忙 / 空闲时段，不展示任何班次名称、单位或备注。';
        break;
      case 'pending':
        explanation = '只有你本人同意后，你的忙闲才会计入共同空闲；发起人无法替你同意，也不会提前看到你的任何日程。';
        break;
      case 'revoked':
        explanation = '你已撤回参与同意，当前不会计入共同空闲；已有的确认会失效并等待你重新确认。';
        break;
      case 'inactive':
        explanation = '你的账号已停用，暂时不能参与这次共同空闲。';
        break;
      default:
        explanation = '请先确认是否同意参与这次共同空闲。';
    }
    return FaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.privacy_tip_outlined, size: 20, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '我的参与与共享',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              FaStatusChip(
                label: faConsentStatusLabel(status),
                color: faConsentStatusColor(status),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            explanation,
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
          ),
          if (cancelled)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '约定已取消，不能再更改参与设置。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            )
          else if (canEdit && !granted) ...<Widget>[
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : () => _setConsent(grant: true),
              icon: const Icon(Icons.how_to_reg_rounded, size: 18),
              label: Text(status == 'revoked' ? '重新同意参与' : '同意参与'),
            ),
          ] else if (canEdit && granted) ...<Widget>[
            const Divider(height: 24),
            Text(
              '可选：只合并你本人选用的占用',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('合并我选用的课程'),
              subtitle: const Text('按工作日与节假日调休计算；节假日资料不全时显示未知'),
              value: me.shareCourses,
              onChanged: _busy
                  ? null
                  : (value) => _setConsent(
                      grant: true,
                      shareCourses: value,
                      shareEvents: me.shareEvents,
                    ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('合并我的家庭日程'),
              subtitle: const Text('只合并日期为全天忙碌；不展示日程名称、地点或备注'),
              value: me.shareEvents,
              onChanged: _busy
                  ? null
                  : (value) => _setConsent(
                      grant: true,
                      shareCourses: me.shareCourses,
                      shareEvents: value,
                    ),
            ),
            const SizedBox(height: 6),
            Text(
              '课程和日程默认不合并，只有你本人开启后才参与计算；任何人都不会看到它们的名称或备注。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: _busy ? null : () => _setConsent(grant: false),
                icon: const Icon(Icons.logout_rounded, size: 18),
                label: const Text('撤回同意'),
                style: OutlinedButton.styleFrom(foregroundColor: kDanger),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 只展示聚合后的共同空闲；不展示其他成员各自的忙闲区间。
  Widget _buildIntersection(
    BuildContext context,
    FaPollDetail detail,
    FaIntersection intersection,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (!intersection.isKnown) {
      return FaCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              '共同空闲',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            const FaNotice(
              icon: Icons.help_outline_rounded,
              color: kWarning,
              text: '已同意的参与成员中，有人的占用资料不完整（例如所选课程缺少节假日安排），或暂时还没人同意公开忙闲，因此共同空闲显示为未知。',
            ),
          ],
        ),
      );
    }

    final freeByDate = <String, List<FaTimeRange>>{};
    for (final r in intersection.free) {
      if (r.date.trim().isEmpty || r.start == r.end) continue;
      freeByDate.putIfAbsent(r.date, () => <FaTimeRange>[]).add(r);
    }
    final dates = freeByDate.keys.toList()..sort();
    return FaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '共同空闲',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              FaStatusChip(
                label: '已计入 ${intersection.knownParticipantCount} 位',
                color: kSuccess,
                icon: Icons.group_outlined,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '这里只展示所有已计入成员的空闲交集；待本人同意或已撤回的成员暂不计入，也不会返回任何人的班次、单位、课程或日程详情。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 6),
          if (dates.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '在这段日期范围内没有共同空闲。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            )
          else
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 6),
              shape: const Border(),
              collapsedShape: const Border(),
              initiallyExpanded: dates.length <= 3,
              title: Text(
                '共 ${dates.length} 天有共同空闲',
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              children: <Widget>[
                for (final date in dates)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: 86,
                          child: Text(
                            '${faShortDate(date)} ${faWeekday(date)}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text.rich(
                            TextSpan(
                              children: <InlineSpan>[
                                const TextSpan(
                                  text: '空闲 ',
                                  style: TextStyle(
                                    color: kSuccess,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                TextSpan(
                                  text:
                                      (freeByDate[date] ??
                                              const <FaTimeRange>[])
                                          .map((r) => r.label)
                                          .join('、'),
                                ),
                              ],
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildMyInvitation(
    BuildContext context,
    FaSelected selected,
    FaInvitation invitation,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final slot = selected.slot;
    final status = invitation.status;
    final needsReconfirm = status == 'accepted' && invitation.needsReconfirm;
    final canRespond = _detail?.memberById(_myId)?.isGranted ?? false;

    final String prompt;
    switch (status) {
      case 'pending':
        prompt = canRespond
            ? '发起人已选定下面这个时段，请确认你是否能参加。'
            : '发起人已选定下面这个时段。请先在上方“我的参与与共享”中同意参与，之后才能接受邀请。';
        break;
      case 'accepted':
        prompt = needsReconfirm
            ? (canRespond
                  ? '你之前接受了这个时段，但排班、共享范围或占用安排有变化，原确认已失效。请重新确认是否仍能参加。'
                  : '你已撤回参与同意，原确认已失效。请先在上方重新同意参与，再确认是否仍能参加。')
            : '你已接受这个时段。如果之后安排有变，可以改为无法参加。';
        break;
      case 'declined':
        prompt = canRespond
            ? '你已拒绝这个时段。如果现在可以参加，可以重新接受。'
            : '你已拒绝这个时段。重新同意参与后，如果方便可以重新接受。';
        break;
      case 'cancelled':
        prompt = '这个邀请已取消。';
        break;
      default:
        prompt = '请确认是否参加这个时段。';
    }

    final actions = <Widget>[];
    if (status == 'pending') {
      actions.add(
        Row(
          children: <Widget>[
            Expanded(
              child: FilledButton(
                onPressed: _busy || !canRespond
                    ? null
                    : () => _respond(invitation.id, 'accept'),
                child: const Text('接受邀请'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _respond(invitation.id, 'decline'),
                child: const Text('拒绝'),
              ),
            ),
          ],
        ),
      );
    } else if (needsReconfirm) {
      actions.add(
        FilledButton(
          onPressed: _busy || !canRespond
              ? null
              : () => _respond(invitation.id, 'accept'),
          child: const Text('重新确认参加'),
        ),
      );
      actions.add(const SizedBox(height: 8));
      actions.add(
        OutlinedButton(
          onPressed: _busy ? null : () => _respond(invitation.id, 'decline'),
          child: const Text('无法参加'),
        ),
      );
    } else if (status == 'accepted') {
      actions.add(
        OutlinedButton(
          onPressed: _busy ? null : () => _respond(invitation.id, 'decline'),
          child: const Text('无法参加'),
        ),
      );
    } else if (status == 'declined') {
      actions.add(
        FilledButton(
          onPressed: _busy || !canRespond
              ? null
              : () => _respond(invitation.id, 'accept'),
          child: const Text('重新接受'),
        ),
      );
    }

    return FaCard(
      borderColor: needsReconfirm ? kWarning.withValues(alpha: 0.55) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.mark_email_unread_rounded,
                size: 20,
                color: cs.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '我的邀请',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              FaStatusChip(
                label: faInvitationStatusLabel(
                  status,
                  needsReconfirm: invitation.needsReconfirm,
                ),
                color: faInvitationStatusColor(
                  status,
                  needsReconfirm: invitation.needsReconfirm,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            slot.dateTimeLabel,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
              height: 1.25,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '${faDuration(slot.durationMinutes)} · ${slot.participantCount} 位参与',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          if (needsReconfirm) ...<Widget>[
            const SizedBox(height: 10),
            FaNotice(
              icon: Icons.warning_amber_rounded,
              color: kWarning,
              text: canRespond
                  ? '排班、共享范围或占用安排有变化，原确认已失效。请重新确认是否仍能参加这个时段；如果有冲突，可以选择“无法参加”。'
                  : '你已撤回参与同意，原确认已失效。请先在上方重新同意参与，然后重新确认或拒绝这个时段。',
            ),
          ],
          if (!canRespond &&
              status != 'cancelled' &&
              status != 'accepted') ...<Widget>[
            const SizedBox(height: 10),
            const FaNotice(
              icon: Icons.lock_outline_rounded,
              color: kWarning,
              text: '需要先同意参与并公开忙闲，才能接受邀请；拒绝不受影响。',
            ),
          ],
          const SizedBox(height: 10),
          Text(
            prompt,
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
          ),
          if (actions.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            ...actions,
          ],
        ],
      ),
    );
  }

  List<Widget> _buildCreatorCandidates(
    BuildContext context,
    FaPollDetail detail,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final candidates = detail.candidates;
    final intersection = detail.intersection;
    final pendingOrRevokedCount = detail.members
        .where(
          (m) =>
              m.participant &&
              (m.consentStatus == 'pending' ||
                  m.consentStatus == 'revoked' ||
                  m.consentStatus == 'inactive'),
        )
        .length;
    final widgets = <Widget>[
      Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '候选时段',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Text(
            '最多 3 个',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
    ];

    if (pendingOrRevokedCount > 0) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            '还有 $pendingOrRevokedCount 位参与成员未同意或已撤回，暂未计入共同空闲；只有本人同意后才会公开忙闲并参与计算。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
        ),
      );
    }

    if (candidates.isEmpty) {
      final bool unknown = intersection != null && !intersection.isKnown;
      widgets.add(
        FaCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '还没有可用候选',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '按已同意参与的成员公开的班次忙闲，计算所有人共同空闲的时段（最多 3 个）。未同意、已撤回或未参与成员的日程不会被读取，也不会展示任何班次详情。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              if (unknown) ...<Widget>[
                const SizedBox(height: 8),
                const FaNotice(
                  icon: Icons.help_outline_rounded,
                  color: kWarning,
                  text: '已同意成员的占用资料不完整（例如所选课程缺少节假日安排），或暂时还没有人同意公开忙闲，共同空闲暂为未知，无法给出候选。',
                ),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _busy ? null : _propose,
                icon: const Icon(Icons.search_rounded, size: 18),
                label: const Text('计算共同空闲'),
              ),
            ],
          ),
        ),
      );
      return widgets;
    }

    for (final candidate in candidates) {
      widgets.add(
        FaCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      candidate.dateTimeLabel,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FaStatusChip(
                    label: '${candidate.participantCount} 人可参加',
                    color: kSuccess,
                    icon: Icons.group_outlined,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${faDuration(candidate.durationMinutes)} · 共同空闲候选',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              FilledButton.tonal(
                onPressed: _busy ? null : () => _choose(candidate),
                child: const Text('选定并邀请'),
              ),
            ],
          ),
        ),
      );
      widgets.add(const SizedBox(height: 10));
    }

    widgets.add(
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: _busy ? null : _propose,
          icon: const Icon(Icons.refresh_rounded, size: 18),
          label: const Text('重新计算'),
        ),
      ),
    );
    widgets.add(
      Text(
        '选定后会向所有参与者发送确认邀请；邀请中只包含日期和时间。',
        style: theme.textTheme.bodySmall?.copyWith(
          color: cs.onSurfaceVariant,
          height: 1.4,
        ),
      ),
    );
    return widgets;
  }

  Widget _buildSelectedSlot(BuildContext context, FaSelected selected) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final slot = selected.slot;
    return FaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '已选时段',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const FaStatusChip(label: '已选定', color: kSuccess),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            slot.dateTimeLabel,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
              height: 1.25,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '${faDuration(slot.durationMinutes)} · ${slot.participantCount} 位参与',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          if (selected.needsReconfirmCount > 0) ...<Widget>[
            const SizedBox(height: 10),
            FaNotice(
              icon: Icons.warning_amber_rounded,
              color: kWarning,
              text:
                  '有 ${selected.needsReconfirmCount} 位参与者的排班、共享范围或占用安排有变化，原确认已失效，需要重新确认。',
            ),
          ],
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _busy ? null : () => _cancelSlot(slot.id),
            icon: const Icon(Icons.event_busy_rounded, size: 18),
            label: const Text('取消该时段'),
            style: OutlinedButton.styleFrom(foregroundColor: kDanger),
          ),
        ],
      ),
    );
  }

  Widget _buildInvitationProgress(
    BuildContext context,
    FaPollDetail detail,
    FaSelected selected,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return FaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '参与确认',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '排班、同意状态或占用安排变化时，已接受的确认会自动标记为“需重新确认”。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 6),
          if (selected.invitations.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '还没有发出邀请。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            )
          else
            for (final invitation in selected.invitations)
              _invitationProgressRow(context, detail, invitation),
        ],
      ),
    );
  }

  Widget _invitationProgressRow(
    BuildContext context,
    FaPollDetail detail,
    FaInvitation invitation,
  ) {
    final theme = Theme.of(context);
    final name = _memberName(detail, invitation.memberId);
    final isMe = invitation.memberId == _myId;
    final stale = invitation.status == 'accepted' && invitation.needsReconfirm;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: <Widget>[
          FaInitialAvatar(name: name, radius: 16),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  isMe ? '$name（我）' : name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (stale)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '安排有变化，原确认已失效',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: kWarning,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FaStatusChip(
            label: faInvitationStatusLabel(
              invitation.status,
              needsReconfirm: invitation.needsReconfirm,
            ),
            color: faInvitationStatusColor(
              invitation.status,
              needsReconfirm: invitation.needsReconfirm,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMembers(
    BuildContext context,
    List<FaMemberAvailability> members,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final grantedCount = members
        .where((m) => m.participant && m.isGranted)
        .length;
    final participantCount = members.where((m) => m.participant).length;
    return FaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '参与与共享状态',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                '$grantedCount/$participantCount 已同意',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '每位成员都要本人在自己的页面同意后才会公开忙闲并计入共同空闲；只有本人能看到自己的忙闲时段，其他人只显示是否已同意。不会返回班次名称、备注、单位、课程或日程详情。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 4),
          for (final member in members) _memberTile(context, member),
        ],
      ),
    );
  }

  Widget _memberTile(BuildContext context, FaMemberAvailability member) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isMe = member.memberId == _myId;
    final name = isMe ? '${member.displayName}（我）' : member.displayName;
    final dateSet = <String>{
      ...member.busy.map((r) => r.date),
      ...member.free.map((r) => r.date),
    };
    // 隐私：只有本人的条目允许展示忙闲区间；其他成员无论返回什么，都只显示同意状态。
    if (isMe && member.isKnown) {
      final shared = <String>[
        if (member.shareCourses) '课程',
        if (member.shareEvents) '家庭日程',
      ];
      return ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        shape: const Border(),
        collapsedShape: const Border(),
        leading: FaInitialAvatar(name: member.displayName, radius: 16),
        title: Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(
          '我的忙闲${dateSet.isEmpty ? '' : ' · ${dateSet.length} 天'}'
          '${shared.isEmpty ? '' : ' · 已合并${shared.join('、')}'}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
        children: dateSet.isEmpty
            ? <Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    '这段时间内没有可显示的忙闲信息。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ]
            : _availabilityByDate(context, member),
      );
    }

    final String subtitle;
    if (!member.participant) {
      subtitle = '未参与 · 不读取其日程';
    } else {
      switch (member.consentStatus) {
        case 'granted':
          subtitle = member.isKnown ? '已同意 · 忙闲已计入共同空闲' : '已同意，但占用资料不完整 · 时间未知';
          break;
        case 'pending':
          subtitle = '待本人同意 · 暂不计入共同空闲';
          break;
        case 'revoked':
          subtitle = '已撤回同意 · 暂不计入共同空闲';
          break;
        case 'inactive':
          subtitle = '账号已停用 · 暂不计入共同空闲';
          break;
        default:
          subtitle = member.isKnown ? '已同意 · 忙闲已计入共同空闲' : '时间未知 · 未计入共同空闲';
      }
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: <Widget>[
          FaInitialAvatar(name: member.displayName, radius: 16),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
          if (member.participant) ...<Widget>[
            const SizedBox(width: 8),
            FaStatusChip(
              label: faConsentStatusLabel(member.consentStatus),
              color: faConsentStatusColor(member.consentStatus),
            ),
          ] else ...<Widget>[
            const SizedBox(width: 8),
            Icon(Icons.lock_outline_rounded, size: 16, color: cs.outline),
          ],
        ],
      ),
    );
  }

  List<Widget> _availabilityByDate(
    BuildContext context,
    FaMemberAvailability member,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final busyByDate = <String, List<FaTimeRange>>{};
    final freeByDate = <String, List<FaTimeRange>>{};
    for (final r in member.busy) {
      busyByDate.putIfAbsent(r.date, () => <FaTimeRange>[]).add(r);
    }
    for (final r in member.free) {
      freeByDate.putIfAbsent(r.date, () => <FaTimeRange>[]).add(r);
    }
    final dates = <String>{...busyByDate.keys, ...freeByDate.keys}.toList()
      ..sort();
    return dates
        .map((date) {
          final busy = busyByDate[date] ?? const <FaTimeRange>[];
          final free = freeByDate[date] ?? const <FaTimeRange>[];
          return Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 86,
                  child: Text(
                    '${faShortDate(date)} ${faWeekday(date)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (free.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Text.rich(
                            TextSpan(
                              children: <InlineSpan>[
                                const TextSpan(
                                  text: '空闲 ',
                                  style: TextStyle(
                                    color: kSuccess,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                TextSpan(
                                  text: free.map((r) => r.label).join('、'),
                                ),
                              ],
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              height: 1.4,
                            ),
                          ),
                        ),
                      if (busy.isNotEmpty)
                        Text.rich(
                          TextSpan(
                            children: <InlineSpan>[
                              const TextSpan(
                                text: '忙碌 ',
                                style: TextStyle(
                                  color: kDanger,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              TextSpan(
                                text: busy.map((r) => r.label).join('、'),
                              ),
                            ],
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.4,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        })
        .toList(growable: false);
  }
}
