import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

/// 管理员本机密钥分管保险箱：
/// 明文 Key 仅保存在管理员自己手机本地（绝不存回服务端数据库），
/// 方便管理员随时查看、复制、生成「一键邀请码」发给家人，或重置/暂停成员。
class AdminKeyVault {
  static const _storageKey = 'admin_key_vault_v1';
  static const invitePrefix = 'LIFEOS-INVITE:';

  static Future<Map<String, String>> loadAll() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return decoded.map((k, v) => MapEntry(k, v.toString()));
  }

  static Future<void> saveKey(String memberId, String apiKey) async {
    final all = await loadAll();
    all[memberId] = apiKey;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(all));
  }

  static Future<void> removeKey(String memberId) async {
    final all = await loadAll();
    all.remove(memberId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(all));
  }

  /// 生成可微信直接发送的一键配置邀请码（含服务器地址 + 成员专属 Key）
  static String buildInviteCode({
    required String serverUrl,
    required String apiKey,
    required String memberName,
  }) {
    final payload = jsonEncode({
      'url': serverUrl.trim(),
      'key': apiKey.trim(),
      'name': memberName.trim(),
    });
    return '$invitePrefix${base64UrlEncode(utf8.encode(payload))}';
  }

  /// 解析管理员发来的邀请码，返回 { url, key, name }；格式不对返回 null
  static Map<String, String>? parseInviteCode(String rawText) {
    final idx = rawText.indexOf(invitePrefix);
    if (idx == -1) return null;
    final token = rawText.substring(idx + invitePrefix.length).trim().split(RegExp(r'\s+')).first;
    try {
      final jsonStr = utf8.decode(base64Url.decode(base64Url.normalize(token)));
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;
      final url = map['url']?.toString().trim() ?? '';
      final key = map['key']?.toString().trim() ?? '';
      if (url.isEmpty || key.isEmpty) return null;
      return {
        'url': url,
        'key': key,
        'name': map['name']?.toString() ?? '',
      };
    } catch (_) {
      return null;
    }
  }
}
