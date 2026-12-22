import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 厨房功能开关的 SharedPreferences 键（批次 0.8）。
const String kKitchenFeaturePrefsKey = 'feature_kitchen_enabled';

/// 厨房功能开关的存储抽象：便于单测注入内存实现。
abstract class KitchenFlagStore {
  /// 读取持久化值；`null` 表示从未写入过（使用默认值）。
  Future<bool?> read();

  /// 写入并返回是否成功（返回 `false` 或抛异常均视为写失败）。
  Future<bool> write(bool value);
}

/// 默认实现：本地 SharedPreferences（仅本机，不参与服务端同步）。
class SharedPreferencesKitchenFlagStore implements KitchenFlagStore {
  const SharedPreferencesKitchenFlagStore();

  @override
  Future<bool?> read() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(kKitchenFeaturePrefsKey);
  }

  @override
  Future<bool> write(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(kKitchenFeaturePrefsKey, value);
  }
}

/// 内存存储：用于单测与演示，可模拟读/写失败。
class MemoryKitchenFlagStore implements KitchenFlagStore {
  MemoryKitchenFlagStore({this.value, this.failRead = false, this.failWrite = false});

  bool? value;
  bool failRead;
  bool failWrite;
  int writeCount = 0;

  @override
  Future<bool?> read() async {
    if (failRead) throw StateError('模拟读取厨房开关失败');
    return value;
  }

  @override
  Future<bool> write(bool newValue) async {
    writeCount++;
    if (failWrite) return false;
    value = newValue;
    return true;
  }
}

/// 厨房 Feature Flag（批次 0.8）：只是一个客户端 UI 显示开关。
///
/// - 默认 [kKitchenFeatureEnabledByDefault] = true，升级不改变老用户习惯；
/// - 关闭只隐藏厨房入口，不删除任何厨房/购物/库存数据，也不停止已有提醒；
/// - 不是权限或安全控制，服务端 kitchen-insights API 不感知该开关；
/// - 写入/读取失败时安全回退到默认 true，并把原因记录在 [lastError]。
class KitchenFeatureFlag extends ChangeNotifier {
  KitchenFeatureFlag({KitchenFlagStore? store})
      : _store = store ?? const SharedPreferencesKitchenFlagStore();

  /// 默认值：开启。
  static const bool kKitchenFeatureEnabledByDefault = true;

  /// 存储键（与 [kKitchenFeaturePrefsKey] 相同）。
  static const String prefsKey = kKitchenFeaturePrefsKey;

  /// 进程内共享实例；测试可用 [debugSetInstance] 替换。
  static KitchenFeatureFlag instance = KitchenFeatureFlag();

  /// 仅测试使用：替换全局实例。
  @visibleForTesting
  static void debugSetInstance(KitchenFeatureFlag flag) {
    instance = flag;
  }

  final KitchenFlagStore _store;
  bool _enabled = kKitchenFeatureEnabledByDefault;
  bool _loaded = false;
  bool _disposed = false;
  String? _lastError;
  Future<void>? _loading;
  int _writeEpoch = 0;

  /// 当前是否显示厨房入口。
  bool get enabled => _enabled;

  /// 是否已完成首次读取（成功或失败回退后均为 true）。
  bool get loaded => _loaded;

  /// 最近一次读/写失败的说明；无失败时为 null。
  String? get lastError => _lastError;

  /// 首次读取持久化值；重复调用返回同一个 Future。
  /// 读取异常或类型不合法时回退默认 true，不抛出。
  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    final startEpoch = _writeEpoch;
    bool changed = false;
    try {
      final stored = await _store.read();
      // 读取期间用户已切换过开关：以用户最新操作为准，不让旧值回写覆盖。
      if (_writeEpoch == startEpoch) {
        _lastError = null;
      }
      if (_writeEpoch == startEpoch && stored != null && stored != _enabled) {
        _enabled = stored;
        changed = true;
      }
    } catch (e) {
      // 读取异常：安全回退默认 true，保证厨房仍可见而不是崩溃/静默消失。
      _lastError = '读取厨房显示开关失败，已回退默认显示：$e';
      debugPrint(_lastError);
      if (_writeEpoch == startEpoch &&
          _enabled != kKitchenFeatureEnabledByDefault) {
        _enabled = kKitchenFeatureEnabledByDefault;
        changed = true;
      }
    }
    _loaded = true;
    if (changed) _notify();
  }

  /// 切换并持久化。成功返回 true；写失败时回退默认 true 并返回 false。
  Future<bool> setEnabled(bool value) async {
    _writeEpoch++;
    _lastError = null;
    if (_enabled != value) {
      _enabled = value;
      _notify();
    }
    try {
      final ok = await _store.write(value);
      if (!ok) throw StateError('存储返回 false');
      _loaded = true;
      return true;
    } catch (e) {
      _lastError = '保存厨房显示开关失败，已恢复默认显示：$e';
      debugPrint(_lastError);
      _loaded = true;
      if (_enabled != kKitchenFeatureEnabledByDefault) {
        _enabled = kKitchenFeatureEnabledByDefault;
        _notify();
      }
      return false;
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
