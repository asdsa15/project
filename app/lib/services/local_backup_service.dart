// v2.2 P0：本机完整备份文件服务（导出/列出/读取/校验）。
//
// 备份文件结构：
// {
//   "format": "lifeos_local_backup",
//   "format_version": 1,
//   "exported_at": "...",
//   "checksum": {"algorithm": "sha256", "value": "<hex>", "bytes": <utf8 长度>},
//   "data": { ... 完整快照载荷（见 AppState.captureLocalBackupSnapshot）... }
// }
//
// 校验和由 `jsonEncode(data)` 计算（见 backup_checksum.dart），读取时重算比对；
// 校验失败或格式版本过新一律拒绝导入。备份不含 API Key 等密钥。

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'app_state.dart';
import 'backup_checksum.dart';
import 'backup_models.dart';

class LocalBackupService {
  LocalBackupService._();

  /// 备份目录名：`<外部存储或应用文档目录>/LifeOSBackups`。
  static const String backupDirName = 'LifeOSBackups';

  static Map<String, dynamic> _asMap(Object? raw) =>
      raw is Map ? raw.map((k, v) => MapEntry(k.toString(), v)) : <String, dynamic>{};

  static List<Map<String, dynamic>> _mapList(Object? raw) {
    if (raw is! List) return <Map<String, dynamic>>[];
    final out = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is Map) out.add(item.map((k, v) => MapEntry(k.toString(), v)));
    }
    return out;
  }

  static Map<String, int> _intMap(Object? raw) {
    final out = <String, int>{};
    if (raw is! Map) return out;
    raw.forEach((k, v) {
      if (v is num) out[k.toString()] = v.toInt();
    });
    return out;
  }

  /// 默认备份目录（优先外部存储，拿不到回退应用文档目录）。
  static Future<String> defaultBackupDirectory() async {
    Directory? base;
    try {
      base = await getExternalStorageDirectory();
    } catch (_) {
      base = null;
    }
    if (base == null) {
      try {
        base = await getApplicationDocumentsDirectory();
      } catch (_) {
        base = null;
      }
    }
    base ??= Directory.systemTemp;
    return '${base.path}${Platform.pathSeparator}$backupDirName';
  }

  /// `lifeos_local_backup_<yyyyMMdd_HHmmss>.json`。
  static String fileNameFor(DateTime now) {
    final l = now.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'lifeos_local_backup_'
        '${l.year.toString().padLeft(4, '0')}${two(l.month)}${two(l.day)}_'
        '${two(l.hour)}${two(l.minute)}${two(l.second)}.json';
  }

  /// 从 AppState 捕获一致快照并写入备份目录（或指定 [directory]）。
  static Future<LocalBackupExportResult> exportToFile(
    AppState state, {
    String? directory,
    DateTime? now,
    int maxMediaBytes = 24 * 1024 * 1024,
    Duration quiescenceTimeout = const Duration(seconds: 10),
  }) async {
    final snapshot = await state.captureLocalBackupSnapshot(
      quiescenceTimeout: quiescenceTimeout,
      maxMediaBytes: maxMediaBytes,
    );
    final dir = directory ?? await defaultBackupDirectory();
    return exportBackup(
      snapshot,
      directory: dir,
      now: now,
      maxMediaBytes: maxMediaBytes,
    );
  }

  /// 把快照写为带校验和的 JSON 备份文件。
  static Future<LocalBackupExportResult> exportBackup(
    LocalBackupSnapshot snapshot, {
    required String directory,
    DateTime? now,
    int maxMediaBytes = 24 * 1024 * 1024,
  }) async {
    final stamp = (now ?? DateTime.now()).toUtc();
    final data = Map<String, dynamic>.from(snapshot.data);
    final skipped = <Map<String, dynamic>>[
      for (final s in _mapList(data['media_skipped']))
        Map<String, dynamic>.from(s),
    ];
    final keptMedia = <Map<String, dynamic>>[];
    var total = 0;
    for (final m in _mapList(data['media'])) {
      final item = Map<String, dynamic>.from(m);
      final b64 = item['base64'];
      final sizeRaw = item['size'] ?? item['bytes'];
      final size = sizeRaw is num
          ? sizeRaw.toInt()
          : (b64 is String ? (b64.length * 3 ~/ 4) : 0);
      if (b64 is! String || b64.isEmpty) {
        skipped.add(<String, dynamic>{
          'path': item['path'],
          'size': size,
          'reason': 'empty',
        });
        continue;
      }
      if (total + size > maxMediaBytes) {
        skipped.add(<String, dynamic>{
          'path': item['path'],
          'size': size,
          'reason': 'over_cap',
        });
        continue;
      }
      total += size;
      keptMedia.add(item);
    }
    data['media'] = keptMedia;
    data['media_skipped'] = skipped;

    final encodedData = jsonEncode(data);
    final checksum = backupChecksumOfEncoded(encodedData);
    final envelope = <String, dynamic>{
      'format': kLocalBackupFormat,
      'format_version': kLocalBackupFormatVersion,
      'exported_at': data['exported_at'] ?? stamp.toIso8601String(),
      'checksum': checksum,
      'data': data,
    };
    final text = jsonEncode(envelope);

    final dir = Directory(directory);
    if (!await dir.exists()) await dir.create(recursive: true);
    final sep = Platform.pathSeparator;
    final baseName = fileNameFor(now ?? DateTime.now());
    var file = File('${dir.path}$sep$baseName');
    if (await file.exists()) {
      final unique = baseName.replaceAll(
        '.json',
        '_${DateTime.now().millisecondsSinceEpoch}.json',
      );
      file = File('${dir.path}$sep$unique');
    }
    await file.writeAsString(text, flush: true);
    final bytes = utf8.encode(text).length;
    final manifest = _asMap(data['version_manifest']);
    final info = _asMap(data['snapshot']);
    return LocalBackupExportResult(
      filePath: file.path,
      fileName: file.uri.pathSegments.isNotEmpty
          ? file.uri.pathSegments.last
          : baseName,
      bytes: bytes,
      mediaCount: keptMedia.length,
      mediaBytes: total,
      mediaSkipped: skipped,
      checksum: checksum['value'].toString(),
      inFlight: snapshot.inFlight || info['in_flight'] == true,
      exportedAt: (data['exported_at'] ?? stamp.toIso8601String()).toString(),
      counts: _intMap(manifest['counts']),
      dataChangeTick: info['data_change_tick'] is num
          ? (info['data_change_tick'] as num).toInt()
          : 0,
      outboxCounts: _intMap(info['outbox_counts']),
    );
  }

  /// 列出目录下的本机备份文件（按修改时间倒序），逐个解析头部清单与校验状态。
  static Future<List<LocalBackupFileInfo>> listBackups({
    String? directory,
  }) async {
    final dirPath = directory ?? await defaultBackupDirectory();
    final dir = Directory(dirPath);
    if (!await dir.exists()) return <LocalBackupFileInfo>[];
    final items = <LocalBackupFileInfo>[];
    try {
      await for (final ent in dir.list(followLinks: false)) {
        if (ent is! File) continue;
        final name = ent.uri.pathSegments.isNotEmpty
            ? ent.uri.pathSegments.last
            : ent.path.split(Platform.pathSeparator).last;
        if (!name.toLowerCase().endsWith('.json')) continue;
        FileStat stat;
        try {
          stat = await ent.stat();
        } catch (_) {
          continue;
        }
        final parsed = await readBackupFile(ent.path);
        items.add(
          LocalBackupFileInfo.fromParsed(
            parsed,
            fileName: name,
            sizeBytes: stat.size,
            modifiedAt: stat.modified,
          ),
        );
      }
    } catch (_) {
      return items;
    }
    items.sort((a, b) {
      final am = a.modifiedAt?.millisecondsSinceEpoch ?? 0;
      final bm = b.modifiedAt?.millisecondsSinceEpoch ?? 0;
      final c = bm.compareTo(am);
      return c != 0 ? c : b.fileName.compareTo(a.fileName);
    });
    return items;
  }

  /// 读取并校验一个备份文件（不存在/坏 JSON/格式不支持/校验和不匹配均返回 valid=false）。
  static Future<ParsedLocalBackup> readBackupFile(String path) async {
    try {
      final text = await File(path).readAsString();
      return parseBackupText(text, path: path);
    } catch (e) {
      return ParsedLocalBackup.invalid(path: path, error: '读取失败：$e');
    }
  }

  /// 解析并校验备份 JSON 文本（文件或粘贴内容）。
  static ParsedLocalBackup parseBackupText(String text, {String? path}) {
    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return ParsedLocalBackup.invalid(path: path, error: '不是有效的 JSON 文件');
    }
    if (decoded is! Map) {
      return ParsedLocalBackup.invalid(path: path, error: '备份文件结构无效');
    }
    final envelope = decoded.map((k, v) => MapEntry(k.toString(), v));
    final format = envelope['format']?.toString() ?? '';
    if (format != kLocalBackupFormat) {
      return ParsedLocalBackup.invalid(path: path, error: '不是 LifeOS 本机备份文件');
    }
    final rawVersion = envelope['format_version'];
    final formatVersion = rawVersion is num ? rawVersion.toInt() : 0;
    if (formatVersion < 1) {
      return ParsedLocalBackup.invalid(path: path, error: '缺少备份格式版本');
    }
    if (formatVersion > kLocalBackupFormatVersion) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '备份格式版本过新（$formatVersion），请先升级 App',
        formatVersion: formatVersion,
      );
    }
    final checksum = envelope['checksum'];
    if (checksum is! Map) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '缺少校验信息',
        formatVersion: formatVersion,
      );
    }
    if (checksum['algorithm'] != 'sha256') {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '不支持的校验算法：${checksum['algorithm']}',
        formatVersion: formatVersion,
      );
    }
    final rawData = envelope['data'];
    if (rawData is! Map) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '缺少备份数据',
        formatVersion: formatVersion,
      );
    }
    final data = rawData.map((k, v) => MapEntry(k.toString(), v));
    final innerFormat = data['format']?.toString() ?? '';
    if (innerFormat.isNotEmpty && innerFormat != kLocalBackupFormat) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '备份数据类型不匹配',
        formatVersion: formatVersion,
      );
    }
    final innerVersionRaw = data['format_version'];
    final innerVersion =
        innerVersionRaw is num ? innerVersionRaw.toInt() : formatVersion;
    if (innerVersion > kLocalBackupFormatVersion) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '备份格式版本过新（$innerVersion），请先升级 App',
        formatVersion: innerVersion,
      );
    }
    final encoded = jsonEncode(data);
    final actual = backupChecksumOfEncoded(encoded);
    final expectedValue = checksum['value']?.toString() ?? '';
    if (expectedValue.isEmpty || actual['value'] != expectedValue) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '校验和不匹配：文件可能已损坏或被修改',
        formatVersion: formatVersion,
      );
    }
    final recordedBytes = checksum['bytes'];
    if (recordedBytes is num &&
        recordedBytes.toInt() != (actual['bytes'] as int)) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '数据长度与校验记录不一致',
        formatVersion: formatVersion,
      );
    }
    final backup = LocalBackupData(data);
    if (backup.format != kLocalBackupFormat) {
      return ParsedLocalBackup.invalid(
        path: path,
        error: '备份数据格式标识无效',
        formatVersion: formatVersion,
      );
    }
    return ParsedLocalBackup(
      path: path,
      valid: true,
      envelope: envelope,
      backup: backup,
      checksum: expectedValue,
      formatVersion: formatVersion,
      dataBytes: actual['bytes'] as int,
    );
  }
}
