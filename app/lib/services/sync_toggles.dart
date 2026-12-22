import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本地功能开关的 prefs key（§11.2：网络策略、调度、聊天增量、批量拉取、每表新读源
/// 分别可关；保存在本机，离线也能关闭）。
class SyncToggleKeys {
  SyncToggleKeys._();

  static const String networkPolicy = 'toggle_network_policy_v1';
  static const String syncScheduler = 'toggle_sync_scheduler_v1';
  static const String chatIncremental = 'toggle_chat_incremental_v1';
  static const String batchPull = 'toggle_batch_pull_v1';
  static const String localDeltaTables = 'toggle_local_delta_v1';

  static const List<String> all = <String>[
    networkPolicy,
    syncScheduler,
    chatIncremental,
    batchPull,
    localDeltaTables,
  ];

  static const Map<String, String> labels = <String, String>{
    networkPolicy: '网络策略（超时/重试/请求编号）',
    syncScheduler: '统一同步调度（去重/优先当前页）',
    chatIncremental: '家庭聊天增量拉取',
    batchPull: '批量拉取接口',
    localDeltaTables: '本地库事务增量（消息/交易/足迹）',
  };
}

/// 本机可离线切换的批开关；默认全部开启，任何一项都可独立关闭回退旧路径。
class SyncToggles extends ChangeNotifier {
  SyncToggles({SharedPreferences? prefs}) : _prefs = prefs;

  static final SyncToggles instance = SyncToggles();

  SharedPreferences? _prefs;
  final Map<String, bool> _values = <String, bool>{
    for (final key in SyncToggleKeys.all) key: true,
  };

  SharedPreferences? get prefs => _prefs;

  Future<void> load([SharedPreferences? prefs]) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    _prefs = p;
    for (final key in SyncToggleKeys.all) {
      _values[key] = p.getBool(key) ?? true;
    }
    notifyListeners();
  }

  bool valueOf(String key) => _values[key] ?? true;

  Future<void> set(String key, bool enabled) async {
    if (!SyncToggleKeys.all.contains(key)) {
      throw ArgumentError.value(key, 'key', '未知的同步开关');
    }
    if (_values[key] == enabled) return;
    _values[key] = enabled;
    final p = _prefs ?? await SharedPreferences.getInstance();
    _prefs = p;
    await p.setBool(key, enabled);
    notifyListeners();
  }

  bool get networkPolicy => valueOf(SyncToggleKeys.networkPolicy);
  bool get syncScheduler => valueOf(SyncToggleKeys.syncScheduler);
  bool get chatIncremental => valueOf(SyncToggleKeys.chatIncremental);
  bool get batchPull => valueOf(SyncToggleKeys.batchPull);
  bool get localDeltaTables => valueOf(SyncToggleKeys.localDeltaTables);

  Future<void> setNetworkPolicy(bool on) =>
      set(SyncToggleKeys.networkPolicy, on);
  Future<void> setSyncScheduler(bool on) =>
      set(SyncToggleKeys.syncScheduler, on);
  Future<void> setChatIncremental(bool on) =>
      set(SyncToggleKeys.chatIncremental, on);
  Future<void> setBatchPull(bool on) => set(SyncToggleKeys.batchPull, on);
  Future<void> setLocalDeltaTables(bool on) =>
      set(SyncToggleKeys.localDeltaTables, on);

  Map<String, dynamic> toJson() => <String, dynamic>{
    SyncToggleKeys.networkPolicy: networkPolicy,
    SyncToggleKeys.syncScheduler: syncScheduler,
    SyncToggleKeys.chatIncremental: chatIncremental,
    SyncToggleKeys.batchPull: batchPull,
    SyncToggleKeys.localDeltaTables: localDeltaTables,
  };
}

/// 仅用于诊断页展示的 JSON 编码（不写密钥/正文）。
String syncTogglesSnapshot(SyncToggles toggles) =>
    jsonEncode(toggles.toJson());
