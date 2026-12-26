/// 本地 App 版本与「检查更新」比较逻辑（纯 Dart，可单测）。
///
/// [kAppVersion] 需与 `pubspec.yaml` 的 `version:` 保持一致（发布时一起改）。
const String kAppVersion = '2.5.17';

/// 构建号（与 `pubspec.yaml` 的 `version: x.y.z+构建号` 保持一致）。
const int kAppBuildNumber = 46;

/// 展示/诊断用完整构建标识：`2.2.0+23`。
const String kAppBuildTag = '$kAppVersion+$kAppBuildNumber';

enum AppUpdateStatus {
  /// 服务端版本比本地新，提示更新。
  updateAvailable,

  /// 本地已是最新（或与服务端同版本）。
  upToDate,

  /// 本地版本比服务端新（灰度/未发布的服务端）。
  aheadOfServer,

  /// 服务端没有返回可解析的版本号。
  unknown,
}

final RegExp _versionPattern = RegExp(r'^\s*[vV]?(\d+)(\.\d+){0,2}');

bool isParsableVersion(String raw) => _versionPattern.hasMatch(raw);

/// 去掉前缀 v 与构建/预发布后缀，返回 `x.y.z` 形式的展示文本。
String normalizeVersion(String raw) {
  final match = _versionPattern.firstMatch(raw);
  if (match == null) return raw.trim();
  var rest = match.group(0)!.trim();
  if (rest.startsWith('v') || rest.startsWith('V')) rest = rest.substring(1);
  final rawParts = rest.split('.');
  return [for (var i = 0; i < 3; i++) i < rawParts.length ? rawParts[i] : '0']
      .join('.');
}

/// 取前三段数字（缺省补 0），忽略 `+构建号`、`-beta` 之类后缀。
List<int> parseVersion(String raw) {
  var text = raw.trim();
  if (text.startsWith('v') || text.startsWith('V')) text = text.substring(1);
  text = text.split('+').first.split('-').first;
  final parts = text.split('.');
  return [
    for (var i = 0; i < 3; i++)
      i < parts.length ? (int.tryParse(parts[i].trim()) ?? 0) : 0,
  ];
}

/// 比较两个版本号：a > b 返回正数，相等返回 0，否则负数。
int compareVersions(String a, String b) {
  final pa = parseVersion(a);
  final pb = parseVersion(b);
  for (var i = 0; i < 3; i++) {
    final c = pa[i].compareTo(pb[i]);
    if (c != 0) return c;
  }
  return 0;
}

AppUpdateStatus evaluateUpdate({
  required String local,
  required String remote,
}) {
  if (!isParsableVersion(local) || !isParsableVersion(remote)) {
    return AppUpdateStatus.unknown;
  }
  final c = compareVersions(remote, local);
  if (c > 0) return AppUpdateStatus.updateAvailable;
  if (c < 0) return AppUpdateStatus.aheadOfServer;
  return AppUpdateStatus.upToDate;
}

/// 给「检查更新」弹窗用的一句话结论。
String updateSummary({required String local, required String remote}) {
  final l = normalizeVersion(local);
  final r = normalizeVersion(remote);
  switch (evaluateUpdate(local: local, remote: remote)) {
    case AppUpdateStatus.updateAvailable:
      return '发现新版本 v$r，当前安装 v$l，建议尽快更新。';
    case AppUpdateStatus.upToDate:
      return '当前已是最新版本（v$l）。';
    case AppUpdateStatus.aheadOfServer:
      return '本地版本 v$l 高于服务端 v$r（可能正在灰度发布）。';
    case AppUpdateStatus.unknown:
      return remote.trim().isEmpty
          ? '服务端未返回版本号，当前安装 v$l。'
          : '无法比较版本：本地 v$l，服务端「${remote.trim()}」。';
  }
}
