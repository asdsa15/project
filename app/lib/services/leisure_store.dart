// LifeOS v2.4 · 休闲与工具本地私有存储（Drift SQLite，不进云同步/家庭动态/诊断）。
//
// 方案 §4.1：
//  - 四类记录：媒体条目（music/book）、播放队列、阅读位置、书签；
//  - 统一按 `member_scope` 隔离，切换账号立即停播/清理内存状态，不泄露给其他成员；
//  - 移除书架/曲库条目默认不删除用户原始文件；
//  - 测试可用 `LeisureDatabase.memory()` 直接跑真实 SQLite。
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show ValueNotifier;

import 'package:drift/drift.dart'
    show
        GeneratedDatabase,
        MigrationStrategy,
        Table,
        TableInfo,
        Variable;
import 'package:drift/native.dart';
import 'package:drift_flutter/drift_flutter.dart';

class LeisureMediaItem {
  const LeisureMediaItem({
    required this.id,
    required this.memberScope,
    required this.mediaType,
    required this.uri,
    required this.displayName,
    this.fingerprint = '',
    this.durationMs = 0,
    this.positionMs = 0,
    this.chapterIndex = 0,
    this.paragraphOffset = 0,
    this.favorite = false,
    this.encoding = 'utf-8',
    required this.updatedAt,
  });

  final String id;
  final String memberScope;

  /// `'music'` | `'book'` | `'audiobook'` | `'podcast'`
  final String mediaType;
  final String uri;
  final String displayName;
  final String fingerprint;
  final int durationMs;
  final int positionMs;
  final int chapterIndex;
  final int paragraphOffset;
  final bool favorite;
  final String encoding;
  final int updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'member_scope': memberScope,
        'media_type': mediaType,
        'uri': uri,
        'display_name': displayName,
        'fingerprint': fingerprint,
        'duration_ms': durationMs,
        'position_ms': positionMs,
        'chapter_index': chapterIndex,
        'paragraph_offset': paragraphOffset,
        'favorite': favorite,
        'encoding': encoding,
        'updated_at': updatedAt,
      };
}

class LeisureBookmark {
  const LeisureBookmark({
    required this.id,
    required this.memberScope,
    required this.itemId,
    required this.chapterIndex,
    required this.paragraphOffset,
    required this.snippet,
    required this.createdAt,
  });

  final String id;
  final String memberScope;
  final String itemId;
  final int chapterIndex;
  final int paragraphOffset;
  final String snippet;
  final int createdAt;
}

class LeisureQueueEntry {
  const LeisureQueueEntry({
    required this.memberScope,
    required this.itemId,
    required this.position,
    required this.playlistName,
  });

  final String memberScope;
  final String itemId;
  final int position;
  final String playlistName;
}

class LeisureDatabase extends GeneratedDatabase {
  LeisureDatabase(super.executor);

  static LeisureDatabase? _shared;
  final revision = ValueNotifier<int>(0);

  static LeisureDatabase get instance {
    _shared ??= LeisureDatabase(
      driftDatabase(name: 'lifeos_leisure_local_v1'),
    );
    return _shared!;
  }

  /// 仅供单元测试使用：内存 SQLite。
  factory LeisureDatabase.memory() => LeisureDatabase(NativeDatabase.memory());

  @override
  int get schemaVersion => 1;

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (_) async => _ensureSchema(),
        beforeOpen: (_) async => _ensureSchema(),
      );

  bool _schemaReady = false;

  Future<void> _ensureSchema() async {
    if (_schemaReady) return;
    await customStatement('''
      CREATE TABLE IF NOT EXISTS leisure_media_items (
        member_scope TEXT NOT NULL,
        id TEXT NOT NULL,
        media_type TEXT NOT NULL,
        uri TEXT NOT NULL,
        display_name TEXT NOT NULL,
        fingerprint TEXT NOT NULL DEFAULT '',
        duration_ms INTEGER NOT NULL DEFAULT 0,
        position_ms INTEGER NOT NULL DEFAULT 0,
        chapter_index INTEGER NOT NULL DEFAULT 0,
        paragraph_offset INTEGER NOT NULL DEFAULT 0,
        favorite INTEGER NOT NULL DEFAULT 0,
        encoding TEXT NOT NULL DEFAULT 'utf-8',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (member_scope, id)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS leisure_play_queue (
        member_scope TEXT NOT NULL,
        playlist_name TEXT NOT NULL DEFAULT 'default',
        item_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        PRIMARY KEY (member_scope, playlist_name, item_id)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS leisure_bookmarks (
        member_scope TEXT NOT NULL,
        id TEXT NOT NULL,
        item_id TEXT NOT NULL,
        chapter_index INTEGER NOT NULL DEFAULT 0,
        paragraph_offset INTEGER NOT NULL DEFAULT 0,
        snippet TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        PRIMARY KEY (member_scope, id)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS leisure_news_state (
        member_scope TEXT NOT NULL,
        article_key TEXT NOT NULL,
        is_read INTEGER NOT NULL DEFAULT 0,
        is_starred INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (member_scope, article_key)
      )
    ''');
    _schemaReady = true;
  }

  /// 对外确保建表完成。
  Future<void> ensureReady() => _ensureSchema();

  Future<void> upsertItem(LeisureMediaItem item) async {
    await _ensureSchema();
    await customStatement(
      '''
      INSERT INTO leisure_media_items (
        member_scope, id, media_type, uri, display_name, fingerprint,
        duration_ms, position_ms, chapter_index, paragraph_offset,
        favorite, encoding, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(member_scope, id) DO UPDATE SET
        media_type = excluded.media_type,
        uri = excluded.uri,
        display_name = excluded.display_name,
        fingerprint = excluded.fingerprint,
        duration_ms = excluded.duration_ms,
        position_ms = excluded.position_ms,
        chapter_index = excluded.chapter_index,
        paragraph_offset = excluded.paragraph_offset,
        favorite = excluded.favorite,
        encoding = excluded.encoding,
        updated_at = excluded.updated_at
      ''',
      <Object?>[
        item.memberScope,
        item.id,
        item.mediaType,
        item.uri,
        item.displayName,
        item.fingerprint,
        item.durationMs,
        item.positionMs,
        item.chapterIndex,
        item.paragraphOffset,
        item.favorite ? 1 : 0,
        item.encoding,
        item.updatedAt,
      ],
    );
    revision.value++;
  }

  Future<List<LeisureMediaItem>> listItems(
    String memberScope, {
    String? mediaType,
    bool latestOnly = false,
  }) async {
    await _ensureSchema();
    final rows = mediaType == null
        ? await customSelect(
            '''
            SELECT * FROM leisure_media_items
            WHERE member_scope = ?
            ORDER BY updated_at DESC ${latestOnly ? 'LIMIT 1' : ''}
            ''',
            variables: <Variable<Object>>[Variable.withString(memberScope)],
          ).get()
        : await customSelect(
            '''
            SELECT * FROM leisure_media_items
            WHERE member_scope = ? AND media_type = ?
            ORDER BY updated_at DESC ${latestOnly ? 'LIMIT 1' : ''}
            ''',
            variables: <Variable<Object>>[
              Variable.withString(memberScope),
              Variable.withString(mediaType),
            ],
          ).get();
    return rows
        .map(
          (r) => LeisureMediaItem(
            id: r.read<String>('id'),
            memberScope: r.read<String>('member_scope'),
            mediaType: r.read<String>('media_type'),
            uri: r.read<String>('uri'),
            displayName: r.read<String>('display_name'),
            fingerprint: r.read<String>('fingerprint'),
            durationMs: r.read<int>('duration_ms'),
            positionMs: r.read<int>('position_ms'),
            chapterIndex: r.read<int>('chapter_index'),
            paragraphOffset: r.read<int>('paragraph_offset'),
            favorite: r.read<int>('favorite') != 0,
            encoding: r.read<String>('encoding'),
            updatedAt: r.read<int>('updated_at'),
          ),
        )
        .toList(growable: false);
  }

  Future<LeisureMediaItem?> latestItem(String memberScope) async {
    final all = await listItems(memberScope, latestOnly: true);
    return all.isEmpty ? null : all.first;
  }

  Future<void> updateProgress({
    required String memberScope,
    required String itemId,
    int? positionMs,
    int? durationMs,
    int? chapterIndex,
    int? paragraphOffset,
    String? encoding,
  }) async {
    await _ensureSchema();
    final now = DateTime.now().millisecondsSinceEpoch;
    final sets = <String>['updated_at = ?'];
    final args = <Object?>[now];
    if (positionMs != null) {
      sets.add('position_ms = ?');
      args.add(positionMs);
    }
    if (durationMs != null) {
      sets.add('duration_ms = ?');
      args.add(durationMs);
    }
    if (chapterIndex != null) {
      sets.add('chapter_index = ?');
      args.add(chapterIndex);
    }
    if (paragraphOffset != null) {
      sets.add('paragraph_offset = ?');
      args.add(paragraphOffset);
    }
    if (encoding != null) {
      sets.add('encoding = ?');
      args.add(encoding);
    }
    args.add(memberScope);
    args.add(itemId);
    await customStatement(
      '''
      UPDATE leisure_media_items
      SET ${sets.join(', ')}
      WHERE member_scope = ? AND id = ?
      ''',
      args,
    );
    revision.value++;
  }

  Future<void> setFavorite({
    required String memberScope,
    required String itemId,
    required bool favorite,
  }) async {
    await _ensureSchema();
    await customStatement(
      '''
      UPDATE leisure_media_items
      SET favorite = ?, updated_at = ?
      WHERE member_scope = ? AND id = ?
      ''',
      <Object?>[
        favorite ? 1 : 0,
        DateTime.now().millisecondsSinceEpoch,
        memberScope,
        itemId,
      ],
    );
  }

  /// 移除条目记录（默认不删除用户原始文件）。
  Future<void> removeItem(String memberScope, String itemId) async {
    await _ensureSchema();
    await customStatement(
      'DELETE FROM leisure_bookmarks WHERE member_scope = ? AND item_id = ?',
      <Object?>[memberScope, itemId],
    );
    await customStatement(
      'DELETE FROM leisure_play_queue WHERE member_scope = ? AND item_id = ?',
      <Object?>[memberScope, itemId],
    );
    await customStatement(
      'DELETE FROM leisure_media_items WHERE member_scope = ? AND id = ?',
      <Object?>[memberScope, itemId],
    );
    revision.value++;
  }

  /// 替换播放队列。
  Future<void> replaceQueue(
    String memberScope,
    List<String> itemIds, {
    String playlistName = 'default',
  }) async {
    await _ensureSchema();
    await transaction(() async {
      await customStatement(
        'DELETE FROM leisure_play_queue WHERE member_scope = ? AND playlist_name = ?',
        <Object?>[memberScope, playlistName],
      );
      for (var i = 0; i < itemIds.length; i++) {
        await customStatement(
          '''
          INSERT OR REPLACE INTO leisure_play_queue
            (member_scope, playlist_name, item_id, position)
          VALUES (?, ?, ?, ?)
          ''',
          <Object?>[memberScope, playlistName, itemIds[i], i],
        );
      }
    });
  }

  Future<List<LeisureQueueEntry>> listQueue(
    String memberScope, {
    String playlistName = 'default',
  }) async {
    await _ensureSchema();
    final rows = await customSelect(
      '''
      SELECT member_scope, playlist_name, item_id, position
      FROM leisure_play_queue
      WHERE member_scope = ? AND playlist_name = ?
      ORDER BY position ASC
      ''',
      variables: <Variable<Object>>[
        Variable.withString(memberScope),
        Variable.withString(playlistName),
      ],
    ).get();
    return rows
        .map(
          (r) => LeisureQueueEntry(
            memberScope: r.read<String>('member_scope'),
            playlistName: r.read<String>('playlist_name'),
            itemId: r.read<String>('item_id'),
            position: r.read<int>('position'),
          ),
        )
        .toList(growable: false);
  }

  Future<void> addBookmark(LeisureBookmark bm) async {
    await _ensureSchema();
    await customStatement(
      '''
      INSERT OR REPLACE INTO leisure_bookmarks
        (member_scope, id, item_id, chapter_index, paragraph_offset, snippet, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ''',
      <Object?>[
        bm.memberScope,
        bm.id,
        bm.itemId,
        bm.chapterIndex,
        bm.paragraphOffset,
        bm.snippet,
        bm.createdAt,
      ],
    );
  }

  Future<List<LeisureBookmark>> listBookmarks(
    String memberScope,
    String itemId,
  ) async {
    await _ensureSchema();
    final rows = await customSelect(
      '''
      SELECT * FROM leisure_bookmarks
      WHERE member_scope = ? AND item_id = ?
      ORDER BY created_at DESC
      ''',
      variables: <Variable<Object>>[
        Variable.withString(memberScope),
        Variable.withString(itemId),
      ],
    ).get();
    return rows
        .map(
          (r) => LeisureBookmark(
            id: r.read<String>('id'),
            memberScope: r.read<String>('member_scope'),
            itemId: r.read<String>('item_id'),
            chapterIndex: r.read<int>('chapter_index'),
            paragraphOffset: r.read<int>('paragraph_offset'),
            snippet: r.read<String>('snippet'),
            createdAt: r.read<int>('created_at'),
          ),
        )
        .toList(growable: false);
  }

  Future<void> removeBookmark(String memberScope, String bookmarkId) async {
    await _ensureSchema();
    await customStatement(
      'DELETE FROM leisure_bookmarks WHERE member_scope = ? AND id = ?',
      <Object?>[memberScope, bookmarkId],
    );
  }

  /// 资讯已读/收藏按成员隔离。
  Future<void> setNewsState({
    required String memberScope,
    required String articleKey,
    bool? isRead,
    bool? isStarred,
  }) async {
    await _ensureSchema();
    final prev = await customSelect(
      '''
      SELECT is_read, is_starred FROM leisure_news_state
      WHERE member_scope = ? AND article_key = ?
      ''',
      variables: <Variable<Object>>[
        Variable.withString(memberScope),
        Variable.withString(articleKey),
      ],
    ).getSingleOrNull();
    final readVal = isRead ?? (prev != null && prev.read<int>('is_read') != 0);
    final starVal =
        isStarred ?? (prev != null && prev.read<int>('is_starred') != 0);
    await customStatement(
      '''
      INSERT OR REPLACE INTO leisure_news_state
        (member_scope, article_key, is_read, is_starred, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ''',
      <Object?>[
        memberScope,
        articleKey,
        readVal ? 1 : 0,
        starVal ? 1 : 0,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  /// 生成稳定的文件指纹（前 64KB + 文件大小），不读取整本大文件到内存。
  static Future<String> computeFileFingerprint(String filePath) async {
    try {
      final f = File(filePath);
      if (!await f.exists()) return '';
      final stat = await f.stat();
      final raf = await f.open();
      try {
        final sampleLen = stat.size < 65536 ? stat.size : 65536;
        final bytes = await raf.read(sampleLen);
        var hash = 2166136261;
        for (final b in bytes) {
          hash ^= b;
          hash = (hash * 16777619) & 0xFFFFFFFF;
        }
        return '${stat.size}_${hash.toRadixString(16)}';
      } finally {
        await raf.close();
      }
    } catch (_) {
      return '';
    }
  }

  /// 导出当前成员本地记录快照（不含文件内容与路径上传，仅本地备份辅助）。
  Future<String> debugExportMemberJson(String memberScope) async {
    final items = await listItems(memberScope);
    return jsonEncode(items.map((e) => e.toJson()).toList());
  }
}

/// 统一的本地成员作用域计算（空成员落到 `_local`）。
String leisureScopeOfMember(Map<String, dynamic>? currentMember) {
  final id = (currentMember?['id'] ?? '').toString().trim();
  return id.isEmpty ? '_local' : id;
}
