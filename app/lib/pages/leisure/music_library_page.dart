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
import '../../services/music_stream_helper.dart';
import '../../widgets/leisure/music_atmosphere_background.dart';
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
    this.discoveryService,
  });

  final AppState state;
  final LeisureDatabase? db;
  final String? resumeId;
  final LeisureRemoteService? discoveryService;

  @override
  State<MusicLibraryPage> createState() => _MusicLibraryPageState();
}

class _MusicLibraryPageState extends State<MusicLibraryPage>
    with WidgetsBindingObserver {
  LeisureDatabase get _db => widget.db ?? LeisureDatabase.instance;
  String _lastScope = '';
  List<LeisureMediaItem> _tracks = const <LeisureMediaItem>[];
  final _audio = LocalPlayback.instance;
  bool _importing = false;

  // 三段式：0=发现与推荐 1=我的曲库 2=歌单
  int _homeTab = 0;
  bool _discoveryLoading = true;
  List<MusicChartGroup> _charts = const [];
  List<String> _hotKeywords = const [
    '周杰伦',
    '粤语经典',
    '陈奕迅',
    '林俊杰',
    '晴天',
    '治愈纯音乐',
    '晚间散步',
  ];

  String _recommendTitle = '';
  String _recommendSubtitle = '';
  List<LeisureRemoteTrack> _recommendItems = const [];

  List<Map<String, dynamic>> _savedPlaylists = const [];
  List<Map<String, dynamic>> _familyPlaylists = const [];
  List<KugouPlaylist> _kugouPlaylists = const [];
  bool _playlistsLoading = false;
  Color _accent = const Color(0xFF7DD3FC);

  void _changed() {
    if (mounted) setState(() {});
  }

  bool _loading = true;
  bool _repeatOne = false;
  bool _shuffle = false;
  bool _onlyFavorites = false;
  _MusicSortMode _sortMode = _MusicSortMode.recent;

  int _discoveryRequest = 0;
  int _playlistRequest = 0;
  bool _discoveryFailed = false;
  bool _playlistFailed = false;

  String get _scope => leisureScopeOfMember(widget.state.currentMember);

  List<LeisureMediaItem> _applySort(List<LeisureMediaItem> items) {
    final list = List<LeisureMediaItem>.of(items);
    switch (_sortMode) {
      case _MusicSortMode.recent:
        list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      case _MusicSortMode.name:
        list.sort(
          (a, b) => compareNaturalStrings(a.displayName, b.displayName),
        );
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
    WidgetsBinding.instance.addObserver(this);
    _lastScope = _scope;
    bindMusicUrlResolver(widget.state.client);
    _audio.addListener(_changed);
    _audio.playbackNotice.addListener(_onPlaybackNotice);
    MusicCoverCache.instance.addListener(_changed);
    _loadDiscovery();
    _loadSavedPlaylists();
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
    WidgetsBinding.instance.removeObserver(this);
    _audio.removeListener(_changed);
    _audio.playbackNotice.removeListener(_onPlaybackNotice);
    MusicCoverCache.instance.removeListener(_changed);
    widget.state.removeListener(_onMemberCheck);
    super.dispose();
  }

  void _onPlaybackNotice() {
    final msg = _audio.playbackNotice.value;
    if (msg == null || msg.isEmpty || !mounted) return;
    _audio.playbackNotice.value = null;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _playRemoteResults(
    List<LeisureRemoteTrack> results,
    LeisureRemoteTrack track,
  ) async {
    final remote = LeisureRemoteService(widget.state.client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final queue = results
        .where((t) => t.streamUrl.isNotEmpty)
        .map(
          (t) => LeisureMediaItem(
            id: 'remote-${t.provider}-${t.id}',
            memberScope: _scope,
            mediaType: 'music',
            uri: remote.resolveStreamUrl(t.streamUrl),
            displayName: t.artist.isEmpty
                ? t.title
                : '${t.title} · ${t.artist}',
            fingerprint: t.streamUrl,
            durationMs: t.durationSec * 1000,
            updatedAt: now,
          ),
        )
        .toList(growable: false);
    if (queue.isEmpty) return;
    final target = queue.firstWhere(
      (e) => e.id == 'remote-${track.provider}-${track.id}',
      orElse: () => queue.first,
    );
    await _playTrack(queue, target);
  }

  Future<void> _loadDiscovery({bool force = false}) async {
    final request = ++_discoveryRequest;
    setState(() {
      _discoveryLoading = true;
      _discoveryFailed = false;
    });
    if (!widget.state.isConfigured && widget.discoveryService == null) {
      setState(() => _discoveryLoading = false);
      return;
    }
    final remote =
        widget.discoveryService ?? LeisureRemoteService(widget.state.client);
    try {
      final res = await remote.fetchMusicCharts(refresh: force);
      if (mounted && request == _discoveryRequest) {
        setState(() {
          _charts = res.charts
              .where((c) => c.items.any((t) => t.streamUrl.isNotEmpty))
              .toList(growable: false);
          if (res.hotKeywords.isNotEmpty) _hotKeywords = res.hotKeywords;
          _discoveryLoading = false;
        });
      }
    } catch (_) {
      if (mounted && request == _discoveryRequest)
        setState(() {
          _discoveryLoading = false;
          _discoveryFailed = true;
        });
    }
    if (!mounted || request != _discoveryRequest) return;
    try {
      final rec = await remote.fetchRecommendations(refresh: force);
      if (mounted && request == _discoveryRequest) {
        setState(() {
          _recommendTitle = rec.title;
          _recommendSubtitle = rec.subtitle;
          _recommendItems = rec.items
              .where((t) => t.streamUrl.isNotEmpty)
              .take(15)
              .toList();
        });
      }
    } catch (_) {
      if (mounted && request == _discoveryRequest)
        setState(() => _discoveryFailed = true);
    }
  }

  Future<void> _loadSavedPlaylists() async {
    if (!widget.state.isConfigured || !mounted) return;
    final request = ++_playlistRequest;
    setState(() {
      _playlistsLoading = true;
      _playlistFailed = false;
    });
    final remote = LeisureRemoteService(widget.state.client);
    try {
      final results = await Future.wait([
        remote.listMemberPlaylists(scope: 'mine'),
        remote.listMemberPlaylists(scope: 'family'),
      ]);
      final kugou = await remote.listKugouPlaylists().catchError(
        (_) => const <KugouPlaylist>[],
      );
      if (!mounted || request != _playlistRequest) return;
      setState(() {
        _savedPlaylists = results[0];
        _familyPlaylists = results[1];
        _kugouPlaylists = kugou;
        _playlistsLoading = false;
      });
    } catch (_) {
      if (mounted && request == _playlistRequest)
        setState(() {
          _playlistsLoading = false;
          _playlistFailed = true;
        });
    }
  }

  void _onMemberCheck() {
    final next = _scope;
    if (next != _lastScope) {
      // §4.1 切换账号立即清理上一人的播放状态。
      _lastScope = next;
      _audio.changeMember(next);
      _discoveryRequest++;
      _playlistRequest++;
      setState(() {
        _tracks = const [];
        _charts = const [];
        _recommendItems = const [];
        _recommendTitle = '';
        _recommendSubtitle = '';
        _hotKeywords = const [];
        _savedPlaylists = const [];
        _familyPlaylists = const [];
        _kugouPlaylists = const [];
        _loading = true;
        _homeTab = 0;
      });
      Navigator.of(context).popUntil((route) => route is! PopupRoute);
      _reload();
      _loadDiscovery();
      _loadSavedPlaylists();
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
    final m = RegExp(
      r'kugou(?::|%3A)([A-Za-z0-9]+)',
      caseSensitive: false,
    ).firstMatch(track.uri);
    return m?.group(1);
  }

  LeisureMediaItem _withUri(LeisureMediaItem t, String nextUri) =>
      LeisureMediaItem(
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
              action:
                  msg.contains('过期') || msg.contains('扫码') || msg.contains('登录')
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
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先连接服务器再在线搜歌')));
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
                    displayName: t.artist.isEmpty
                        ? t.title
                        : '${t.title} · ${t.artist}',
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
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已加入曲库：${t.title}')));
    }
  }

  Future<void> _showKugouSheet() async {
    if (!widget.state.isConfigured) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先连接服务器再登录酷狗账号')));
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
                final display = t.artist.isEmpty
                    ? t.title
                    : '${t.title} · ${t.artist}';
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
                await _db.replaceQueue(
                  _scope,
                  _tracks.map((e) => e.id).toList(),
                );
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
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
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
                              style: TextStyle(
                                color: cs.onErrorContainer,
                                fontSize: 12,
                              ),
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
                                  Icon(
                                    Icons.warning_amber_rounded,
                                    color: cs.error,
                                  ),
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
                                      child: Icon(
                                        Icons.verified_user_outlined,
                                        color: cs.primary,
                                      ),
                                    ),
                                    title: Text(status!.nickname),
                                    subtitle: Text(
                                      status!.vipType > 0
                                          ? '酷狗 VIP 已生效 · 直连播放'
                                          : '酷狗已登录 · 直连播放',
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
                                            final next = await remote
                                                .setKugouShareStream(v);
                                            if (ctx.mounted) {
                                              setModalState(
                                                () => status = next,
                                              );
                                            }
                                          },
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 14),
                            Text(
                              '同步我的酷狗歌单（${playlists.length} 个）',
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 6),
                            if (playlists.isEmpty)
                              Text(
                                '暂未拉取到歌单，可点上方退出后重新扫码刷新',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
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
                                  title: Text(
                                    pl.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text('${pl.count} 首'),
                                  trailing: FilledButton.tonal(
                                    onPressed: busy
                                        ? null
                                        : () => importKugouPlaylist(pl),
                                    child: const Text('导入'),
                                  ),
                                ),
                          ] else ...[
                            if (status?.usingSharedStream == true)
                              Container(
                                padding: const EdgeInsets.all(10),
                                margin: const EdgeInsets.only(bottom: 10),
                                decoration: BoxDecoration(
                                  color: cs.primaryContainer.withValues(
                                    alpha: 0.45,
                                  ),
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
                              label: Text(
                                qrBytes == null ? '生成酷狗扫码登录二维码' : '刷新二维码',
                              ),
                            ),
                            if (qrBytes != null) ...[
                              const SizedBox(height: 14),
                              Center(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(12),
                                  child: Image.memory(
                                    qrBytes!,
                                    width: 200,
                                    height: 200,
                                  ),
                                ),
                              ),
                            ],
                            if (qrTip != null) ...[
                              const SizedBox(height: 8),
                              Center(
                                child: Text(
                                  qrTip!,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: cs.primary,
                                  ),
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
    final playlistNameCtrl = TextEditingController();
    List<({String title, String artist, LeisureRemoteTrack? matched})> parsed =
        const [];
    final selected = <int>{};
    bool busy = false;
    int progressDone = 0;
    int progressTotal = 0;
    String? err;
    String? hintInfo;
    int channel = 0; // 0=链接直导 1=纯文本 2=截图识别
    int previewFilter = 0; // 0=全部 1=已匹配 2=待替换
    int duplicateCount = 0;
    bool saveAsPlaylist = true;
    bool addFavorites = false;
    final importScope = _scope;
    final playlistId = 'import-${DateTime.now().microsecondsSinceEpoch}';
    List<Map<String, dynamic>>? savedTracks;
    bool sharePlaylistWithFamily = false;

    void applyParsed(PlaylistImportDetail detail) {
      parsed = detail.tracks;
      duplicateCount = detail.duplicateCount;
      selected
        ..clear()
        ..addAll([
          for (var i = 0; i < parsed.length; i++)
            if (parsed[i].matched != null &&
                parsed[i].matched!.streamUrl.isNotEmpty)
              i,
        ]);
      if (detail.playlistName.isNotEmpty &&
          playlistNameCtrl.text.trim().isEmpty) {
        playlistNameCtrl.text = detail.playlistName;
      }
    }

    List<({String title, String artist, LeisureRemoteTrack? matched})>
    parseLocalLines(String raw) {
      final out =
          <({String title, String artist, LeisureRemoteTrack? matched})>[];
      for (final line in raw.split(RegExp(r'\r?\n'))) {
        final cleaned = line
            .trim()
            .replaceFirst(RegExp(r'^\d+[\.\)、\s]+'), '')
            .trim();
        if (cleaned.isEmpty || cleaned.startsWith('http')) continue;
        final m = RegExp(r'^(.+?)\s*[-—–·\/]\s*(.+)$').firstMatch(cleaned);
        if (m != null) {
          out.add((
            title: m.group(1)!.trim(),
            artist: m.group(2)!.trim(),
            matched: null,
          ));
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
                progressTotal = 0;
                progressDone = 0;
              });
              final detail = await remote.importPlaylistDetail(
                imageBase64: base64Encode(bytes),
                imageMime: mime,
              );
              if (!ctx.mounted) return;
              setModalState(() {
                applyParsed(detail);
                busy = false;
                if (parsed.isEmpty) {
                  err = '未在截图中识别到歌曲，请换一张清晰的歌单截图';
                } else if (selected.isEmpty) {
                  hintInfo = '已识别 ${parsed.length} 首，未自动匹配到音源，可点「手动替换」逐首选曲';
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
              hintInfo = null;
              progressDone = 0;
              progressTotal = 0;
            });
            try {
              final PlaylistImportDetail detail;
              if (widget.state.isConfigured) {
                detail = await remote.importPlaylistWithProgress(
                  text: raw,
                  onProgress: (done, total) {
                    if (ctx.mounted) {
                      setModalState(() {
                        progressDone = done;
                        progressTotal = total;
                      });
                    }
                  },
                );
              } else {
                final local = parseLocalLines(raw);
                detail = PlaylistImportDetail(
                  tracks: local,
                  total: local.length,
                  matchedCount: 0,
                  unmatchedCount: local.length,
                  duplicateCount: 0,
                  source: 'text',
                  platform: '',
                );
              }
              if (!ctx.mounted) return;
              setModalState(() {
                applyParsed(detail);
                busy = false;
                if (detail.tracks.isEmpty) {
                  err = detail.platform.isNotEmpty
                      ? '链接歌单未解析到曲目（${detail.platform}），可改用「纯文本」逐行粘贴'
                      : '未解析到有效歌名，请按每行「歌名 - 歌手」粘贴或换一条歌单链接';
                } else if (selected.isEmpty) {
                  hintInfo =
                      '已解析 ${parsed.length} 首，暂未自动匹配到音源，可点「手动替换」或确认链接/网络';
                } else if (detail.platform.isNotEmpty) {
                  hintInfo =
                      '已从 ${detail.platform} 读取 ${detail.total} 首 · ${detail.warnings.join('，')}';
                }
              });
            } catch (e) {
              final fallback = parseLocalLines(raw);
              if (!ctx.mounted) return;
              setModalState(() {
                busy = false;
                if (fallback.isNotEmpty) {
                  parsed = fallback;
                  selected.clear();
                  hintInfo = null;
                  err =
                      '音源匹配暂失败：${e.toString().replaceFirst('Exception: ', '')}（已展示本地解析，可用「手动替换」逐首选曲）';
                } else {
                  err = e.toString().replaceFirst('Exception: ', '');
                }
              });
            }
          }

          Future<void> manualReplaceAt(int index) async {
            final entry = parsed[index];
            final ctrl = TextEditingController(
              text: entry.artist.isNotEmpty
                  ? '${entry.title} ${entry.artist}'
                  : entry.title,
            );
            List<LeisureRemoteTrack> results = const [];
            bool searching = false;
            String? searchErr;
            await showDialog<void>(
              context: ctx,
              builder: (dialogCtx) => StatefulBuilder(
                builder: (dialogCtx, setDialog) {
                  Future<void> search() async {
                    setDialog(() {
                      searching = true;
                      searchErr = null;
                    });
                    try {
                      final r = await remote.searchMusic(
                        ctrl.text.trim(),
                        limit: 15,
                      );
                      if (dialogCtx.mounted) {
                        setDialog(() {
                          results = r.items;
                          searching = false;
                        });
                      }
                    } catch (e) {
                      if (dialogCtx.mounted) {
                        setDialog(() {
                          searchErr = e.toString().replaceFirst(
                            'Exception: ',
                            '',
                          );
                          searching = false;
                        });
                      }
                    }
                  }

                  return AlertDialog(
                    title: Text(
                      '手动替换「${entry.title}」',
                      style: const TextStyle(fontSize: 16),
                    ),
                    content: SizedBox(
                      width: double.maxFinite,
                      height: 360,
                      child: Column(
                        children: [
                          TextField(
                            controller: ctrl,
                            textInputAction: TextInputAction.search,
                            onSubmitted: (_) => search(),
                            decoration: InputDecoration(
                              hintText: '输入歌名或歌手搜索替换音源',
                              suffixIcon: IconButton(
                                icon: const Icon(Icons.search),
                                onPressed: search,
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Expanded(
                            child: searching
                                ? const Center(
                                    child: CircularProgressIndicator(),
                                  )
                                : searchErr != null
                                ? Text(searchErr!)
                                : ListView.builder(
                                    itemCount: results.length,
                                    itemBuilder: (_, ri) {
                                      final r = results[ri];
                                      return ListTile(
                                        dense: true,
                                        contentPadding: EdgeInsets.zero,
                                        title: Text(
                                          r.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        subtitle: Text(
                                          r.artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        trailing: const Icon(
                                          Icons.check_circle_outline_rounded,
                                          size: 18,
                                        ),
                                        onTap: () {
                                          final next =
                                              List<
                                                ({
                                                  String title,
                                                  String artist,
                                                  LeisureRemoteTrack? matched,
                                                })
                                              >.of(parsed);
                                          next[index] = (
                                            title: entry.title,
                                            artist: entry.artist.isNotEmpty
                                                ? entry.artist
                                                : r.artist,
                                            matched: r,
                                          );
                                          Navigator.pop(dialogCtx);
                                          setModalState(() {
                                            parsed = next;
                                            selected.add(index);
                                          });
                                        },
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogCtx),
                        child: const Text('关闭'),
                      ),
                    ],
                  );
                },
              ),
            );
            ctrl.dispose();
          }

          Future<void> commitSelected() async {
            if (selected.isEmpty || busy || importScope != _scope) return;
            setModalState(() {
              busy = true;
              err = null;
            });
            try {
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              final orderedIdx = selected.toList()..sort();
              final playlistTracks = savedTracks ?? <Map<String, dynamic>>[];
              var added = 0;
              if (savedTracks == null)
                for (final idx in orderedIdx) {
                  if (!ctx.mounted || _scope != importScope) return;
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
                    favorite:
                        addFavorites ||
                        _tracks.any((t) => t.id == itemId && t.favorite),
                    updatedAt: nowMs + added,
                  );
                  await _db.upsertItem(item);
                  playlistTracks.add(item.toJson());
                  added++;
                }
              if (!ctx.mounted || _scope != importScope) return;
              if (playlistTracks.isEmpty) throw StateError('没有可用曲目');
              savedTracks = playlistTracks;
              await _reload();
              if (!ctx.mounted || _scope != importScope) return;
              if (saveAsPlaylist) {
                if (!widget.state.isConfigured) throw StateError("离线");
                await remote.saveMemberPlaylist(
                  id: playlistId,
                  name: playlistNameCtrl.text.trim().isEmpty
                      ? '导入歌单'
                      : playlistNameCtrl.text.trim(),
                  tracks: playlistTracks,
                  isShared: sharePlaylistWithFamily,
                );
              }
              if (!ctx.mounted || _scope != importScope) return;
              Navigator.pop(ctx);
              _loadSavedPlaylists();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      '已入库 ${playlistTracks.length} 首歌曲${saveAsPlaylist ? '并生成歌单' : ''}',
                    ),
                    action: saveAsPlaylist
                        ? SnackBarAction(
                            label: '查看歌单',
                            onPressed: () {
                              if (mounted && _scope == importScope)
                                setState(() => _homeTab = 2);
                            },
                          )
                        : null,
                  ),
                );
              }
            } catch (_) {
              if (ctx.mounted && _scope == importScope)
                setModalState(() {
                  busy = false;
                  err = savedTracks == null ? '入库失败，请重试' : '已入曲库，歌单保存失败，请重试';
                });
            }
          }

          final matchedCount = parsed
              .where(
                (e) => e.matched != null && e.matched!.streamUrl.isNotEmpty,
              )
              .length;
          final unmatchedCount = parsed.length - matchedCount;
          final visibleIndices = <int>[
            for (var i = 0; i < parsed.length; i++)
              if (previewFilter == 0 ||
                  (previewFilter == 1 && parsed[i].matched != null) ||
                  (previewFilter == 2 && parsed[i].matched == null))
                i,
          ];

          return SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.86,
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
                    '导入歌单（全平台链接 / 文本 / 截图）',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  SegmentedButton<int>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: 0, label: Text('链接直导', maxLines: 1)),
                      ButtonSegment(value: 1, label: Text('纯文本', maxLines: 1)),
                      ButtonSegment(value: 2, label: Text('截图识别', maxLines: 1)),
                    ],
                    selected: {channel},
                    onSelectionChanged: busy
                        ? null
                        : (s) => setModalState(() => channel = s.first),
                  ),
                  const SizedBox(height: 10),
                  if (channel < 2) ...[
                    TextField(
                      key: const ValueKey('playlist_import_text_field'),
                      controller: textCtrl,
                      minLines: 2,
                      maxLines: 4,
                      decoration: InputDecoration(
                        hintText: channel == 0
                            ? '粘贴歌单分享链接或分享文案（网易云/QQ音乐/酷狗/酷我/B站），不再剥离链接'
                            : '每行一首，如：晴天 - 周杰伦（支持直接粘贴长文本）',
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: busy ? null : runTextParse,
                      icon: const Icon(
                        Icons.playlist_add_check_rounded,
                        size: 18,
                      ),
                      label: Text(busy ? '正在解析与匹配…' : '解析歌单并匹配音源'),
                    ),
                  ] else ...[
                    const Text('截图将上传至服务器识别曲名与歌手，请先遮挡无关信息。'),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.tonalIcon(
                            onPressed: busy
                                ? null
                                : () => runVision(ImageSource.gallery),
                            icon: const Icon(
                              Icons.photo_library_outlined,
                              size: 18,
                            ),
                            label: const Text('相册选截图'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: busy
                                ? null
                                : () => runVision(ImageSource.camera),
                            icon: const Icon(
                              Icons.photo_camera_outlined,
                              size: 18,
                            ),
                            label: const Text('拍照识别'),
                          ),
                        ),
                      ],
                    ),
                  ],
                  ListTile(
                    key: const ValueKey('music_add_btn'),
                    leading: const Icon(Icons.audio_file_outlined),
                    title: const Text('导入本地音频'),
                    onTap: busy
                        ? null
                        : () {
                            Navigator.pop(ctx);
                            _addTrackDialog();
                          },
                  ),
                  if (busy) ...[
                    const SizedBox(height: 10),
                    LinearProgressIndicator(
                      minHeight: 4,
                      value: progressTotal > 0
                          ? (progressDone / progressTotal).clamp(0.0, 1.0)
                          : null,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      progressTotal > 0
                          ? '限流队列匹配中（并发 4 自动重试）：$progressDone / $progressTotal'
                          : '正在解析歌单曲目…',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (err != null) ...[
                    const SizedBox(height: 6),
                    Text(err!, style: TextStyle(fontSize: 12, color: cs.error)),
                  ],
                  if (hintInfo != null && !busy) ...[
                    const SizedBox(height: 6),
                    Text(
                      hintInfo!,
                      style: TextStyle(fontSize: 12, color: cs.primary),
                    ),
                  ],
                  if (parsed.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      '预览：已匹配 $matchedCount · 待手动替换 $unmatchedCount · 重复跳过 $duplicateCount',
                      key: const ValueKey('playlist_import_preview_summary'),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          ChoiceChip(
                            label: Text('全部 ${parsed.length}'),
                            selected: previewFilter == 0,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) =>
                                setModalState(() => previewFilter = 0),
                          ),
                          const SizedBox(width: 6),
                          ChoiceChip(
                            label: Text('已匹配 $matchedCount'),
                            selected: previewFilter == 1,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) =>
                                setModalState(() => previewFilter = 1),
                          ),
                          const SizedBox(width: 6),
                          ChoiceChip(
                            label: Text('待替换 $unmatchedCount'),
                            selected: previewFilter == 2,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) =>
                                setModalState(() => previewFilter = 2),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Expanded(
                    child: busy
                        ? const Center(child: CircularProgressIndicator())
                        : parsed.isEmpty
                        ? Center(
                            child: Text(
                              channel == 0
                                  ? '粘贴 60+ 首歌单分享链接后点击「解析完整歌单」，全量预览后一次入库'
                                  : '粘贴歌曲列表或选择歌单截图后，这里会列出待导入曲目',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          )
                        : ListView.builder(
                            itemCount: visibleIndices.length,
                            itemBuilder: (_, vi) {
                              final i = visibleIndices[vi];
                              final item = parsed[i];
                              final playable =
                                  item.matched != null &&
                                  item.matched!.streamUrl.isNotEmpty;
                              final checked = playable && selected.contains(i);
                              return CheckboxListTile(
                                dense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
                                value: checked,
                                onChanged: !playable
                                    ? null
                                    : (v) => setModalState(() {
                                        if (v == true)
                                          selected.add(i);
                                        else
                                          selected.remove(i);
                                      }),
                                title: Text(
                                  item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  playable
                                      ? '已匹配：${item.matched!.artist.isEmpty ? (item.artist.isEmpty ? '在线音源' : item.artist) : item.matched!.artist}'
                                      : '${item.artist.isEmpty ? '' : '${item.artist} · '}待手动替换',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: playable ? cs.primary : cs.outline,
                                  ),
                                ),
                                secondary: TextButton(
                                  onPressed: () =>
                                      unawaited(manualReplaceAt(i)),
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                    ),
                                    minimumSize: Size.zero,
                                  ),
                                  child: Text(
                                    playable ? '换源' : '手动替换',
                                    style: const TextStyle(fontSize: 11.5),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                  if (parsed.isNotEmpty && !busy)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: saveAsPlaylist,
                          onChanged: busy || savedTracks != null
                              ? null
                              : (v) => setModalState(
                                  () => saveAsPlaylist = v == true,
                                ),
                          title: const Text(
                            '同时保存到「歌单」页',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ),
                        FilterChip(
                          label: const Text('同时加入我喜欢'),
                          selected: addFavorites,
                          onSelected: savedTracks != null || busy
                              ? null
                              : (value) =>
                                    setModalState(() => addFavorites = value),
                        ),
                        if (saveAsPlaylist)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: playlistNameCtrl,
                                    decoration: const InputDecoration(
                                      hintText: '歌单名称',
                                      isDense: true,
                                      border: OutlineInputBorder(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                FilterChip(
                                  label: const Text(
                                    '家庭共享',
                                    style: TextStyle(fontSize: 11.5),
                                  ),
                                  selected: sharePlaylistWithFamily,
                                  onSelected: (v) => setModalState(
                                    () => sharePlaylistWithFamily = v,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        FilledButton.icon(
                          key: const ValueKey('playlist_import_confirm_btn'),
                          onPressed: selected.isEmpty || busy
                              ? null
                              : commitSelected,
                          icon: const Icon(Icons.playlist_add, size: 18),
                          label: Text(
                            savedTracks == null
                                ? '确认入库（${selected.length} 首）'
                                : '重试保存歌单',
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
    textCtrl.dispose();
    playlistNameCtrl.dispose();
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
    if (_audio.current?.id == track.id) _audio.reset();
    await _db.removeItem(track.memberScope, track.id);
    await removeMediaCopy(track);
    await _reload();
  }

  Widget? _controls() {
    final player = _audio.player;
    final track = _audio.current;
    if (player == null || track == null || track.memberScope != _scope) {
      return null;
    }
    final parts = _splitTrackDisplay(track);
    final coverUrl = MusicCoverCache.instance.getCover(track.id) ?? "";
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        child: MusicGlassBox(
          borderRadius: 20,
          backgroundAlpha: 0.13,
          padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<Duration>(
                valueListenable: _audio.positionListenable,
                builder: (_, pos, __) {
                  final duration =
                      _audio.durationListenable.value.inMilliseconds;
                  return LinearProgressIndicator(
                    minHeight: 2,
                    value: duration > 0
                        ? (pos.inMilliseconds / duration).clamp(0.0, 1.0)
                        : 0,
                    color: _accent,
                  );
                },
              ),
              Row(
                children: [
                  InkWell(
                    onTap: _openPlayerPage,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(11),
                      child: Container(
                        width: 38,
                        height: 38,
                        color: Colors.white.withValues(alpha: 0.14),
                        child: coverUrl.isNotEmpty
                            ? Image.network(
                                coverUrl,
                                fit: BoxFit.cover,
                                errorBuilder: (_, _, _) => Icon(
                                  Icons.album_rounded,
                                  color: _accent,
                                  size: 22,
                                ),
                              )
                            : Icon(
                                Icons.album_rounded,
                                color: _accent,
                                size: 22,
                              ),
                      ),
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
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              '${parts.subtitle} · 点此看歌词',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Color(0xFFB8C0CE),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                  ValueListenableBuilder<bool>(
                    valueListenable: _audio.playingListenable,
                    builder: (_, playing, _) => IconButton(
                      tooltip: playing ? '暂停' : '播放',
                      onPressed: _audio.toggle,
                      icon: Icon(
                        playing
                            ? Icons.pause_circle_filled_rounded
                            : Icons.play_circle_filled_rounded,
                        size: 34,
                        color: _accent,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '下一首',
                    visualDensity: VisualDensity.compact,
                    color: Colors.white,
                    onPressed: () => unawaited(_audio.skipNext()),
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final darkScheme =
        ColorScheme.fromSeed(
          seedColor: _accent,
          brightness: Brightness.dark,
        ).copyWith(
          primary: _accent,
          surface: const Color(0xFF151A24),
          surfaceContainerLow: const Color(0xFF1B2230),
          surfaceContainerHighest: const Color(0xFF283244),
          onSurface: Colors.white,
          onSurfaceVariant: const Color(0xFFB8C0CE),
        );
    final visible = _applySort(
      _onlyFavorites
          ? _tracks.where((t) => t.favorite).toList(growable: false)
          : _tracks,
    );
    final cur = _audio.current;
    final coverUrl = cur != null
        ? (MusicCoverCache.instance.getCover(cur.id) ?? '')
        : '';

    return Theme(
      data: ThemeData.dark(useMaterial3: true).copyWith(
        colorScheme: darkScheme,
        textTheme: Theme.of(context).textTheme
            .apply(bodyColor: Colors.white, displayColor: Colors.white),
      ),
      child: Builder(
        builder: (context) => Scaffold(
          extendBodyBehindAppBar: true,
          backgroundColor: const Color(0xFF0A0D14),
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            foregroundColor: Colors.white,
            iconTheme: const IconThemeData(color: Colors.white),
            title: const Text(
              '音乐',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
              ),
            ),
            actions: <Widget>[
              IconButton(
                key: const ValueKey('music_online_btn'),
                tooltip: '在线搜歌与发现',
                onPressed: _openSearchPage,
                icon: const Icon(Icons.search_rounded),
              ),
              IconButton(
                key: const ValueKey('music_import_playlist_btn'),
                tooltip: '导入歌单',
                onPressed: _showPlaylistImportSheet,
                icon: const Icon(Icons.add),
              ),
              if (_homeTab == 1)
                IconButton(
                  key: const ValueKey('music_kugou_btn'),
                  tooltip: '酷狗账号与歌单',
                  onPressed: _showKugouSheet,
                  icon: const Icon(Icons.qr_code_2_rounded),
                ),
            ],
          ),
          bottomNavigationBar: _controls(),
          body: Stack(
            fit: StackFit.expand,
            children: [
              MusicAtmosphereBackground(
                coverUrl: coverUrl,
                trackKey: cur?.id ?? '',
                sigma: 44,
                overlayAlphaScale: 0.95,
                onAccentChanged: (c) {
                  if (mounted && _accent != c) setState(() => _accent = c);
                },
              ),
              SafeArea(
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(color: Colors.white),
                      )
                    : Column(
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 2, 14, 10),
                            child: MusicGlassBox(
                              borderRadius: 999,
                              padding: const EdgeInsets.all(3),
                              blur: 14,
                              child: Row(
                                children: [
                                  for (final seg in const [
                                    (0, '发现与推荐'),
                                    (1, '我的曲库'),
                                    (2, '歌单'),
                                  ])
                                    Expanded(
                                      child: InkWell(
                                        key: ValueKey(
                                          'music_home_tab_${seg.$1}',
                                        ),
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                        onTap: () {
                                          setState(() => _homeTab = seg.$1);
                                          if (seg.$1 == 2)
                                            _loadSavedPlaylists();
                                          if (seg.$1 == 0 && _charts.isEmpty)
                                            _loadDiscovery();
                                        },
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 8,
                                          ),
                                          decoration: BoxDecoration(
                                            color: _homeTab == seg.$1
                                                ? _accent
                                                : Colors.transparent,
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                          ),
                                          alignment: Alignment.center,
                                          child: Text(
                                            seg.$2,
                                            maxLines: 1,
                                            softWrap: false,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w700,
                                              color: _homeTab == seg.$1
                                                  ? const Color(0xFF0A0D14)
                                                  : Colors.white,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),

                          Expanded(
                            child: _homeTab == 0
                                ? _buildDiscoverySection()
                                : (_homeTab == 1
                                      ? _buildMyLibrarySection(
                                          darkScheme,
                                          visible,
                                        )
                                      : _buildPlaylistsSection(darkScheme)),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDiscoverySection() {
    final fallback = _tracks.where((t) => t.uri.isNotEmpty).take(15).toList();
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 16),
      children: [
        if (_discoveryFailed)
          TextButton(
            onPressed: () => _loadDiscovery(force: true),
            child: const Text('部分内容加载失败，点此重试'),
          ),
        MusicGlassBox(
          padding: const EdgeInsets.all(16),
          backgroundAlpha: 0.13,
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: _accent.withValues(alpha: 0.24),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(Icons.auto_awesome_rounded, color: _accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _recommendTitle.isNotEmpty
                          ? _recommendTitle
                          : (fallback.isEmpty ? '找歌或导入本地音频' : '我的曲库'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _recommendSubtitle.isNotEmpty
                          ? '$_recommendSubtitle · ${_recommendItems.length} 首'
                          : '可用曲目 ${fallback.length} 首',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFB8C0CE),
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              if (_recommendItems.isNotEmpty)
                FilledButton(
                  key: const ValueKey('library_recommend_play_btn'),
                  style: FilledButton.styleFrom(
                    backgroundColor: _accent,
                    foregroundColor: const Color(0xFF0A0D14),
                  ),
                  onPressed: () => _playRemoteResults(
                    _recommendItems,
                    _recommendItems.first,
                  ),
                  child: const Text(
                    '播放',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                )
              else if (fallback.isNotEmpty)
                FilledButton(
                  onPressed: () => _playTrack(fallback, fallback.first),
                  child: const Text('播放'),
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        const Text(
          '榜单与精选',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        if (_discoveryLoading)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: CircularProgressIndicator(color: Colors.white),
            ),
          )
        else if (_charts.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Text(
              widget.state.isConfigured
                  ? '榜单暂未拉到（可能酷狗服务未配置），可直接点上方热搜词搜索'
                  : '连接服务器后即可浏览站内热歌榜与推荐',
              style: const TextStyle(color: Color(0xFFB8C0CE), fontSize: 12.5),
            ),
          )
        else ...[
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final chart in _charts)
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: InkWell(
                      key: ValueKey('library_chart_chip_${chart.id}'),
                      onTap: () => showModalBottomSheet<void>(
                        context: context,
                        showDragHandle: true,
                        builder: (_) => SafeArea(
                          child: ListView(
                            children: [
                              ListTile(
                                title: Text(chart.title),
                                trailing: IconButton(
                                  icon: const Icon(Icons.play_arrow),
                                  onPressed: () => _playRemoteResults(
                                    chart.items,
                                    chart.items.first,
                                  ),
                                ),
                              ),
                              for (final entry in chart.items.asMap().entries)
                                _remoteTrackRow(
                                  chart.items,
                                  entry.key,
                                  entry.value,
                                ),
                            ],
                          ),
                        ),
                      ),
                      child: MusicGlassBox(
                        padding: const EdgeInsets.all(12),
                        child: SizedBox(
                          width: 136,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                chart.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: _accent,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 8),
                              for (final entry
                                  in chart.items.take(3).toList().asMap().entries)
                                Text(
                                  '${entry.key + 1}  ${entry.value.title}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    height: 1.7,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        Wrap(
          children: [
            for (final word in _hotKeywords.take(5))
              TextButton(
                onPressed: () => _openSearchWithPreset(word),
                child: Text(word),
              ),
          ],
        ),
        Row(
          children: [
            const Expanded(
              child: Text(
                '为你挑选',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
            TextButton(
              onPressed: () => _loadDiscovery(force: true),
              child: const Text('换一组'),
            ),
          ],
        ),
        for (final entry in _recommendItems.asMap().entries)
          _remoteTrackRow(_recommendItems, entry.key, entry.value),
        if (_recommendItems.isEmpty)
          for (final track in fallback)
            ListTile(
              title: Text(
                track.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => _playTrack(fallback, track),
            ),
      ],
    );
  }

  Widget _remoteTrackRow(
    List<LeisureRemoteTrack> list,
    int index,
    LeisureRemoteTrack t,
  ) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _playRemoteResults(list, t),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 26,
              child: Text(
                '${index + 1}',
                style: const TextStyle(
                  color: Color(0xFFB8C0CE),
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  Text(
                    t.artist.isEmpty ? '在线音源' : t.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFB8C0CE),
                      fontSize: 11.5,
                    ),
                  ),
                ],
              ),
            ),
            Icon(Icons.play_circle_outline_rounded, color: _accent, size: 22),
          ],
        ),
      ),
    );
  }

  Future<void> _openSearchWithPreset(String kw) async {
    if (!widget.state.isConfigured) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先连接服务器再在线搜歌')));
      return;
    }
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => MusicSearchPage(
          state: widget.state,
          initialQuery: kw,
          savedIds: _tracks.map((e) => e.id).toSet(),
          onPlayRemoteTrack: _playRemoteResults,
          onSaveRemoteTrack: _saveRemoteTrack,
        ),
      ),
    );
  }

  Widget _buildMyLibrarySection(
    ColorScheme cs,
    List<LeisureMediaItem> visible,
  ) {
    final favCount = _tracks.where((t) => t.favorite).length;
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
          child: MusicGlassBox(
            padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
            backgroundAlpha: 0.13,
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        _onlyFavorites ? '我喜欢的音乐' : '我的专属曲库',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '共 ${_tracks.length} 首 · 喜欢 $favCount 首 · 成员独立',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFB8C0CE),
                        ),
                      ),
                    ],
                  ),
                ),
                if (visible.isNotEmpty)
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: _accent,
                      foregroundColor: const Color(0xFF0A0D14),
                    ),
                    onPressed: () => _playTrack(visible, visible.first),
                    icon: const Icon(Icons.play_arrow_rounded, size: 19),
                    label: const Text('播放全部'),
                  ),
              ],
            ),
          ),
        ),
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
                            color: _sortMode == m ? _accent : null,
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
                      Icon(Icons.sort_rounded, size: 15, color: _accent),
                      const SizedBox(width: 3),
                      Text(
                        _sortMode.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _accent,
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
                        const Icon(
                          Icons.headphones_outlined,
                          size: 48,
                          color: Color(0xFFB8C0CE),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _onlyFavorites ? '还没有喜欢的曲目' : '曲库还是空的',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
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
                                onPressed: _showPlaylistImportSheet,
                                icon: const Icon(Icons.playlist_add_rounded),
                                label: const Text('全平台歌单导入'),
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
              : MusicGlassBox(
                  padding: EdgeInsets.zero,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      indent: 66,
                      endIndent: 14,
                      color: Colors.white.withValues(alpha: 0.1),
                    ),
                    itemBuilder: (context, i) {
                      final track = visible[i];
                      final selected = track.id == _audio.current?.id;
                      final parts = _splitTrackDisplay(track);
                      final coverUrl = MusicCoverCache.instance.getCover(
                        track.id,
                      );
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
                                      ? _accent.withValues(alpha: 0.2)
                                      : Colors.white.withValues(alpha: 0.08),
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
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: Color(0xFFB8C0CE),
                                                ),
                                              ),
                                            ),
                                          ),
                                          if (selected)
                                            ColoredBox(
                                              color: Colors.black.withValues(
                                                alpha: 0.42,
                                              ),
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
                                              color: _accent,
                                              size: 20,
                                            )
                                          : Text(
                                              '${i + 1}',
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: Color(0xFFB8C0CE),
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
                                            ? _accent
                                            : Colors.white,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      parts.subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: Color(0xFFB8C0CE),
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
                                      ? const Color(0xFFFF5A6E)
                                      : Colors.white54,
                                ),
                                onPressed: () => _toggleFav(track),
                              ),
                              PopupMenuButton<String>(
                                tooltip: '更多',
                                icon: const Icon(
                                  Icons.more_vert_rounded,
                                  size: 18,
                                  color: Colors.white54,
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
    );
  }

  List<LeisureMediaItem> _leisureItemsFromPlaylist(List<dynamic> rawTracks) {
    final out = <LeisureMediaItem>[];
    for (final raw in rawTracks) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      if (m['uri'] != null || m['display_name'] != null) {
        final id = (m['id'] ?? '').toString();
        if (id.isEmpty) continue;
        out.add(
          LeisureMediaItem(
            id: id,
            memberScope: _scope,
            mediaType: 'music',
            uri: (m['uri'] ?? '').toString(),
            displayName: (m['display_name'] ?? m['title'] ?? '未命名曲目')
                .toString(),
            durationMs: (m['duration_ms'] as num?)?.toInt() ?? 0,
            favorite: m['favorite'] == true || m['favorite'] == 1,
            updatedAt: (m['updated_at'] as num?)?.toInt() ?? 0,
          ),
        );
      } else {
        final id = (m['id'] ?? '').toString();
        final provider = (m['provider'] ?? 'kugou').toString();
        final streamUrl = (m['stream_url'] ?? '').toString();
        if (streamUrl.isEmpty) continue;
        out.add(
          LeisureMediaItem(
            id: 'remote-$provider-$id',
            memberScope: _scope,
            mediaType: 'music',
            uri: LeisureRemoteService(widget.state.client)
                .resolveStreamUrl(streamUrl),
            displayName: (m['artist'] ?? '').toString().isEmpty
                ? (m['title'] ?? '未命名').toString()
                : '${m['title']} · ${m['artist']}',
            durationMs: ((m['duration_sec'] as num?)?.toInt() ?? 0) * 1000,
            updatedAt: 0,
          ),
        );
      }
    }
    return out;
  }

  Widget _buildPlaylistsSection(ColorScheme cs) {
    final ownShared = _savedPlaylists
        .where((p) => p['is_shared'] == true)
        .toList();
    final familyIds = <String>{for (final p in ownShared) p['id'].toString()};
    final sharedCards = <Map<String, dynamic>>[
      for (final p in _familyPlaylists)
        if (!familyIds.contains(p['id'].toString())) {...p, 'badge': '家庭共享'},
      for (final p in ownShared) {...p, 'badge': '家庭共享'},
    ];
    final externalCards = <Map<String, dynamic>>[
      for (final p in _savedPlaylists)
        if (p['is_shared'] != true)
          {...p, 'badge': p['source'] == 'import' ? '外部导入' : '私人歌单'},
      for (final k in _kugouPlaylists)
        {
          'id': k.id,
          'name': k.name,
          'count': k.count,
          'pic': k.pic,
          'is_kugou': true,
          'badge': '外部导入',
        },
    ];

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 20),
      children: [
        if (widget.state.isConfigured)
          TextButton.icon(
            onPressed: () => _changePlaylist(),
            icon: const Icon(Icons.add),
            label: const Text('新建私人歌单'),
          ),
        if (_playlistFailed)
          TextButton(
            onPressed: _loadSavedPlaylists,
            child: const Text('歌单加载失败，重试'),
          ),
        Row(
          children: [
            const Expanded(
              child: Text(
                '家庭共享歌单',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                  fontSize: 14,
                ),
              ),
            ),
            IconButton(
              tooltip: '刷新歌单',
              onPressed: _loadSavedPlaylists,
              icon: const Icon(
                Icons.refresh_rounded,
                size: 18,
                color: Colors.white70,
              ),
            ),
          ],
        ),
        if (sharedCards.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: 10),
            child: Text(
              '还没有家庭共享歌单：导入歌单时勾选「家庭共享」，或在下方歌单右上角切换共享',
              style: TextStyle(color: Color(0xFFB8C0CE), fontSize: 12),
            ),
          )
        else
          _playlistCardGrid(sharedCards, cs),
        const SizedBox(height: 8),
        const Text(
          '我的歌单',
          style: TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w700,
            fontSize: 14,
          ),
        ),
        const SizedBox(height: 8),
        if (_playlistsLoading)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: CircularProgressIndicator(color: Colors.white),
            ),
          )
        else if (externalCards.isEmpty)
          const Text(
            '粘贴网易云 / QQ音乐 / 酷狗 / 酷我 / B站 歌单链接导入后，会在这里生成双列大封面歌单卡片',
            style: TextStyle(color: Color(0xFFB8C0CE), fontSize: 12),
          )
        else
          _playlistCardGrid(externalCards, cs),
      ],
    );
  }

  Widget _playlistCardGrid(List<Map<String, dynamic>> cards, ColorScheme cs) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: 0.92,
      ),
      itemCount: cards.length,
      itemBuilder: (_, i) {
        final c = cards[i];
        final badge = (c['badge'] ?? '外部导入').toString();
        final isFamily = badge == '家庭共享';
        final pic = (c['pic'] ?? '').toString();
        final tracksRaw = c['tracks'] is List ? c['tracks'] as List : const [];
        final cover = pic.isNotEmpty
            ? pic
            : (tracksRaw.isNotEmpty && tracksRaw.first is Map
                  ? (MusicCoverCache.instance.getCover(
                          (tracksRaw.first as Map)['id']?.toString() ?? '',
                        ) ??
                        '')
                  : '');
        final bgAsset =
            kMusicFallbackPresets[i % kMusicFallbackPresets.length].assetPath;
        return InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: () => unawaited(_openPlaylistDetailCard(c)),
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.11),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
            ),
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(13),
                    child: cover.isNotEmpty
                        ? Image.network(
                            cover,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) =>
                                Image.asset(bgAsset, fit: BoxFit.cover),
                          )
                        : Image.asset(bgAsset, fit: BoxFit.cover),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  (c['name'] ?? '未命名歌单').toString(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: isFamily
                            ? const Color(0xFFE0F2FE)
                            : Colors.white.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        badge,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          color: isFamily
                              ? const Color(0xFF0369A1)
                              : Colors.white,
                        ),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${c['count'] ?? tracksRaw.length} 首',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: Color(0xFFB8C0CE),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _changePlaylist({
    Map<String, dynamic>? card,
    int? removeIndex,
    bool delete = false,
  }) async {
    final scope = _scope;
    final remote = LeisureRemoteService(widget.state.client);
    final id = card?['id']?.toString();
    if (card != null && card['owner_id'] != widget.state.currentMember?['id'])
      return;
    String name = card?['name']?.toString() ?? '';
    final tracks = (card?['tracks'] as List? ?? [])
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
    if (removeIndex != null) {
      if (removeIndex >= tracks.length) return;
      tracks.removeAt(removeIndex);
    } else if (delete) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('删除歌单「$name」？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (confirm != true) return;
    } else {
      final controller = TextEditingController(text: name);
      final value = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(card == null ? '新建私人歌单' : '修改歌单名称'),
          content: TextField(
            controller: controller,
            maxLength: 60,
            autofocus: true,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      controller.dispose();
      if (value == null || value.isEmpty) return;
      name = value;
    }
    if (!mounted || scope != _scope) return;
    try {
      if (delete) {
        await remote.deleteMemberPlaylist(id!);
      } else {
        await remote.saveMemberPlaylist(
          id: id,
          name: name,
          tracks: tracks,
          isShared: card == null ? false : null,
        );
      }
      if (mounted && _scope == scope) await _loadSavedPlaylists();
    } catch (_) {
      if (mounted && _scope == scope)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('歌单操作失败，请刷新重试')));
    }
  }

  Future<void> _openPlaylistDetailCard(Map<String, dynamic> card) async {
    final memberScope = _scope;
    final canEdit =
        card['is_kugou'] != true &&
        widget.state.isConfigured &&
        card['owner_id'] == widget.state.currentMember?['id'];
    List<LeisureMediaItem> items = [];
    if (card['is_kugou'] == true) {
      final remote = LeisureRemoteService(widget.state.client);
      try {
        final remoteTracks = await remote.listKugouPlaylistTracks(
          card['id'].toString(),
        );
        final now = DateTime.now().millisecondsSinceEpoch;
        items = [
          for (final t in remoteTracks)
            LeisureMediaItem(
              id: 'remote-${t.provider}-${t.id}',
              memberScope: _scope,
              mediaType: 'music',
              uri: remote.resolveStreamUrl(t.streamUrl),
              displayName: t.artist.isEmpty
                  ? t.title
                  : '${t.title} · ${t.artist}',
              durationMs: t.durationSec * 1000,
              updatedAt: now,
            ),
        ];
      } catch (e) {
        if (mounted)
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('读取酷狗歌单失败：$e')));
        return;
      }
    } else {
      if (card['owner_id'] != widget.state.currentMember?['id']) {
        final scope = _scope;
        try {
          final shared = await LeisureRemoteService(widget.state.client)
              .listMemberPlaylists(scope: 'family');
          if (!mounted || scope != _scope) return;
          final latest = shared.where((p) => p['id'] == card['id']).firstOrNull;
          if (latest == null) throw StateError('共享已撤回');
          final tracks = (latest['tracks'] as List).whereType<Map>().map((
            track,
          ) {
            final id = track['id'].toString();
            final parts = RegExp(r'^remote-[^-]+-(.+)$').firstMatch(id);
            return {
              ...track,
              'uri': parts == null
                  ? ''
                  : LeisureRemoteService(widget.state.client).resolveStreamUrl(
                      '/api/leisure/music/stream/${Uri.encodeComponent(parts.group(1)!)}',
                    ),
            };
          }).toList();
          items = _leisureItemsFromPlaylist(tracks);
        } catch (_) {
          if (mounted && scope == _scope)
            ScaffoldMessenger.of(context)
                .showSnackBar(const SnackBar(content: Text('共享歌单不可用，请刷新')));
          return;
        }
      } else {
        items = _leisureItemsFromPlaylist(
          card['tracks'] is List ? card['tracks'] as List : const [],
        );
      }
    }
    if (!mounted || _scope != memberScope) return;
    var isShared = card['is_shared'] == true;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.72,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          (card['name'] ?? '歌单').toString(),
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      if (card['is_kugou'] != true &&
                          widget.state.isConfigured &&
                          card['owner_id'] == widget.state.currentMember?['id'])
                        FilterChip(
                          label: Text(
                            isShared ? '已共享给家庭' : '共享到家庭',
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          selected: isShared,
                          onSelected: (v) async {
                            try {
                              final trackMaps =
                                  (card['tracks'] is List
                                          ? card['tracks'] as List
                                          : const [])
                                      .whereType<Map>()
                                      .map((e) => Map<String, dynamic>.from(e))
                                      .toList();
                              await LeisureRemoteService(widget.state.client)
                                  .saveMemberPlaylist(
                                    id: card['id']?.toString(),
                                    name: (card['name'] ?? '歌单').toString(),
                                    tracks: trackMaps,
                                    isShared: v,
                                  );
                              if (ctx.mounted) setSheet(() => isShared = v);
                              _loadSavedPlaylists();
                            } catch (_) {
                              if (ctx.mounted)
                                ScaffoldMessenger.of(ctx).showSnackBar(
                                  const SnackBar(content: Text('共享设置保存失败，请重试')),
                                );
                            }
                          },
                        ),
                    ],
                  ),
                ),
                if (canEdit)
                  Row(
                    children: [
                      TextButton(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _changePlaylist(card: card);
                        },
                        child: const Text('改名'),
                      ),
                      TextButton(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _changePlaylist(card: card, delete: true);
                        },
                        child: const Text('删除歌单'),
                      ),
                    ],
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.tonalIcon(
                      onPressed: items.isEmpty
                          ? null
                          : () {
                              Navigator.pop(ctx);
                              _playTrack(items, items.first);
                            },
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text('播放全部（${items.length} 首）'),
                    ),
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView.builder(
                    itemCount: items.length,
                    itemBuilder: (_, i) {
                      final t = items[i];
                      return ListTile(
                        trailing: canEdit
                            ? IconButton(
                                tooltip: '移出歌单',
                                icon: const Icon(Icons.remove_circle_outline),
                                onPressed: () {
                                  Navigator.pop(ctx);
                                  _changePlaylist(card: card, removeIndex: i);
                                },
                              )
                            : null,
                        dense: true,
                        title: Text(
                          _splitTrackDisplay(t).title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          _splitTrackDisplay(t).subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          _playTrack(items, t);
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
