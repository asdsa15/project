import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'leisure_store.dart';

Future<Directory> _library() async => Directory(
  path.join((await getApplicationSupportDirectory()).path, 'local_media'),
);

/// 文件选择器可能返回临时缓存。仅管理本应用创建的副本，不动原文件。
Future<LeisureMediaItem> importMedia(
  PlatformFile file,
  String scope, {
  LeisureMediaItem? replace,
  required bool book,
}) async {
  final ext = path.extension(file.name).toLowerCase();
  if (book && ext != '.txt') throw const FormatException('请选择 TXT');
  final dir = await (await _library()).create(recursive: true);
  final id = const Uuid().v4();
  final dest = File(
    path.join(
      dir.path,
      '$id${RegExp(r"^\.[a-z0-9]{1,8}$").hasMatch(ext) ? ext : ""}',
    ),
  );
  try {
    await file.readAsByteStream().cast<List<int>>().pipe(dest.openWrite());
    if (await dest.length() == 0) throw const FormatException('空文件');
    return LeisureMediaItem(
      id: replace?.id ?? id,
      memberScope: scope,
      mediaType: book ? 'book' : 'music',
      uri: dest.path,
      displayName:
          replace?.displayName ?? path.basenameWithoutExtension(file.name),
      fingerprint: await LeisureDatabase.computeFileFingerprint(dest.path),
      chapterIndex: replace?.chapterIndex ?? 0,
      paragraphOffset: replace?.paragraphOffset ?? 0,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
  } catch (_) {
    if (await dest.exists()) await dest.delete();
    rethrow;
  }
}

/// 将在线书源抓取到的纯文本保存为本机副本，纳入书架离线阅读与续读。
Future<LeisureMediaItem> importRemoteBookText({
  required String title,
  required String content,
  required String scope,
}) async {
  final text = content.trim();
  if (text.isEmpty) throw const FormatException('书籍内容为空');
  final dir = await (await _library()).create(recursive: true);
  final id = const Uuid().v4();
  final dest = File(path.join(dir.path, '$id.txt'));
  try {
    await dest.writeAsString(text, flush: true);
    return LeisureMediaItem(
      id: id,
      memberScope: scope,
      mediaType: 'book',
      uri: dest.path,
      displayName: title.trim().isEmpty ? '在线书籍' : title.trim(),
      fingerprint: await LeisureDatabase.computeFileFingerprint(dest.path),
      chapterIndex: 0,
      paragraphOffset: 0,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
  } catch (_) {
    if (await dest.exists()) await dest.delete();
    rethrow;
  }
}

Future<void> removeMediaCopy(LeisureMediaItem item) async {
  if (item.uri.startsWith('http://') || item.uri.startsWith('https://')) {
    return;
  }
  final file = File(item.uri);
  if (!await file.exists()) return;
  final dir = await _library();
  if (path.equals(file.parent.path, dir.path) &&
      RegExp(r'^[0-9a-f-]{36}(\.[a-z0-9]{1,8})?$')
          .hasMatch(path.basename(file.path))) {
    await file.delete();
  }
}
