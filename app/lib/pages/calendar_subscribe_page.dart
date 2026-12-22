// 日历订阅页（LifeOS 1.5.1）：展示带 token 的 ICS 订阅地址与 Web 看板地址，一键复制。
//
// 纯本地展示页：只读取 AppState.client 的 baseUrl / apiKey，不发起任何网络请求。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../widgets/common/common.dart';

/// 日历订阅：说明 + 两个可复制地址（ICS 订阅 / Web 看板）+ 使用与密钥提醒。
class CalendarSubscribePage extends StatefulWidget {
  const CalendarSubscribePage({super.key, required this.state});

  /// 只读取其中的 [AppState.client]（baseUrl / apiKey），不调用任何方法。
  final AppState state;

  @override
  State<CalendarSubscribePage> createState() => _CalendarSubscribePageState();
}

class _CalendarSubscribePageState extends State<CalendarSubscribePage> {
  /// 服务根地址：去首尾空白并去掉末尾的 `/`（与 LifeOsApiClient.fullUrl 的归一化一致）。
  String get _base =>
      widget.state.client.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  /// 查询参数里的 token：按 query 组件编码，`&`、空格等不会破坏地址。
  String get _token => Uri.encodeQueryComponent(widget.state.client.apiKey);

  /// ICS 订阅地址（服务端按成员可见性导出课程 / 考试 / 家庭纪念日）。
  String get _icsUrl => '$_base/api/export/ics?token=$_token';

  /// 完整日程订阅：可导出共享订阅、提醒与本人纪念日（可配合 from/to/types 参数）。
  String get _calendarExportUrl =>
      '$_base/api/calendar/export.ics?token=$_token';

  /// Web 看板地址（浏览器直接打开，一页查看今日待办 / 简报 / 记账 / 购物）。
  String get _dashboardUrl => '$_base/dashboard?token=$_token';

  bool get _configured =>
      _base.isNotEmpty && widget.state.client.apiKey.trim().isNotEmpty;

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      const SnackBar(content: Text('已复制'), duration: Duration(seconds: 2)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('日历订阅')),
      body: ListenableBuilder(
        listenable: widget.state,
        builder: (context, _) {
          final configured = _configured;
          return ListView(
            padding: const EdgeInsets.fromLTRB(
              kGapPage,
              kGapItem,
              kGapPage,
              kGapPage * 2,
            ),
            children: [
              const AppSectionTitle('订阅地址'),
              if (!configured)
                const AppCard(
                  child: AppEmptyState(
                    compact: true,
                    icon: Icons.link_off_rounded,
                    title: '尚未配置服务器地址或访问密钥',
                    message: '请先到「设置」填写服务器地址和访问密钥，再回来复制订阅地址。',
                  ),
                ),
              if (configured) ...[
                _AddressCard(
                  icon: Icons.event_available_outlined,
                  title: '日历订阅（ICS）',
                  description:
                      '把下面的地址添加到手机或电脑日历的「订阅日历」，你的课程、考试与家庭纪念日会出现在日历里。',
                  url: _icsUrl,
                  buttonKey: const Key('calendar-copy-ics'),
                  buttonLabel: '复制订阅地址',
                  onCopy: () => _copy(_icsUrl),
                ),
                _AddressCard(
                  icon: Icons.dashboard_outlined,
                  title: 'Web 看板',
                  description: '在浏览器里打开下面的地址：一页查看今日待办、最新简报、本月记账汇总与购物清单。',
                  url: _dashboardUrl,
                  buttonKey: const Key('calendar-copy-dashboard'),
                  buttonLabel: '复制看板地址',
                  onCopy: () => _copy(_dashboardUrl),
                  tonal: true,
                ),
                _AddressCard(
                  icon: Icons.event_note_outlined,
                  title: '完整日程订阅（提醒 / 续费 / 纪念日）',
                  description:
                      '默认导出今天起 90 天内的共享订阅、提醒和本人纪念日；可在地址后追加 from、to、types、alarm 参数，范围最长 730 天。',
                  url: _calendarExportUrl,
                  buttonKey: const Key('calendar-copy-calendar-export'),
                  buttonLabel: '复制完整日程地址',
                  onCopy: () => _copy(_calendarExportUrl),
                ),
              ],
              const AppSectionTitle('使用说明'),
              AppCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    _HelpRow(
                      icon: Icons.phone_iphone_rounded,
                      text: '手机日历：iPhone 在「设置 → 日历 → 账户 → 添加订阅日历」粘贴订阅地址；安卓手机在支持订阅的日历应用里选择「通过网址添加」。',
                    ),
                    SizedBox(height: kGapItem),
                    _HelpRow(
                      icon: Icons.computer_rounded,
                      text: '电脑日历：Google 日历、Outlook 选择「添加日历 → 从网址订阅」；macOS 日历选择「文件 → 新建日历订阅」。',
                    ),
                    SizedBox(height: kGapItem),
                    _HelpRow(
                      icon: Icons.public_rounded,
                      text: 'Web 看板无需安装应用，用浏览器打开看板地址即可查看或收藏；打开时设备需要能访问你的 LifeOS 服务。',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: kGapCard),
              Container(
                padding: const EdgeInsets.all(kGapCard),
                decoration: BoxDecoration(
                  color: cs.errorContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(kRadiusCard),
                  border: Border.all(color: kCardBorder(cs)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.lock_outline_rounded, size: 18, color: cs.error),
                    const SizedBox(width: kGapItem),
                    Expanded(
                      child: Text(
                        '密钥提醒：两个地址都带有你的访问密钥（token），拿到地址的人就能读取你的日程与看板数据。请勿外泄地址，不要把截图或链接发到群里、公开仓库或他人设备上。',
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 地址卡片：标题 + 说明 + 只读地址框 + 复制按钮（整行宽，窄屏/大字号不溢出）。
class _AddressCard extends StatelessWidget {
  const _AddressCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.url,
    required this.buttonKey,
    required this.buttonLabel,
    required this.onCopy,
    this.tonal = false,
  });

  final IconData icon;
  final String title;
  final String description;
  final String url;
  final Key buttonKey;
  final String buttonLabel;
  final VoidCallback onCopy;

  /// true 用 [FilledButton.tonalIcon]（次要动作），false 用 [FilledButton.icon]（主操作）。
  final bool tonal;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const copyIcon = Icon(Icons.copy_rounded, size: 16);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: cs.primary),
              const SizedBox(width: kGapItem),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                    color: cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            description,
            style: TextStyle(
              fontSize: 13,
              height: 1.45,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: kGapCard),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: kGapCard,
              vertical: kGapItem,
            ),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(kRadiusControl),
              border: Border.all(color: kCardBorder(cs)),
            ),
            child: Text(
              url,
              style: TextStyle(fontSize: 13, height: 1.45, color: cs.onSurface),
            ),
          ),
          const SizedBox(height: kGapCard),
          SizedBox(
            width: double.infinity,
            height: 44,
            child: tonal
                ? FilledButton.tonalIcon(
                    key: buttonKey,
                    onPressed: onCopy,
                    icon: copyIcon,
                    label: Text(buttonLabel),
                  )
                : FilledButton.icon(
                    key: buttonKey,
                    onPressed: onCopy,
                    icon: copyIcon,
                    label: Text(buttonLabel),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 使用说明里的一条：小图标 + 文案。
class _HelpRow extends StatelessWidget {
  const _HelpRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 18, color: cs.primary),
        ),
        const SizedBox(width: kGapItem),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 13,
              height: 1.5,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
