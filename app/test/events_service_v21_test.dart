import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/events_service.dart';

void main() {
  group('applyReconnectJitter', () {
    test('基线 ± 抖动范围且两端可达', () {
      const base = Duration(seconds: 8);
      expect(
        applyReconnectJitter(base, jitterFraction: 0.2, roll: 0),
        const Duration(milliseconds: 6400),
      );
      expect(
        applyReconnectJitter(base, jitterFraction: 0.2, roll: 0.5),
        const Duration(seconds: 8),
      );
      expect(
        applyReconnectJitter(base, jitterFraction: 0.2, roll: 1),
        const Duration(milliseconds: 9600),
      );
    });

    test('抖动参数越界被收敛，结果不为负', () {
      expect(
        applyReconnectJitter(
          const Duration(seconds: 1),
          jitterFraction: 5,
          roll: -3,
        ),
        Duration.zero,
      );
      expect(
        applyReconnectJitter(
          const Duration(seconds: 1),
          jitterFraction: -1,
          roll: 0.5,
        ),
        const Duration(seconds: 1),
      );
    });
  });
}
