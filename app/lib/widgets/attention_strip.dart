import 'package:flutter/material.dart';
import '../services/app_state.dart';
import '../pages/personal_extras_page.dart';
import '../pages/reconcile_page.dart';

int pickupCount(AppState state) =>
    state.packages.where((p) => p['status'] == 'pickup').length;

class AttentionStrip extends StatelessWidget {
  const AttentionStrip(this.state, {super.key, this.review = true});
  final AppState state;
  final bool review;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: state,
    builder: (context, _) {
      final count = pickupCount(state);
      final cs = Theme.of(context).colorScheme;
      final pending = review ? state.pendingReviewCount : 0;
      if (pending + count == 0) return const SizedBox.shrink();

      final pendingText = pending > 99 ? '待核对 99+' : '待核对 $pending';
      final pendingSemantics = '待核对 $pending 条，点击前往统一核对页';
      final pickupText = count > 99 ? '待取件 99+' : '待取件 $count';
      final pickupSemantics = '待取件 $count 件，点击查看快递';

      Widget link({
        required Key key,
        required IconData icon,
        required String label,
        required String semanticsLabel,
        required WidgetBuilder page,
      }) => Expanded(
        child: Semantics(
          button: true,
          label: semanticsLabel,
          excludeSemantics: true,
          child: TextButton.icon(
            key: key,
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: page),
            ),
            icon: Icon(icon, size: 18),
            label: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
            ),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
              minimumSize: const Size(double.infinity, 44),
            ),
          ),
        ),
      );

      return Material(
        key: const ValueKey('home_attention_strip'),
        color: cs.primaryContainer.withValues(alpha: .44),
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            if (pending > 0)
              link(
                key: const ValueKey('home_attention_strip_pending'),
                icon: Icons.fact_check_outlined,
                label: pendingText,
                semanticsLabel: pendingSemantics,
                page: (_) => ReconcilePage(state: state),
              ),
            if (count > 0)
              link(
                key: const ValueKey('home_attention_strip_pickup'),
                icon: Icons.inventory_2_outlined,
                label: pickupText,
                semanticsLabel: pickupSemantics,
                page: (_) => PersonalExtrasPage(state: state, initialTab: 2),
              ),
          ],
        ),
      );
    },
  );
}
