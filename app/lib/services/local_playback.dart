import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';

import 'leisure_store.dart';

/// 只维护一台播放器。离开曲库时继续播放，换成员时丢弃旧队列。
class LocalPlayback extends ChangeNotifier {
  LocalPlayback._();
  static final instance = LocalPlayback._();
  AudioPlayer? _player;
  String? _scope;
  List<LeisureMediaItem> _queue = [];
  Timer? _saveTimer;
  Timer? _sleep;
  StreamSubscription<void>? _noisySub;
  StreamSubscription<AudioInterruptionEvent>? _interruptSub;
  bool _resumeAfterInterrupt = false;
  int _generation = 0;
  bool get timerActive => _sleep?.isActive ?? false;
  AudioPlayer? get player => _player;
  List<LeisureMediaItem> get queue => List.unmodifiable(_queue);
  LeisureMediaItem? get current {
    final index = _player?.currentIndex;
    return index == null || index >= _queue.length ? null : _queue[index];
  }

  Future<void> seek(Duration position) async {
    final p = _player;
    if (p == null) return;
    try {
      await p.seek(position);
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
      if (state.playing) {
        _saveTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
          if (p.playing) unawaited(save());
        });
      } else {
        _saveTimer?.cancel();
        _saveTimer = null;
        unawaited(save());
      }
      notifyListeners();
    });
    p.currentIndexStream.listen((_) {
      if (p == _player) notifyListeners();
    });
    p.errorStream.listen((_) => _failed(p));
    return p;
  }

  void _failed(AudioPlayer p) {
    if (p != _player) return;
    error = '无法播放，请检查文件或重新导入';
    notifyListeners();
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
      _failed(p);
    }
  }

  AudioSource _buildSource(
    LeisureMediaItem t, {
    Map<String, String>? serverHeaders,
    String? serverOrigin,
  }) {
    final tag = MediaItem(id: t.id, title: t.displayName);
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
      notifyListeners();
      await p.play();
    } catch (_) {
      if (generation == _generation) _failed(p);
    }
  }
}
