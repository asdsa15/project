import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';

import 'leisure_store.dart';

/// 自动切歌 / 手动切歌前重新解析可播直连 URL（用于酷狗直连过期防断流）。
typedef MusicPlayableUrlResolver = Future<({String directUrl, String proxyUrl})> Function(
  LeisureMediaItem track,
);

typedef MusicScrobbleCallback = void Function(LeisureMediaItem track, String event);

/// 只维护一台播放器。离开曲库时继续播放，换成员时丢弃旧队列。
/// Phase 3：暴露独立 ValueNotifier 局部刷新通道；支持切歌前刷新直连 URL、403/超时自动回退代理流、
/// 连续失败自动跳过下一首并给出轻提示。
class LocalPlayback extends ChangeNotifier {
  LocalPlayback._();
  static final instance = LocalPlayback._();
  AudioPlayer? _player;
  String? _scope;
  List<LeisureMediaItem> _queue = [];
  Timer? _saveTimer;
  Timer? _posTicker;
  Timer? _sleep;
  StreamSubscription<void>? _noisySub;
  StreamSubscription<AudioInterruptionEvent>? _interruptSub;
  bool _resumeAfterInterrupt = false;
  int _generation = 0;

  final ValueNotifier<Duration> positionListenable = ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<Duration> durationListenable = ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<bool> playingListenable = ValueNotifier<bool>(false);

  /// 音源是否已就绪（loading/buffering/失败时为 false）；唱片旋转必须同时满足就绪且播放。
  final ValueNotifier<bool> readyListenable = ValueNotifier<bool>(false);
  final ValueNotifier<LeisureMediaItem?> currentTrackListenable =
      ValueNotifier<LeisureMediaItem?>(null);

  /// 给用户的一次性轻提示（如已切换代理流 / 已自动跳过失效音源），界面消费后清空。
  final ValueNotifier<String?> playbackNotice = ValueNotifier<String?>(null);

  MusicPlayableUrlResolver? urlResolver;
  MusicScrobbleCallback? onScrobble;
  Map<String, String>? _serverHeaders;
  String? _serverOrigin;

  bool _lastNotifiedPlaying = false;
  bool _recoveringError = false;
  int _consecutiveErrors = 0;
  int _skipChainCount = 0;
  DateTime? _lastPrefetchAt;
  final Set<String> _completedScrobbled = <String>{};

  bool get timerActive => _sleep?.isActive ?? false;
  AudioPlayer? get player => _player;
  List<LeisureMediaItem> get queue => List.unmodifiable(_queue);
  LeisureMediaItem? get current {
    final p = _player;
    final index = p?.currentIndex;
    if (index == null || index >= _queue.length) {
      // ConcatenatingAudioSource 重排期间用回退：若有 currentIndex 但超界返回空
      return null;
    }
    return _queue[index];
  }

  Future<void> seek(Duration position) async {
    final p = _player;
    if (p == null) return;
    try {
      await p.seek(position);
      positionListenable.value = position;
    } catch (_) {}
  }

  String? error;

  void changeMember(String id) {
    final scope = id.trim().isEmpty ? '_local' : id.trim();
    if (_scope == scope) return;
    _scope = scope;
    reset();
  }

  void reset() {
    _generation++;
    _saveTimer?.cancel();
    _posTicker?.cancel();
    _posTicker = null;
    _sleep?.cancel();
    unawaited(_noisySub?.cancel());
    unawaited(_interruptSub?.cancel());
    _noisySub = null;
    _interruptSub = null;
    _resumeAfterInterrupt = false;
    final old = _player;
    if (old != null) {
      unawaited(save());
      unawaited(old.dispose());
    }
    _player = null;
    _queue = [];
    error = null;
    playingListenable.value = false;
    readyListenable.value = false;
    currentTrackListenable.value = null;
    positionListenable.value = Duration.zero;
    durationListenable.value = Duration.zero;
    _completedScrobbled.clear();
    notifyListeners();
  }

  void sleepAfter(int? minutes) {
    _sleep?.cancel();
    if (minutes != null) {
      _sleep = Timer(Duration(minutes: minutes), () {
        unawaited(_player?.pause());
        notifyListeners();
      });
    }
    notifyListeners();
  }

  Future<void> save() async {
    final track = current;
    final p = _player;
    if (track == null || p == null || p.duration == null || p.duration!.inMilliseconds <= 0) return;
    try {
      await LeisureDatabase.instance.updateProgress(
        memberScope: track.memberScope,
        itemId: track.id,
        positionMs: p.position.inMilliseconds,
        durationMs: p.duration!.inMilliseconds,
      );
    } catch (_) {
      if (p == _player) {
        error = '播放位置保存失败';
        notifyListeners();
      }
    }
  }

  AudioPlayer _create() {
    final p = AudioPlayer();
    p.playerStateStream.listen((state) {
      if (p != _player) return;
      final ready = state.processingState == ProcessingState.ready ||
          state.processingState == ProcessingState.completed;
      if (readyListenable.value != ready) readyListenable.value = ready;
      if (state.playing) {
        _saveTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
          if (p.playing) unawaited(save());
        });
        _startPositionTicker(p);
      } else {
        _saveTimer?.cancel();
        _saveTimer = null;
        _posTicker?.cancel();
        _posTicker = null;
        unawaited(save());
      }
      if (_lastNotifiedPlaying != state.playing) {
        _lastNotifiedPlaying = state.playing;
        playingListenable.value = state.playing;
        notifyListeners();
      }
    });
    p.durationStream.listen((d) {
      if (p != _player || d == null) return;
      durationListenable.value = d;
    });
    p.currentIndexStream.listen((_) {
      if (p != _player) return;
      final t = current;
      currentTrackListenable.value = t;
      positionListenable.value = p.position;
      notifyListeners();
      if (t != null) {
        _completedScrobbled.remove(t.id);
        onScrobble?.call(t, 'play');
        _prefetchUpcomingUrls(force: true);
      }
    });
    p.errorStream.listen((_) => _handlePlaybackFailure(p));
    return p;
  }

  void _startPositionTicker(AudioPlayer p) {
    _posTicker ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (p != _player) return;
      final pos = p.position;
      positionListenable.value = pos;
      final dur = p.duration;
      if (dur != null && dur.inMilliseconds > 0) {
        durationListenable.value = dur;
        final remMs = dur.inMilliseconds - pos.inMilliseconds;
        final t = current;
        if (t != null) {
          if (pos.inSeconds > 6) {
            _consecutiveErrors = 0;
            _skipChainCount = 0;
          }
          final completeKey = '${t.id}|${dur.inSeconds}';
          if (!_completedScrobbled.contains(completeKey) &&
              (pos.inMilliseconds >= dur.inMilliseconds * 0.85 || remMs <= 3000)) {
            _completedScrobbled.add(completeKey);
            onScrobble?.call(t, 'complete');
          }
          if (remMs < 45000 && p.loopMode != LoopMode.one) {
            _prefetchUpcomingUrls();
          }
        }
      }
    });
  }

  Future<void> _handlePlaybackFailure(AudioPlayer p) async {
    if (p != _player || _recoveringError) return;
    _recoveringError = true;
    try {
      _consecutiveErrors++;
      final curIdx = p.currentIndex ?? 0;
      final track = current;
      // 第 1 次失败（如直连 403）：优先回退刷新链接 / 服务端代理流续播
      if (track != null && _consecutiveErrors == 1) {
        String proxy = track.uri;
        try {
          if (urlResolver != null) {
            final res = await urlResolver!(track);
            if (res.proxyUrl.isNotEmpty) proxy = res.proxyUrl;
            else if (res.directUrl.isNotEmpty) proxy = res.directUrl;
          }
        } catch (_) {}
        if (proxy.startsWith('http://') || proxy.startsWith('https://')) {
          try {
            final proxyItem = _withUri(track, proxy);
            final concat = p.audioSource;
            if (concat is ConcatenatingAudioSource && curIdx < concat.length) {
              _queue[curIdx] = proxyItem;
              await concat.removeAt(curIdx);
              await concat.insert(curIdx, _buildSourceFor(proxyItem, direct: false));
            }
            await p.seek(Duration.zero, index: curIdx);
            await p.play();
            error = null;
            playbackNotice.value = '直连音源受限，已自动切换代理流继续播放';
            currentTrackListenable.value = proxyItem;
            notifyListeners();
            return;
          } catch (_) {
            // 进入第二次失败分支：平滑跳过下一首
          }
        }
      }

      // 连续失败 2 次（或单次直连与代理均不可用）：平滑跳过下一首并给出轻提示
      _consecutiveErrors = 0;
      if (_queue.length <= 1) {
        error = '当前曲目无法播放，请检查网络或重新匹配音源';
        notifyListeners();
        return;
      }
      _skipChainCount++;
      if (_skipChainCount > 5) {
        error = '连续多首曲目加载失败，请检查网络连接后重试';
        notifyListeners();
        unawaited(p.pause());
        return;
      }
      playbackNotice.value = '该曲目音源失效，已自动跳过';
      await skipNext(resolveUrlFirst: false);
    } finally {
      _recoveringError = false;
    }
  }

  Future<void> toggle() async {
    final p = _player;
    if (p == null) return;
    try {
      if (p.playing) {
        await p.pause();
      } else {
        await p.play();
      }
    } catch (_) {
      await _handlePlaybackFailure(p);
    }
  }

  /// 手动 / 外部触发「下一首」：切歌前先经过 resolvePlayableUrl 刷新目标直连 URL 再跳。
  Future<void> skipNext({bool resolveUrlFirst = true}) => _skipTo(
    forward: true,
    resolveUrlFirst: resolveUrlFirst,
  );

  Future<void> skipPrevious({bool resolveUrlFirst = true}) => _skipTo(
    forward: false,
    resolveUrlFirst: resolveUrlFirst,
  );

  Future<void> _skipTo({required bool forward, required bool resolveUrlFirst}) async {
    final p = _player;
    if (p == null || _queue.isEmpty) return;
    final curIdx = p.currentIndex ?? 0;
    if (forward && current != null) {
      final pos = p.position.inMilliseconds;
      if (pos >= 0 && pos < 25000 && _lastNotifiedPlaying) {
        onScrobble?.call(current!, 'skip');
      }
    }
    final len = _queue.length;
    var targetIdx = forward ? (curIdx + 1) % len : ((curIdx - 1) % len + len) % len;
    if (p.shuffleModeEnabled) {
      final hint = forward ? p.nextIndex : p.previousIndex;
      if (hint != null && hint >= 0 && hint < len) targetIdx = hint;
    }
    if (targetIdx == curIdx && len == 1) {
      await p.seek(Duration.zero);
      await p.play();
      return;
    }

    if (resolveUrlFirst && urlResolver != null && _isRemoteResolvable(_queue[targetIdx])) {
      try {
        final res = await urlResolver!(_queue[targetIdx]);
        final url = res.directUrl.isNotEmpty ? res.directUrl : res.proxyUrl;
        if (url.isNotEmpty) {
          final updated = _withUri(_queue[targetIdx], url);
          await _replaceQueueSourceAt(targetIdx, updated, direct: url == res.directUrl);
        }
      } catch (_) {
        // 目标预解析失败不阻塞切歌动作本身
      }
    }
    try {
      await p.seek(Duration.zero, index: targetIdx);
      await p.play();
    } catch (_) {
      await _handlePlaybackFailure(p);
    }
  }

  bool _isRemoteResolvable(LeisureMediaItem t) {
    return t.id.startsWith('remote-') ||
        t.uri.contains('kugou') ||
        t.uri.contains('/api/leisure/music/stream/');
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
    positionMs: 0,
    updatedAt: t.updatedAt,
  );

  Future<void> _replaceQueueSourceAt(int index, LeisureMediaItem item, {required bool direct}) async {
    if (index < 0 || index >= _queue.length) return;
    _queue[index] = item;
    final p = _player;
    final concat = p?.audioSource;
    if (p != null && concat is ConcatenatingAudioSource && index < concat.length) {
      // 仅替换未在播放的目标槽位，绝不打断当前曲目
      if (p.currentIndex != index) {
        try {
          await concat.removeAt(index);
          await concat.insert(index, _buildSourceFor(item, direct: direct));
        } catch (_) {}
      }
    }
  }

  Future<void> _prefetchUpcomingUrls({bool force = false}) async {
    final p = _player;
    if (p == null || urlResolver == null || _queue.length < 2) return;
    if (p.shuffleModeEnabled) return;
    final now = DateTime.now();
    if (!force && _lastPrefetchAt != null && now.difference(_lastPrefetchAt!).inSeconds < 30) {
      return;
    }
    _lastPrefetchAt = now;
    final curIdx = p.currentIndex;
    if (curIdx == null) return;
    final targetIdx = curIdx + 1;
    if (targetIdx >= _queue.length || p.currentIndex != curIdx) return;
    final track = _queue[targetIdx];
    if (!_isRemoteResolvable(track)) return;
    try {
      final res = await urlResolver!(track);
      final url = res.directUrl.isNotEmpty ? res.directUrl : res.proxyUrl;
      if (url.isNotEmpty && _player == p && p.currentIndex == curIdx && targetIdx < _queue.length) {
        await _replaceQueueSourceAt(targetIdx, _withUri(track, url), direct: url == res.directUrl);
      }
    } catch (_) {}
  }

  AudioSource _buildSourceFor(LeisureMediaItem t, {bool direct = false}) {
    return _buildSource(
      t,
      serverHeaders: direct ? const <String, String>{} : _serverHeaders,
      serverOrigin: direct ? '' : _serverOrigin,
    );
  }

  AudioSource _buildSource(
    LeisureMediaItem t, {
    Map<String, String>? serverHeaders,
    String? serverOrigin,
  }) {
    final tag = MediaItem(
      id: t.id,
      title: t.displayName,
      artUri: null,
      duration: t.durationMs > 0 ? Duration(milliseconds: t.durationMs) : null,
    );
    final isRemote = t.uri.startsWith('http://') || t.uri.startsWith('https://');
    if (!isRemote) {
      return AudioSource.file(t.uri, tag: tag);
    }
    final parsed = Uri.parse(t.uri);
    final attachAuth =
        serverHeaders != null &&
        serverHeaders.isNotEmpty &&
        serverOrigin != null &&
        serverOrigin.isNotEmpty &&
        t.uri.startsWith(serverOrigin);
    return AudioSource.uri(
      parsed,
      headers: attachAuth ? serverHeaders : null,
      tag: tag,
    );
  }

  void _bindSessionEvents(AudioSession session) {
    _noisySub ??= session.becomingNoisyEventStream.listen((_) {
      if (_player?.playing == true) {
        unawaited(_player?.pause());
      }
    });
    _interruptSub ??= session.interruptionEventStream.listen((event) {
      final p = _player;
      if (p == null) return;
      if (event.begin) {
        if (event.type == AudioInterruptionType.pause ||
            event.type == AudioInterruptionType.unknown) {
          _resumeAfterInterrupt = p.playing;
          if (p.playing) unawaited(p.pause());
        }
      } else {
        if (_resumeAfterInterrupt &&
            event.type == AudioInterruptionType.pause) {
          _resumeAfterInterrupt = false;
          unawaited(p.play());
        } else {
          _resumeAfterInterrupt = false;
        }
      }
    });
  }

  Future<void> start(
    List<LeisureMediaItem> tracks,
    LeisureMediaItem track, {
    required bool repeat,
    required bool shuffle,
    Map<String, String>? serverHeaders,
    String? serverOrigin,
  }) async {
    if (_scope != null && track.memberScope != _scope) return;
    final index = tracks.indexWhere((t) => t.id == track.id);
    if (index < 0 || tracks.any((t) => t.memberScope != track.memberScope)) {
      return;
    }
    final generation = ++_generation;
    final p = _player ??= _create();
    _serverHeaders = serverHeaders;
    _serverOrigin = serverOrigin;
    error = null;
    try {
      await p.pause();
      await save();
      if (generation != _generation) return;
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      _bindSessionEvents(session);
      if (generation != _generation) return;
      _queue = List.of(tracks);
      _completedScrobbled.clear();
      await p.setAudioSources(
        [
          for (final t in tracks)
            _buildSource(
              t,
              serverHeaders: serverHeaders,
              serverOrigin: serverOrigin,
            ),
        ],
        initialIndex: index,
        initialPosition: Duration(
          milliseconds:
              track.durationMs > 0 && track.positionMs >= track.durationMs
              ? 0
              : track.positionMs,
        ),
      );
      if (generation != _generation) return;
      await p.setLoopMode(repeat ? LoopMode.one : LoopMode.all);
      await p.setShuffleModeEnabled(shuffle);
      if (generation != _generation) return;
      currentTrackListenable.value = current;
      positionListenable.value = p.position;
      notifyListeners();
      _startPositionTicker(p);
      onScrobble?.call(track, 'play');
      unawaited(_prefetchUpcomingUrls(force: true));
      await p.play();
    } catch (_) {
      if (generation == _generation) await _handlePlaybackFailure(p);
    }
  }
}
