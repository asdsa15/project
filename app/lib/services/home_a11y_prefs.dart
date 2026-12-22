// v2.3 首页无障碍 / 显示单独开关（语音优先、一键联系）：仅保存在本机 SharedPreferences。
//
// 不写服务器、不改变任何家人的数据权限，也不改动 AppState（由本文件独立持久化）。
//  - `voice_first`：首页快捷动作优先显示「说一句」（语音/AI 入口排第一）；
//  - `one_tap_contacts`：长辈简洁首页显示一键联系（紧急联系人拨号）。
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class HomeA11yPrefs extends ChangeNotifier {
  HomeA11yPrefs._();

  /// 测试可构造独立实例。
  HomeA11yPrefs.forTest();

  static const String kVoiceFirstKey = 'home_voice_first_v1';
  static const String kOneTapContactsKey = 'home_one_tap_contacts_v1';

  static final HomeA11yPrefs instance = HomeA11yPrefs._();

  bool _voiceFirst = false;
  bool _oneTapContacts = true;
  bool _loaded = false;

  bool get voiceFirst => _voiceFirst;
  bool get oneTapContacts => _oneTapContacts;
  bool get loaded => _loaded;

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getBool(kVoiceFirstKey) ?? false;
      final c = prefs.getBool(kOneTapContactsKey) ?? true;
      final changed = v != _voiceFirst || c != _oneTapContacts;
      _voiceFirst = v;
      _oneTapContacts = c;
      _loaded = true;
      if (changed) notifyListeners();
    } catch (_) {
      _loaded = true;
    }
  }

  Future<void> setVoiceFirst(bool value) async {
    if (_voiceFirst == value) return;
    _voiceFirst = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kVoiceFirstKey, value);
    } catch (_) {}
  }

  Future<void> setOneTapContacts(bool value) async {
    if (_oneTapContacts == value) return;
    _oneTapContacts = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kOneTapContactsKey, value);
    } catch (_) {}
  }
}
