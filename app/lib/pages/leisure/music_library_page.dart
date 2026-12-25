import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';

import '../../services/local_playback.dart';
import '../../services/leisure_files.dart';
import '../../services/leisure_remote_service.dart';

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/leisure_store.dart';
import '../../services/music_background_service.dart';
import '../../utils/txt_reader_engine.dart';
import 'music_player_page.dart';
import 'music_search_page.dart';

enum _MusicSortMode {
  recent('最近添加'),
  name('按名称'),
  favoriteFirst('喜欢优先');

  const _MusicSortMode(this.label);
  final String label;
}

class MusicLibraryPage extends StatefulWidget {
  const MusicLibraryPage({
    super.key,
    required this.state,
    this.db,
    this.resumeId,
  });

  final AppState state;
  final LeisureDatabase? db;
  final String? resumeId;

  @override
  State<MusicLibraryPage> createState() => _MusicLibraryPageState();
}

class _MusicLibraryPageState extends State<MusicLibraryPage> {
  LeisureDatabase get _db => widget.db ?? LeisureDatabase.instance;
  String _lastScope = '';
  List<LeisureMediaItem> _tracks = const <LeisureMediaItem>[];
  final _audio = LocalPlayback.instance;
  bool _importing = false;

  void _changed() {
    if (mounted) setState(() {});
  }

  bool _loading = true;
  bool _repeatOne = false;
  bool _shuffle = false;
  bool _onlyFavorites = false;
  _MusicSortMode _sortMode = _MusicSortMode.recent;
  List<LeisureMediaItem> _activeQueue = const <LeisureMediaItem>[];
  double? _miniDragMs;

  String get _scope => leisureScopeOfMember(widget.state.currentMember);

  List<LeisureMediaItem> _applySort(List<LeisureMediaItem> items) {
    final list = List<LeisureMediaItem>.of(items);
    switch (_sortMode) {
      case _MusicSortMode.recent:
        list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      case _MusicSortMode.name:
        list.sort((a, b) => compareNaturalStrings(a.displayName, b.displayName));
      case _MusicSortMode.favoriteFirst:
        list.sort((a, b) {
          if (a.favorite != b.favorite) return a.favorite ? -1 : 1;
          return b.updatedAt.compareTo(a.updatedAt);
        });
    }
    return list;
  }

  ({String title, String subtitle}) _splitTrackDisplay(LeisureMediaItem track) {
    final raw = track.displayName.trim();
    final sourceTag = track.id.startsWith('remote-kugou-')
        ? '酷狗'
        : (track.id.startsWith('remote-')
            ? '在线'
            : (track.uri.startsWith('playlist://') ? '歌单清单' : '本地'));
    final sepIdx = raw.indexOf(' · ');
    if (sepIdx > 0 && sepIdx + 3 < raw.length) {
      return (
        title: raw.substring(0, sepIdx).trim(),
        subtitle: '${raw.substring(sepIdx + 3).trim()} · $sourceTag',
      );
    }
    final dashIdx = raw.indexOf(' - ');
    if (dashIdx > 0 && dashIdx + 3 < raw.length) {
      return (
        title: raw.substring(0, dashIdx).trim(),
        subtitle: '${raw.substring(dashIdx + 3).trim()} · $sourceTag',
      );
    }
    return (title: raw.isEmpty ? '未命名曲目' : raw, subtitle: sourceTag);
  }

  @override
  void initState() {
    super.initState();
    _lastScope = _scope;
    _audio.addListener(_changed);
    MusicCoverCache.instance.addListener(_changed);
    _repeatOne = _audio.player?.loopMode == LoopMode.one;
    _shuffle = _audio.player?.shuffleModeEnabled ?? false;
    widget.state.addListener(_onMemberCheck);
    _reload().then((_) {
      if (!mounted || widget.resumeId == null) return;
      for (final track in _tracks) {
        if (track.id != widget.resumeId) continue;
        if (_audio.current?.id == track.id) {
          if (_audio.player?.playing == false) unawaited(_audio.toggle());
        } else {
          final remote = LeisureRemoteService(widget.state.client);
          unawaited(
            _audio.start(
              _tracks,
              track,
              repeat: _repeatOne,
              shuffle: _shuffle,
              serverHeaders: remote.authHeaders,
              serverOrigin: remote.serverOrigin,
            ),
          );
        }
        break;
      }
    });
  }

  @override
  void dispose() {
    _audio.removeListener(_changed);
    MusicCoverCache.instance.removeListener(_changed);
    widget.state.removeListener(_onMemberCheck);
    super.dispose();
  }

  void _onMemberCheck() {
    final next = _scope;
    if (next != _lastScope) {
      // §4.1 切换账号立即清理上一人的播放状态。
      _lastScope = next;
      _audio.changeMember(next);
      _tracks = const <LeisureMediaItem>[];
      _reload();
    }
  }

  Future<void> _reload() async {
    final scope = _scope;
    final items = await _db.listItems(scope, mediaType: 'music');
    final sorted = _applySort(items);
    if (!mounted || scope != _scope) return;
    setState(() {
      _tracks = sorted;
      _loading = false;
    });
  }

  Future<void> _addTrackDialog() async {
    if (_importing) return;
    final scope = _scope;
    setState(() => _importing = true);
    var failed = 0;
    try {
      final files = await FilePicker.pickFiles(type: FileType.audio);
      for (final file in files) {
        if (!mounted || scope != _scope) break;
        try {
          final item = await importMedia(file, scope, book: false);
          try {
            await _db.upsertItem(item);
          } catch (_) {
            await removeMediaCopy(item);
            rethrow;
          }
        } catch (_) {
          failed++;
        }
      }
    } catch (_) {
      failed++;
    } finally {
      if (mounted && scope == _scope) {
        await _reload();
        if (mounted && scope == _scope) {
          await _db.replaceQueue(scope, _tracks.map((e) => e.id).toList());
          if (failed > 0 && mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text('$failed 项导入失败，请检查文件和剩余空间')));
          }
        }
      }
      if (mounted) setState(() => _importing = false);
    }
  }

  String? _extractKugouHash(LeisureMediaItem track) {
    if (track.id.startsWith('remote-kugou-kugou:')) {
      return track.id.substring('remote-kugou-kugou:'.length);
    }
    if (track.id.startsWith('remote-kugou-')) {
      return track.id.substring('remote-kugou-'.length);
    }
    final m = RegExp(r'kugou(?::|%3A)([A-Za-z0-9]+)', caseSensitive: false)
        .firstMatch(track.uri);
    return m?.group(1);
  }

  LeisureMediaItem _withUri(LeisureMediaItem t, String nextUri) => LeisureMediaItem(
    id: t.id,
    memberScope: t.memberScope,
    mediaType: t.mediaType,
    uri: nextUri,
    displayName: t.displayName,
    fingerprint: t.fingerprint,
    durationMs: t.durationMs,
    favorite: t.favorite,
    updatedAt: t.updatedAt,
  );

  Future<void> _playTrack(
    List<LeisureMediaItem> queue,
    LeisureMediaItem track,
  ) async {
    _activeQueue = List<LeisureMediaItem>.of(queue);
    final remote = LeisureRemoteService(widget.state.client);
    final hash = _extractKugouHash(track);
    if (hash != null && hash.isNotEmpty && widget.state.isConfigured) {
      try {
        final resolved = await remote.resolveKugouPlayUrl(hash);
        if (resolved.directUrl.isNotEmpty) {
          final directItem = _withUri(track, resolved.directUrl);
          final directQueue = queue
              .map((e) => e.id == track.id ? directItem : e)
              .toList(growable: false);
          try {
            await _audio.start(
              directQueue,
              directItem,
              repeat: _repeatOne,
              shuffle: _shuffle,
              serverHeaders: const <String, String>{},
              serverOrigin: '',
            );
            return;
          } catch (_) {
            // 直连酷狗 CDN 失败（如防盗链 403）自动降级走服务端代理流
          }
        }
        final proxyItem = _withUri(track, resolved.proxyUrl);
        final proxyQueue = queue
            .map((e) => e.id == track.id ? proxyItem : e)
            .toList(growable: false);
        await _audio.start(
          proxyQueue,
          proxyItem,
          repeat: _repeatOne,
          shuffle: _shuffle,
          serverHeaders: remote.authHeaders,
          serverOrigin: remote.serverOrigin,
        );
        return;
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(msg),
              action: msg.contains('过期') || msg.contains('扫码') || msg.contains('登录')
                  ? SnackBarAction(label: '去扫码', onPressed: _showKugouSheet)
                  : null,
            ),
          );
        }
        return;
      }
    }
    await _audio.start(
      queue,
      track,
      repeat: _repeatOne,
      shuffle: _shuffle,
      serverHeaders: remote.authHeaders,
      serverOrigin: remote.serverOrigin,
    );
  }

  Future<void> _openSearchPage() async {
    if (!widget.state.isConfigured) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先连接服务器再在线搜歌')),
      );
      return;
    }
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => MusicSearchPage(
          state: widget.state,
          savedIds: _tracks.map((e) => e.id).toSet(),
          onPlayRemoteTrack: (results, track) async {
            final remote = LeisureRemoteService(widget.state.client);
            final now = DateTime.now().millisecondsSinceEpoch;
            final queue = results
                .map(
                  (t) => LeisureMediaItem(
                    id: 'remote-${t.provider}-${t.id}',
                    memberScope: _scope,
                    mediaType: 'music',
                    uri: remote.resolveStreamUrl(t.streamUrl),
                    displayName:
                        t.artist.isEmpty ? t.title : '${t.title} · ${t.artist}',
                    fingerprint: t.streamUrl,
                    durationMs: t.durationSec * 1000,
                    updatedAt: now,
                  ),
                )
                .toList(growable: false);
            final target = queue.firstWhere(
              (e) => e.id == 'remote-${track.provider}-${track.id}',
              orElse: () => queue.first,
            );
            await _playTrack(queue, target);
          },
          onSaveRemoteTrack: _saveRemoteTrack,
        ),
      ),
    );
  }

  void _openPlayerPage() {
    if (_audio.current == null) return;
    Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => MusicPlayerPage(
          state: widget.state,
          onToggleFavorite: _toggleFav,
          onSelectQueueTrack: (q, t) => _playTrack(q, t),
        ),
      ),
    );
  }

  Future<void> _saveRemoteTrack(LeisureRemoteTrack t) async {
    final remote = LeisureRemoteService(widget.state.client);
    final resolved = remote.resolveStreamUrl(t.streamUrl);
    final display = t.artist.isEmpty ? t.title : '${t.title} · ${t.artist}';
    final item = LeisureMediaItem(
      id: 'remote-${t.provider}-${t.id}',
      memberScope: _scope,
      mediaType: 'music',
      uri: resolved,
      displayName: display,
      fingerprint: resolved,
      durationMs: t.durationSec * 1000,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await _db.upsertItem(item);
    await _reload();
    if (mounted) {
      await _db.replaceQueue(_scope, _tracks.map((e) => e.id).toList());
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已加入曲库：${t.title}')),
      );
    }
  }

  Future<void> _showKugouSheet() async {
    if (!widget.state.isConfigured) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先连接服务器再登录酷狗账号')),
      );
      return;
    }
    final remote = LeisureRemoteService(widget.state.client);
    KugouStatus? status;
    List<KugouPlaylist> playlists = const [];
    String? qrKey;
    Uint8List? qrBytes;
    String? qrTip;
    String? err;
    bool loading = true;
    bool busy = false;
    Timer? pollTimer;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final cs = Theme.of(ctx).colorScheme;

          Future<void> loadAll() async {
            setModalState(() {
              loading = true;
              err = null;
            });
            try {
              final st = await remote.getKugouStatus();
              List<KugouPlaylist> pls = const [];
              if (st.configured && st.loggedIn) {
                try {
                  pls = await remote.listKugouPlaylists();
                } catch (_) {}
              }
              if (!ctx.mounted) return;
              setModalState(() {
                status = st;
                playlists = pls;
                loading = false;
              });
            } catch (e) {
              if (!ctx.mounted) return;
              setModalState(() {
                loading = false;
                err = e.toString().replaceFirst('Exception: ', '');
              });
            }
          }

          if (loading && status == null && err == null) {
            unawaited(loadAll());
          }

          Future<void> startQrLogin() async {
            pollTimer?.cancel();
            setModalState(() {
              busy = true;
              err = null;
              qrTip = '正在生成酷狗登录二维码…';
            });
            try {
              final qr = await remote.createKugouQr();
              final rawB64 = qr.qrImg
                  .replaceFirst(RegExp(r'^data:image\/[^;]+;base64,'), '')
                  .trim();
              final bytes = rawB64.isNotEmpty ? base64Decode(rawB64) : null;
              if (!ctx.mounted) return;
              setModalState(() {
                qrKey = qr.key;
                qrBytes = bytes;
                qrTip = '请打开手机「酷狗音乐」App 扫一扫登录';
                busy = false;
              });
              pollTimer = Timer.periodic(const Duration(seconds: 2), (t) async {
                final k = qrKey;
                if (k == null || !ctx.mounted) {
                  t.cancel();
                  return;
                }
                try {
                  final ck = await remote.checkKugouQr(k);
                  if (!ctx.mounted) {
                    t.cancel();
                    return;
                  }
                  setModalState(() => qrTip = ck.message);
                  if (ck.loggedIn) {
                    t.cancel();
                    qrKey = null;
                    qrBytes = null;
                    await loadAll();
                  } else if (ck.status == 0) {
                    t.cancel();
                  }
                } catch (_) {
                  // 单次轮询网络抖动不中断
                }
              });
            } catch (e) {
              if (!ctx.mounted) return;
              setModalState(() {
                busy = false;
                err = e.toString().replaceFirst('Exception: ', '');
              });
            }
          }

          Future<void> importKugouPlaylist(KugouPlaylist pl) async {
            if (busy) return;
            setModalState(() {
              busy = true;
              err = null;
            });
            try {
              final tracks = await remote.listKugouPlaylistTracks(pl.id);
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              var count = 0;
              for (final t in tracks) {
                final resolved = remote.resolveStreamUrl(t.streamUrl);
                final display =
                    t.artist.isEmpty ? t.title : '${t.title} · ${t.artist}';
                final item = LeisureMediaItem(
                  id: 'remote-${t.provider}-${t.id}',
                  memberScope: _scope,
                  mediaType: 'music',
                  uri: resolved,
                  displayName: display,
                  fingerprint: resolved,
                  durationMs: t.durationSec * 1000,
                  favorite: pl.isLiked,
                  updatedAt: nowMs + count,
                );
                await _db.upsertItem(item);
                count++;
              }
              await _reload();
              if (mounted) {
                await _db.replaceQueue(_scope, _tracks.map((e) => e.id).toList());
              }
              if (!ctx.mounted) return;
              setModalState(() => busy = false);
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('已导入「${pl.name}」共 $count 首到你的专属曲库')),
                );
              }
            } catch (e) {
              if (!ctx.mounted) return;
              setModalState(() {
                busy = false;
                err = e.toString().replaceFirst('Exception: ', '');
              });
            }
          }

          return SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.80,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      children: [
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                '酷狗音乐（成员独立账号）',
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            if (status?.loggedIn == true)
                              TextButton(
                                onPressed: busy
                                    ? null
                                    : () async {
                                        await remote.logoutKugou();
                                        await loadAll();
                                      },
                                child: const Text('退出登录'),
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '音频默认手机直连酷狗 CDN 播放（不占服务器流量），你的歌单与「我喜欢」仅本人可见',
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                        ),
                        const SizedBox(height: 12),
                        if (err != null)
                          Container(
                            padding: const EdgeInsets.all(10),
                            margin: const EdgeInsets.only(bottom: 10),
                            decoration: BoxDecoration(
                              color: cs.errorContainer,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              err!,
                              style: TextStyle(color: cs.onErrorContainer, fontSize: 12),
                            ),
                          ),
                        if (status?.configured != true)
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Text(
                              '服务端尚未启动酷狗旁挂容器（KUGOU_API_URL 未配置）。请按升级说明在服务器启动 docker-compose.kugou.yml 后刷新。',
                              style: TextStyle(fontSize: 13),
                            ),
                          )
                        else ...[
                          if (status?.authExpired == true)
                            Container(
                              padding: const EdgeInsets.all(12),
                              margin: const EdgeInsets.only(bottom: 10),
                              decoration: BoxDecoration(
                                color: cs.errorContainer,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                children: [
                                  Icon(Icons.warning_amber_rounded, color: cs.error),
                                  const SizedBox(width: 8),
                                  const Expanded(
                                    child: Text(
                                      '酷狗登录已过期（20017/20018），请重新扫码恢复播放与歌单同步',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          if (status?.loggedIn == true) ...[
                            Card(
                              margin: EdgeInsets.zero,
                              child: Column(
                                children: [
                                  ListTile(
                                    leading: CircleAvatar(
                                      backgroundColor: cs.primaryContainer,
                                      child: Icon(Icons.verified_user_outlined, color: cs.primary),
                                    ),
                                    title: Text(status!.nickname),
                                    subtitle: Text(
                                      status!.vipType > 0 ? '酷狗 VIP 已生效 · 直连播放' : '酷狗已登录 · 直连播放',
                                    ),
                                  ),
                                  SwitchListTile(
                                    title: const Text('允许家人借用播放音源'),
                                    subtitle: const Text(
                                      '开启后家人可借用你的会员通道搜歌播放，但绝不共享你的歌单与「我喜欢」',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                    value: status!.shareStreamWithFamily,
                                    onChanged: busy
                                        ? null
                                        : (v) async {
                                            final next = await remote.setKugouShareStream(v);
                                            if (ctx.mounted) {
                                              setModalState(() => status = next);
                                            }
                                          },
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 14),
                            Text(
                              '同步我的酷狗歌单（${playlists.length} 个）',
                              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 6),
                            if (playlists.isEmpty)
                              Text(
                                '暂未拉取到歌单，可点上方退出后重新扫码刷新',
                                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                              )
                            else
                              for (final pl in playlists)
                                ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  leading: Icon(
                                    pl.isLiked
                                        ? Icons.favorite_rounded
                                        : Icons.queue_music_rounded,
                                    color: pl.isLiked ? cs.error : cs.primary,
                                  ),
                                  title: Text(pl.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  subtitle: Text('${pl.count} 首'),
                                  trailing: FilledButton.tonal(
                                    onPressed: busy ? null : () => importKugouPlaylist(pl),
                                    child: const Text('导入'),
                                  ),
                                ),
                          ] else ...[
                            if (status?.usingSharedStream == true)
                              Container(
                                padding: const EdgeInsets.all(10),
                                margin: const EdgeInsets.only(bottom: 10),
                                decoration: BoxDecoration(
                                  color: cs.primaryContainer.withValues(alpha: 0.45),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  '当前已可借用「${status!.sharedFromNickname ?? '家人'}」的酷狗音源搜歌播放，你自己的喜欢与自建歌单完全独立。如需同步你自己的酷狗歌单，可扫码登录：',
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                            FilledButton.icon(
                              onPressed: busy ? null : startQrLogin,
                              icon: const Icon(Icons.qr_code_rounded),
                              label: Text(qrBytes == null ? '生成酷狗扫码登录二维码' : '刷新二维码'),
                            ),
                            if (qrBytes != null) ...[
                              const SizedBox(height: 14),
                              Center(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(12),
                                  child: Image.memory(qrBytes!, width: 200, height: 200),
                                ),
                              ),
                            ],
                            if (qrTip != null) ...[
                              const SizedBox(height: 8),
                              Center(
                                child: Text(
                                  qrTip!,
                                  style: TextStyle(fontSize: 13, color: cs.primary),
                                ),
                              ),
                            ],
                          ],
                        ],
                      ],
                    ),
            ),
          );
        },
      ),
    );
    pollTimer?.cancel();
  }

  Future<void> _showPlaylistImportSheet() async {
    final remote = LeisureRemoteService(widget.state.client);
    final textCtrl = TextEditingController();
    List<({String title, String artist, LeisureRemoteTrack? matched})> parsed =
        const [];
    final selected = <int>{};
    bool busy = false;
    String? err;

    List<({String title, String artist, LeisureRemoteTrack? matched})>
    parseLocalLines(String raw) {
      final out = <({String title, String artist, LeisureRemoteTrack? matched})>[];
      for (final line in raw.split(RegExp(r'\r?\n'))) {
        final cleaned = line.trim().replaceFirst(RegExp(r'^\d+[\.\)、\s]+'), '').trim();
        if (cleaned.isEmpty || cleaned.startsWith('http')) continue;
        final m = RegExp(r'^(.+?)\s*[-—–·\/]\s*(.+)$').firstMatch(cleaned);
        if (m != null) {
          out.add((title: m.group(1)!.trim(), artist: m.group(2)!.trim(), matched: null));
        } else {
          out.add((title: cleaned, artist: '', matched: null));
        }
      }
      return out;
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final cs = Theme.of(ctx).colorScheme;

          Future<void> runVision(ImageSource src) async {
            if (busy) return;
            if (!widget.state.isConfigured) {
              setModalState(() => err = '请先连接服务器再使用 AI 识图提取歌单');
              return;
            }
            try {
              final picker = ImagePicker();
              final file = await picker.pickImage(
                source: src,
                maxWidth: 1600,
                maxHeight: 1600,
                imageQuality: 80,
              );
              if (file == null) return;
              final bytes = await file.readAsBytes();
              if (bytes.isEmpty) return;
              final lower = file.name.toLowerCase();
              final mime = lower.endsWith('.png')
                  ? 'image/png'
                  : (lower.endsWith('.webp') ? 'image/webp' : 'image/jpeg');
              setModalState(() {
                busy = true;
                err = null;
              });
              final list = await remote.importPlaylist(
                imageBase64: base64Encode(bytes),
                imageMime: mime,
              );
              if (!ctx.mounted) return;
              setModalState(() {
                parsed = list;
                selected
                  ..clear()
                  ..addAll([
                    for (var i = 0; i < list.length; i++)
                      if (list[i].matched != null && list[i].matched!.streamUrl.isNotEmpty) i,
                  ]);
                busy = false;
                if (list.isEmpty) {
                  err = '未在截图中识别到歌曲，请换一张清晰的歌单截图';
                } else if (selected.isEmpty) {
                  err = '已识别 ${list.length} 首，但均未匹配到可播音源（请先登录酷狗或检查在线音源配置）';
                }
              });
            } catch (e) {
              if (!ctx.mounted) return;
              setModalState(() {
                busy = false;
                err = e.toString().replaceFirst('Exception: ', '');
              });
            }
          }

          Future<void> runTextParse() async {
            final raw = textCtrl.text.trim();
            if (raw.isEmpty || busy) return;
            setModalState(() {
              busy = true;
              err = null;
            });
            try {
              final list = widget.state.isConfigured
                  ? await remote.importPlaylist(text: raw)
                  : parseLocalLines(raw);
              if (!ctx.mounted) return;
              setModalState(() {
                parsed = list;
                selected
                  ..clear()
                  ..addAll([
                    for (var i = 0; i < list.length; i++)
                      if (list[i].matched != null && list[i].matched!.streamUrl.isNotEmpty) i,
                  ]);
                busy = false;
                if (list.isEmpty) {
                  err = '未解析到有效歌名，请按每行「歌名 - 歌手」粘贴';
                } else if (selected.isEmpty) {
                  err = '已解析 ${list.length} 首，但均未匹配到可播音源（请先登录酷狗或检查在线音源配置）';
                }
              });
            } catch (e) {
              // 网络异常回退本地解析（仅展示未匹配列表，不生成无法播放的假收藏）
              final fallback = parseLocalLines(raw);
              if (!ctx.mounted) return;
              setModalState(() {
                parsed = fallback;
                selected.clear();
                busy = false;
                err = fallback.isEmpty
                    ? e.toString().replaceFirst('Exception: ', '')
                    : '服务端音源匹配失败，无法加入可播放曲库：${e.toString().replaceFirst('Exception: ', '')}';
              });
            }
          }

          Future<void> commitSelected() async {
            if (selected.isEmpty) return;
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            var added = 0;
            for (final idx in selected) {
              if (idx < 0 || idx >= parsed.length) continue;
              final entry = parsed[idx];
              final m = entry.matched;
              if (m == null || m.streamUrl.isEmpty) continue;
              final display = entry.artist.isEmpty
                  ? entry.title
                  : '${entry.title} · ${entry.artist}';
              final uri = remote.resolveStreamUrl(m.streamUrl);
              final itemId = m.id.isNotEmpty
                  ? 'remote-${m.provider}-${m.id}'
                  : 'fav-${display.hashCode.abs()}';
              final item = LeisureMediaItem(
                id: itemId,
                memberScope: _scope,
                mediaType: 'music',
                uri: uri,
                displayName: display,
                fingerprint: uri,
                durationMs: m.durationSec * 1000,
                favorite: true,
                updatedAt: nowMs + added,
              );
              await _db.upsertItem(item);
              added++;
            }
            await _reload();
            if (mounted) {
              await _db.replaceQueue(_scope, _tracks.map((e) => e.id).toList());
            }
            if (ctx.mounted) Navigator.pop(ctx);
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('已批量添加 $added 首歌曲到「我喜欢」')),
              );
            }
          }

          return SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.78,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                0,
                16,
                12 + MediaQuery.viewInsetsOf(ctx).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    '导入歌单 / AI 识图批量喜欢',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '支持酷狗/网易云/QQ音乐「我喜欢」截图 AI 批量识别，或直接粘贴歌单列表导入',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.tonalIcon(
                          onPressed: busy ? null : () => runVision(ImageSource.gallery),
                          icon: const Icon(Icons.photo_library_outlined, size: 18),
                          label: const Text('相册选歌单截图'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: busy ? null : () => runVision(ImageSource.camera),
                          icon: const Icon(Icons.photo_camera_outlined, size: 18),
                          label: const Text('拍照识别'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: textCtrl,
                    minLines: 2,
                    maxLines: 3,
                    decoration: InputDecoration(
                      hintText: '或粘贴歌单文本（每行如：晴天 - 周杰伦）',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      suffixIcon: IconButton(
                        tooltip: '解析歌单',
                        onPressed: busy ? null : runTextParse,
                        icon: const Icon(Icons.auto_awesome_outlined),
                      ),
                    ),
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 6),
                    Text(err!, style: TextStyle(fontSize: 12, color: cs.error)),
                  ],
                  const SizedBox(height: 8),
                  Expanded(
                    child: busy
                        ? const Center(child: CircularProgressIndicator())
                        : parsed.isEmpty
                        ? Center(
                            child: Text(
                              '选择一张歌单截图或粘贴歌曲列表后，这里会列出待导入曲目',
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          )
                        : ListView.builder(
                            itemCount: parsed.length,
                            itemBuilder: (_, i) {
                              final item = parsed[i];
                              final playable =
                                  item.matched != null && item.matched!.streamUrl.isNotEmpty;
                              final checked = playable && selected.contains(i);
                              return CheckboxListTile(
                                dense: true,
                                value: checked,
                                onChanged: !playable
                                    ? null
                                    : (v) => setModalState(() {
                                        if (v == true) {
                                          selected.add(i);
                                        } else {
                                          selected.remove(i);
                                        }
                                      }),
                                title: Text(
                                  item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  playable
                                      ? '${item.artist.isEmpty ? '已匹配音源' : item.artist} · 可在线播放'
                                      : '${item.artist.isEmpty ? '' : '${item.artist} · '}未匹配到可播音源（已跳过，不生成假收藏）',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: playable ? cs.primary : cs.error,
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                  if (parsed.isNotEmpty)
                    FilledButton.icon(
                      onPressed: selected.isEmpty ? null : commitSelected,
                      icon: const Icon(Icons.favorite_rounded, size: 18),
                      label: Text('批量加入我喜欢（${selected.length} 首）'),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
    textCtrl.dispose();
  }

  Future<void> _showOnlineMusicSheet() async {
    final remote = LeisureRemoteService(widget.state.client);
    final ctrl = TextEditingController();
    LeisureSearchResult<LeisureRemoteTrack>? result;
    String? err;
    bool loading = true;
    bool booted = false;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          Future<void> runSearch() async {
            setModalState(() {
              loading = true;
              err = null;
            });
            try {
              final r = await remote.searchMusic(ctrl.text);
              if (ctx.mounted) {
                setModalState(() {
                  result = r;
                  loading = false;
                });
              }
            } catch (e) {
              if (ctx.mounted) {
                setModalState(() {
                  err = e.toString().replaceFirst('Exception: ', '');
                  loading = false;
                });
              }
            }
          }

          if (!booted) {
            booted = true;
            unawaited(runSearch());
          }

          final cs = Theme.of(ctx).colorScheme;
          final items = result?.items ?? const <LeisureRemoteTrack>[];
          return SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.78,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                0,
                16,
                MediaQuery.of(ctx).viewInsets.bottom + 12,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const Text(
                        '在线音源',
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(width: 8),
                      if (result != null)
                        Expanded(
                          child: Text(
                            result!.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: ctrl,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => runSearch(),
                    decoration: InputDecoration(
                      hintText: '搜索歌名、歌手或电台关键词',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      suffixIcon: IconButton(
                        tooltip: '搜索',
                        onPressed: loading ? null : runSearch,
                        icon: const Icon(Icons.search_rounded),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: loading
                        ? const Center(child: CircularProgressIndicator())
                        : err != null
                        ? Center(
                            child: Text(
                              err!,
                              style: TextStyle(fontSize: 13, color: cs.error),
                            ),
                          )
                        : items.isEmpty
                        ? Center(
                            child: Text(
                              '未找到匹配曲目，换个关键词试试',
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                          )
                        : ListView.separated(
                            itemCount: items.length,
                            separatorBuilder: (_, _) => const Divider(height: 1),
                            itemBuilder: (_, i) {
                              final t = items[i];
                              return ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(
                                  t.isLive
                                      ? Icons.radio_rounded
                                      : Icons.music_note_rounded,
                                  color: cs.primary,
                                ),
                                title: Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  t.artist.isEmpty ? t.album : t.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12),
                                ),
                                trailing: IconButton(
                                  tooltip: '加入曲库',
                                  icon: const Icon(Icons.add_circle_outline_rounded),
                                  onPressed: () => _saveRemoteTrack(t),
                                ),
                                onTap: () {
                                  final resolved = remote.resolveStreamUrl(t.streamUrl);
                                  final temp = LeisureMediaItem(
                                    id: 'remote-${t.provider}-${t.id}',
                                    memberScope: _scope,
                                    mediaType: 'music',
                                    uri: resolved,
                                    displayName: t.artist.isEmpty
                                        ? t.title
                                        : '${t.title} · ${t.artist}',
                                    fingerprint: resolved,
                                    durationMs: t.durationSec * 1000,
                                    updatedAt: DateTime.now().millisecondsSinceEpoch,
                                  );
                                  unawaited(_playTrack([temp], temp));
                                  Navigator.pop(ctx);
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    ctrl.dispose();
  }

  Future<void> _toggleFav(LeisureMediaItem track) async {
    await _db.setFavorite(
      memberScope: _scope,
      itemId: track.id,
      favorite: !track.favorite,
    );
    await _reload();
  }

  Future<void> _removeTrack(LeisureMediaItem track) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移出曲库？'),
        content: Text('移除「${track.displayName}」的应用内副本，保留手机原文件。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted || track.memberScope != _scope) return;
    if (_audio.current != null) _audio.reset();
    await _db.removeItem(track.memberScope, track.id);
    await removeMediaCopy(track);
    await _reload();
  }

  Future<void> _showPlayQueueSheet(List<LeisureMediaItem> fallbackQueue) async {
    final queue = _activeQueue.isNotEmpty ? _activeQueue : fallbackQueue;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final cs = Theme.of(ctx).colorScheme;
          final currentId = _audio.current?.id;
          return SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.66,
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '当前播放列表（${queue.length} 首）',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          setState(() {
                            if (_shuffle) {
                              _shuffle = false;
                              _repeatOne = true;
                            } else if (_repeatOne) {
                              _repeatOne = false;
                            } else {
                              _shuffle = true;
                            }
                          });
                          _audio.player?.setShuffleModeEnabled(_shuffle);
                          _audio.player?.setLoopMode(
                            _repeatOne ? LoopMode.one : LoopMode.all,
                          );
                          setModalState(() {});
                        },
                        icon: Icon(
                          _shuffle
                              ? Icons.shuffle_rounded
                              : _repeatOne
                              ? Icons.repeat_one_rounded
                              : Icons.repeat_rounded,
                          size: 17,
                        ),
                        label: Text(
                          _shuffle ? '随机播放' : (_repeatOne ? '单曲循环' : '列表循环'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: queue.isEmpty
                      ? Center(
                          child: Text(
                            '播放列表为空',
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        )
                      : ListView.separated(
                          itemCount: queue.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 1,
                            indent: 16,
                            endIndent: 16,
                            color: cs.outlineVariant.withValues(alpha: 0.35),
                          ),
                          itemBuilder: (_, i) {
                            final item = queue[i];
                            final playing = item.id == currentId;
                            final parts = _splitTrackDisplay(item);
                            return ListTile(
                              dense: true,
                              leading: playing
                                  ? Icon(Icons.graphic_eq_rounded, color: cs.primary, size: 20)
                                  : SizedBox(
                                      width: 24,
                                      child: Text(
                                        '${i + 1}',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                              title: Text(
                                parts.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: playing ? FontWeight.w700 : FontWeight.w500,
                                  color: playing ? cs.primary : cs.onSurface,
                                ),
                              ),
                              subtitle: Text(
                                parts.subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              onTap: () {
                                Navigator.pop(ctx);
                                if (playing) {
                                  unawaited(_audio.toggle());
                                } else {
                                  unawaited(_playTrack(queue, item));
                                }
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget? _controls(ColorScheme cs, List<LeisureMediaItem> visible) {
    final player = _audio.player;
    final track = _audio.current;
    if (player == null || track == null || track.memberScope != _scope) {
      return null;
    }
    final parts = _splitTrackDisplay(track);
    String time(Duration d) =>
        '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, "0")}';
    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(11),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [cs.primary, cs.tertiary],
                      ),
                    ),
                    child: Icon(
                      Icons.album_rounded,
                      color: cs.onPrimary,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: _openPlayerPage,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              parts.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              '${parts.subtitle} · 点此看歌词',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '上一首',
                    visualDensity: VisualDensity.compact,
                    onPressed: player.seekToPrevious,
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  IconButton(
                    tooltip: player.playing ? '暂停' : '播放',
                    onPressed: _audio.toggle,
                    icon: Icon(
                      player.playing
                          ? Icons.pause_circle_filled_rounded
                          : Icons.play_circle_filled_rounded,
                      size: 34,
                      color: cs.primary,
                    ),
                  ),
                  IconButton(
                    tooltip: '下一首',
                    visualDensity: VisualDensity.compact,
                    onPressed: player.seekToNext,
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                  IconButton(
                    key: const ValueKey('music_queue_btn'),
                    tooltip: '播放列表',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _showPlayQueueSheet(visible),
                    icon: const Icon(Icons.queue_music_rounded),
                  ),
                  PopupMenuButton<int>(
                    tooltip: '定时停止',
                    icon: Icon(
                      Icons.timer_outlined,
                      size: 20,
                      color: _audio.timerActive ? cs.primary : cs.onSurfaceVariant,
                    ),
                    onSelected: (n) => _audio.sleepAfter(n == 0 ? null : n),
                    itemBuilder: (_) => [
                      for (final n in [15, 30, 60, 0])
                        PopupMenuItem(
                          value: n,
                          child: Text(n == 0 ? '取消定时' : '$n 分钟后停止'),
                        ),
                    ],
                  ),
                ],
              ),
              StreamBuilder<Duration?>(
                stream: player.durationStream,
                builder: (context, durSnap) {
                  final d = durSnap.data ??
                      player.duration ??
                      Duration(milliseconds: track.durationMs > 0 ? track.durationMs : 0);
                  final maxMs = d.inMilliseconds > 0 ? d.inMilliseconds.toDouble() : 1.0;
                  return StreamBuilder<Duration>(
                    stream: player.positionStream,
                    builder: (context, snapshot) {
                      final rawPos = snapshot.data ?? player.position;
                      final currentMs = (_miniDragMs ?? rawPos.inMilliseconds.toDouble())
                          .clamp(0.0, maxMs);
                      return Row(
                        children: [
                          Text(
                            time(Duration(milliseconds: currentMs.round())),
                            style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                          ),
                          Expanded(
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 3,
                                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                                overlayShape: const RoundSliderOverlayShape(overlayRadius: 13),
                              ),
                              child: Slider(
                                value: currentMs,
                                min: 0,
                                max: maxMs,
                                onChanged: d.inMilliseconds > 0
                                    ? (v) => setState(() => _miniDragMs = v)
                                    : null,
                                onChangeEnd: d.inMilliseconds > 0
                                    ? (v) async {
                                        setState(() => _miniDragMs = null);
                                        await _audio.seek(Duration(milliseconds: v.round()));
                                      }
                                    : null,
                              ),
                            ),
                          ),
                          Text(
                            time(d),
                            style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _musicQuickEntry({
    Key? key,
    required ColorScheme cs,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Material(
      key: key,
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 17, color: cs.primary),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final favCount = _tracks.where((t) => t.favorite).length;
    final filtered = _onlyFavorites
        ? _tracks.where((t) => t.favorite).toList(growable: false)
        : _tracks;
    final visible = _applySort(filtered);
    return Scaffold(
      appBar: AppBar(
        title: const Text('音乐'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('music_online_btn'),
            tooltip: '在线搜歌',
            onPressed: _openSearchPage,
            icon: const Icon(Icons.search_rounded),
          ),
          IconButton(
            key: const ValueKey('music_kugou_btn'),
            tooltip: '酷狗账号与歌单',
            onPressed: _showKugouSheet,
            icon: const Icon(Icons.qr_code_2_rounded),
          ),
        ],
      ),
      bottomNavigationBar: _controls(cs, visible),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: <Widget>[
                // 柔和音乐总览卡（一键播放全部 + 统计）
                Container(
                  margin: const EdgeInsets.fromLTRB(14, 8, 14, 8),
                  padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        cs.primaryContainer.withValues(alpha: 0.65),
                        cs.secondaryContainer.withValues(alpha: 0.45),
                      ],
                    ),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              _onlyFavorites ? '我喜欢的音乐' : '我的专属曲库',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w800,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '共 ${_tracks.length} 首 · 喜欢 $favCount 首 · 成员独立',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (visible.isNotEmpty)
                        FilledButton.icon(
                          onPressed: () => _playTrack(visible, visible.first),
                          icon: const Icon(Icons.play_arrow_rounded, size: 19),
                          label: const Text('播放全部'),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                    ],
                  ),
                ),
                // 轻量快捷入口条（酷狗歌单 / 识图导入 / 本地音频）
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: _musicQuickEntry(
                          cs: cs,
                          icon: Icons.queue_music_rounded,
                          label: '酷狗歌单',
                          onTap: _showKugouSheet,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _musicQuickEntry(
                          key: const ValueKey('music_import_playlist_btn'),
                          cs: cs,
                          icon: Icons.playlist_add_rounded,
                          label: '识图/导入',
                          onTap: _showPlaylistImportSheet,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _musicQuickEntry(
                          key: const ValueKey('music_add_btn'),
                          cs: cs,
                          icon: Icons.audio_file_outlined,
                          label: '本地音频',
                          onTap: _addTrackDialog,
                        ),
                      ),
                    ],
                  ),
                ),
                // 筛选 + 多样排序工具行
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 10, 4),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: <Widget>[
                              ChoiceChip(
                                label: Text('全部 (${_tracks.length})'),
                                selected: !_onlyFavorites,
                                onSelected: (_) =>
                                    setState(() => _onlyFavorites = false),
                                visualDensity: VisualDensity.compact,
                              ),
                              const SizedBox(width: 6),
                              ChoiceChip(
                                avatar: Icon(
                                  _onlyFavorites
                                      ? Icons.favorite_rounded
                                      : Icons.favorite_border_rounded,
                                  size: 14,
                                ),
                                label: Text('喜欢 ($favCount)'),
                                selected: _onlyFavorites,
                                onSelected: (_) =>
                                    setState(() => _onlyFavorites = true),
                                visualDensity: VisualDensity.compact,
                              ),
                              const SizedBox(width: 6),
                              FilterChip(
                                avatar: const Icon(Icons.shuffle_rounded, size: 14),
                                label: const Text('随机'),
                                selected: _shuffle,
                                visualDensity: VisualDensity.compact,
                                onSelected: (v) {
                                  setState(() => _shuffle = v);
                                  _audio.player?.setShuffleModeEnabled(_shuffle);
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      PopupMenuButton<_MusicSortMode>(
                        key: const ValueKey('music_sort_btn'),
                        tooltip: '切换排序方式',
                        initialValue: _sortMode,
                        onSelected: (mode) => setState(() => _sortMode = mode),
                        itemBuilder: (_) => [
                          for (final m in _MusicSortMode.values)
                            PopupMenuItem(
                              value: m,
                              child: Row(
                                children: [
                                  Icon(
                                    _sortMode == m
                                        ? Icons.check_rounded
                                        : Icons.sort_rounded,
                                    size: 16,
                                    color: _sortMode == m ? cs.primary : null,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(m.label),
                                ],
                              ),
                            ),
                        ],
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(Icons.sort_rounded, size: 15, color: cs.primary),
                              const SizedBox(width: 3),
                              Text(
                                _sortMode.label,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: cs.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_audio.error != null || _importing)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(14, 2, 14, 6),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: _audio.error != null
                          ? cs.errorContainer
                          : cs.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      _audio.error ?? '正在导入音频…',
                      style: TextStyle(
                        fontSize: 12,
                        color: _audio.error != null
                            ? cs.onErrorContainer
                            : cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                Expanded(
                  child: visible.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(28),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Icon(
                                  Icons.headphones_outlined,
                                  size: 48,
                                  color: cs.onSurfaceVariant,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _onlyFavorites ? '还没有喜欢的曲目' : '曲库还是空的',
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 14),
                                if (!_onlyFavorites)
                                  Wrap(
                                    spacing: 10,
                                    runSpacing: 8,
                                    alignment: WrapAlignment.center,
                                    children: <Widget>[
                                      FilledButton.icon(
                                        onPressed: _showKugouSheet,
                                        icon: const Icon(Icons.qr_code_2_rounded),
                                        label: const Text('导入酷狗歌单'),
                                      ),
                                      OutlinedButton.icon(
                                        onPressed: _addTrackDialog,
                                        icon: const Icon(Icons.audio_file_outlined),
                                        label: const Text('导入本地音频'),
                                      ),
                                    ],
                                  ),
                              ],
                            ),
                          ),
                        )
                      : Container(
                          margin: const EdgeInsets.fromLTRB(14, 4, 14, 8),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: ListView.separated(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            itemCount: visible.length,
                            separatorBuilder: (_, _) => Divider(
                              height: 1,
                              indent: 66,
                              endIndent: 14,
                              color: cs.outlineVariant.withValues(alpha: 0.35),
                            ),
                            itemBuilder: (context, i) {
                              final track = visible[i];
                              final selected = track.id == _audio.current?.id;
                              final parts = _splitTrackDisplay(track);
                              final coverUrl = MusicCoverCache.instance.getCover(track.id);
                              return InkWell(
                                onTap: () => selected
                                    ? _audio.toggle()
                                    : _playTrack(visible, track),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(12, 9, 6, 9),
                                  child: Row(
                                    children: <Widget>[
                                      Container(
                                        width: 44,
                                        height: 44,
                                        decoration: BoxDecoration(
                                          color: selected
                                              ? cs.primary.withValues(alpha: 0.16)
                                              : cs.surfaceContainerHighest.withValues(alpha: 0.72),
                                          borderRadius: BorderRadius.circular(11),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        alignment: Alignment.center,
                                        child: coverUrl != null
                                            ? Stack(
                                                fit: StackFit.expand,
                                                children: [
                                                  Image.network(
                                                    coverUrl,
                                                    fit: BoxFit.cover,
                                                    errorBuilder: (_, _, _) => Center(
                                                      child: Text(
                                                        '${i + 1}',
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight: FontWeight.w600,
                                                          color: cs.onSurfaceVariant,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  if (selected)
                                                    ColoredBox(
                                                      color: Colors.black.withValues(alpha: 0.42),
                                                      child: const Icon(
                                                        Icons.graphic_eq_rounded,
                                                        color: Colors.white,
                                                        size: 20,
                                                      ),
                                                    ),
                                                ],
                                              )
                                            : (selected
                                                ? Icon(
                                                    Icons.graphic_eq_rounded,
                                                    color: cs.primary,
                                                    size: 20,
                                                  )
                                                : Text(
                                                    '${i + 1}',
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      color: cs.onSurfaceVariant,
                                                    ),
                                                  )),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: <Widget>[
                                            Text(
                                              parts.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 14.5,
                                                fontWeight: selected
                                                    ? FontWeight.w700
                                                    : FontWeight.w600,
                                                color: selected
                                                    ? cs.primary
                                                    : cs.onSurface,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              parts.subtitle,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: cs.onSurfaceVariant,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: '喜欢',
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(
                                          track.favorite
                                              ? Icons.favorite_rounded
                                              : Icons.favorite_border_rounded,
                                          size: 20,
                                          color: track.favorite
                                              ? cs.error
                                              : cs.onSurfaceVariant,
                                        ),
                                        onPressed: () => _toggleFav(track),
                                      ),
                                      PopupMenuButton<String>(
                                        tooltip: '更多',
                                        icon: Icon(
                                          Icons.more_vert_rounded,
                                          size: 18,
                                          color: cs.onSurfaceVariant,
                                        ),
                                        onSelected: (v) {
                                          if (v == 'remove') _removeTrack(track);
                                        },
                                        itemBuilder: (_) => const [
                                          PopupMenuItem(
                                            value: 'remove',
                                            child: Text('从曲库移除'),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                ),
              ],
            ),
    );
  }
}
