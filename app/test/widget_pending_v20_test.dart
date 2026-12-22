// v2.0：小组件「待核对」深链点击直达待核对页。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/widget_service.dart';

void main() {
  test('actionFromUri 识别待核对深链多种写法', () {
    expect(WidgetDeepLinks.pendingReview, 'lifeos://pending_review');
    for (final raw in const [
      'lifeos://pending_review',
      'lifeos://pending-review',
      'lifeos://reconcile',
      'lifeos://pending',
      'lifeos:///pending_review',
      'lifeos://widget?action=pending_review',
      'lifeos://widget?lifeos_widget_action=reconcile',
    ]) {
      expect(
        WidgetService.actionFromUri(Uri.parse(raw)),
        WidgetLaunchAction.openReconcile,
        reason: raw,
      );
    }
    // 既有深链行为保持不变。
    expect(
      WidgetService.actionFromUri(Uri.parse('lifeos://add_transaction')),
      WidgetLaunchAction.addTransaction,
    );
    expect(
      WidgetService.actionFromUri(Uri.parse('lifeos://universal_scan')),
      WidgetLaunchAction.universalScan,
    );
    expect(
      WidgetService.actionFromUri(Uri.parse('https://example.com/pending_review')),
      WidgetLaunchAction.none,
    );
  });
}
