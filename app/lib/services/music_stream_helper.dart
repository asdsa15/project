import 'dart:async';

import '../services/api_client.dart';
import '../services/leisure_remote_service.dart';
import '../services/leisure_store.dart';
import '../services/local_playback.dart';

String? extractKugouHashFromTrack(LeisureMediaItem track) {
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

LeisureMediaItem withLeisureItemUri(LeisureMediaItem t, String nextUri) {
  return LeisureMediaItem(
    id: t.id,
    memberScope: t.memberScope,
    mediaType: t.mediaType,
    uri: nextUri,
    displayName: t.displayName,
    fingerprint: t.fingerprint,
    durationMs: t.durationMs,
    favorite: t.favorite,
    positionMs: t.positionMs,
    updatedAt: t.updatedAt,
  );
}

/// 把播放内核的 urlResolver 绑定到当前服务端会话：
/// 切歌前 / 临近切歌预取 / 直连 403 回退 均通过该回调刷新酷狗直连地址。
void bindMusicUrlResolver(LifeOsApiClient client) {
  final remote = LeisureRemoteService(client);
  LocalPlayback.instance.urlResolver = (track) async {
    final hash = extractKugouHashFromTrack(track);
    if (hash != null && hash.isNotEmpty) {
      final r = await remote.resolveKugouPlayUrl(hash);
      return (directUrl: r.directUrl, proxyUrl: r.proxyUrl);
    }
    return (directUrl: track.uri, proxyUrl: track.uri);
  };
  LocalPlayback.instance.onScrobble = (track, event) {
    final raw = track.displayName.trim();
    var title = raw;
    var artist = '';
    final idx = raw.indexOf(' · ');
    if (idx > 0) {
      title = raw.substring(0, idx).trim();
      artist = raw.substring(idx + 3).trim();
    }
    unawaited(remote.scrobble(trackId: track.id, title: title, artist: artist, event: event));
  };
}

LeisureMediaItem leisureItemFromRemoteTrack(
  LeisureRemoteTrack t,
  String scope,
  LifeOsApiClient client, {
  int updatedAt = 0,
}) {
  final remote = LeisureRemoteService(client);
  final display = t.artist.isEmpty ? t.title : '${t.title} · ${t.artist}';
  return LeisureMediaItem(
    id: 'remote-${t.provider}-${t.id}',
    memberScope: scope,
    mediaType: 'music',
    uri: remote.resolveStreamUrl(t.streamUrl),
    displayName: display,
    fingerprint: t.streamUrl,
    durationMs: t.durationSec * 1000,
    updatedAt: updatedAt > 0 ? updatedAt : DateTime.now().millisecondsSinceEpoch,
  );
}

/// 播放一组在线曲目：先解析起始曲目的酷狗直连地址（失败自动走代理流），队列其余曲目由内核自动预取。
Future<void> playRemoteMusicQueue({
  required LifeOsApiClient client,
  required List<LeisureRemoteTrack> tracks,
  required LeisureRemoteTrack start,
  required String memberScope,
  bool repeat = false,
  bool shuffle = false,
  LeisureDatabase? db,
}) async {
  final audio = LocalPlayback.instance;
  final remote = LeisureRemoteService(client);
  bindMusicUrlResolver(client);
  final now = DateTime.now().millisecondsSinceEpoch;
  var queue = [
    for (var i = 0; i < tracks.length; i++)
      leisureItemFromRemoteTrack(tracks[i], memberScope, client, updatedAt: now + i),
  ];
  var target = queue.firstWhere(
    (e) => e.id == 'remote-${start.provider}-${start.id}',
    orElse: () => queue.first,
  );
  final hash = extractKugouHashFromTrack(target);
  if (hash != null && hash.isNotEmpty) {
    try {
      final resolved = await remote.resolveKugouPlayUrl(hash);
      if (resolved.directUrl.isNotEmpty) {
        final directItem = withLeisureItemUri(target, resolved.directUrl);
        queue = [for (final q in queue) q.id == target.id ? directItem : q];
        target = directItem;
      }
    } catch (_) {
      // 直连解析失败时 target 仍是服务端代理流 URI，交由 LocalPlayback 播放
    }
  }
  await audio.start(
    queue,
    target,
    repeat: repeat,
    shuffle: shuffle,
    serverHeaders: remote.authHeaders,
    serverOrigin: remote.serverOrigin,
  );
}
