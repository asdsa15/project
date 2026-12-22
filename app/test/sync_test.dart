import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'Full pages, partial pages and late network failure preserve cache',
    () async {
      SharedPreferences.setMockInitialValues({});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var total = 600;
      var fail = false;
      server.listen((req) async {
        final name = req.uri.pathSegments.last;
        final offset = int.parse(req.uri.queryParameters['offset'] ?? '0');
        if (fail && name == 'courses') {
          req.response.statusCode = 503;
          req.response.write('{"message":"offline"}');
        } else {
          final count = name == 'transactions'
              ? total
              : name == 'courses'
              ? 1
              : 0;
          final rows = [
            for (var i = offset; i < count && i < offset + 2000; i++)
              {'id': '$i'},
          ];
          req.response.write(
            jsonEncode({
              'member': {'id': 'test', 'role': 'member'},
              'members': [],
              'rows': rows,
              'next_offset': rows.length == 2000 ? offset + 2000 : null,
            }),
          );
        }
        await req.response.close();
      });
      final s = AppState()
        ..serverUrl = 'http://127.0.0.1:${server.port}'
        ..apiKey = 'fake-test-key';
      addTearDown(s.dispose);
      for (total in [600, 2000, 2111]) {
        await s.syncAll();
        expect(s.lastError, isNull);
        expect(s.transactions.length, total);
        expect(s.courses.length, 1);
      }
      fail = true;
      total = 0;
      await s.syncAll();
      expect(s.lastError, isNotNull);
      expect(s.courses.length, 1);
      expect(s.transactions.length, 2111);
      final prefs = await SharedPreferences.getInstance();
      // 旧服务端无 instance：按 `|noinstance|<member>` 分区存储。
      final scopeKey = AccountScope.scopeKeyFor(
        serverUrl: s.serverUrl,
        memberId: 'test',
        instanceId: '',
      );
      final scopedKey = AccountScope.scopedKey(
        'cache_transactions',
        AccountScope.scopeIdOf(scopeKey),
      );
      expect(
        jsonDecode(prefs.getString(scopedKey)!),
        hasLength(2111),
      );
    },
  );
}
