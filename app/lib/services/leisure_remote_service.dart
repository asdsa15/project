// 路线 D · 音乐与阅读外部源客户端（对接服务端 /api/leisure/*）。
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_client.dart';

class LeisureRemoteTrack {
  const LeisureRemoteTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationSec,
    required this.streamUrl,
    required this.provider,
    this.isLive = false,
  });

  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationSec;
  final String streamUrl;
  final String provider;
  final bool isLive;

  factory LeisureRemoteTrack.fromJson(Map<String, dynamic> m) {
    return LeisureRemoteTrack(
      id: (m['id'] ?? '').toString(),
      title: (m['title'] ?? '未命名曲目').toString(),
      artist: (m['artist'] ?? '').toString(),
      album: (m['album'] ?? '').toString(),
      durationSec: (m['duration_sec'] as num?)?.toInt() ?? 0,
      streamUrl: (m['stream_url'] ?? '').toString(),
      provider: (m['provider'] ?? '').toString(),
      isLive: m['is_live'] == true,
    );
  }
}

class LeisureRemoteBook {
  const LeisureRemoteBook({
    required this.id,
    required this.title,
    required this.author,
    required this.summary,
    required this.textUrl,
    required this.format,
    required this.provider,
  });

  final String id;
  final String title;
  final String author;
  final String summary;
  final String textUrl;
  final String format;
  final String provider;

  factory LeisureRemoteBook.fromJson(Map<String, dynamic> m) {
    return LeisureRemoteBook(
      id: (m['id'] ?? '').toString(),
      title: (m['title'] ?? '未命名书籍').toString(),
      author: (m['author'] ?? '未知作者').toString(),
      summary: (m['summary'] ?? '').toString(),
      textUrl: (m['text_url'] ?? '').toString(),
      format: (m['format'] ?? 'txt').toString(),
      provider: (m['provider'] ?? '').toString(),
    );
  }
}

class LeisureSearchResult<T> {
  const LeisureSearchResult({
    required this.provider,
    required this.label,
    required this.hint,
    required this.items,
  });

  final String provider;
  final String label;
  final String hint;
  final List<T> items;
}

class LeisureRemoteService {
  LeisureRemoteService(this.apiClient, {http.Client? httpClient})
    : _http = httpClient ?? http.Client();

  final LifeOsApiClient apiClient;
  final http.Client _http;

  String get serverOrigin {
    final base = apiClient.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return base;
  }

  Map<String, String> get authHeaders {
    final key = apiClient.apiKey.trim();
    return {
      'Accept': 'application/json',
      if (key.isNotEmpty) 'X-Api-Key': key,
      if (key.isNotEmpty) 'Authorization': 'Bearer $key',
    };
  }

  /// 将服务端返回的相对流路径（如 `/api/leisure/music/stream/123`）解析为完整可播 URL。
  String resolveStreamUrl(String raw) {
    final s = raw.trim();
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    if (s.startsWith('/')) return '$serverOrigin$s';
    return '$serverOrigin/$s';
  }

  Future<Map<String, dynamic>> _getJson(String pathAndQuery) async {
    final origin = serverOrigin;
    if (origin.isEmpty) {
      throw Exception('尚未配置服务器地址');
    }
    final uri = Uri.parse('$origin$pathAndQuery');
    final res = await _http
        .get(uri, headers: authHeaders)
        .timeout(const Duration(seconds: 20));
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = decoded is Map
          ? (decoded['message'] ?? decoded['error'] ?? '请求失败').toString()
          : 'HTTP ${res.statusCode}';
      throw Exception(msg);
    }
    return decoded is Map
        ? Map<String, dynamic>.from(decoded)
        : <String, dynamic>{};
  }

  Future<LeisureSearchResult<LeisureRemoteTrack>> searchMusic(String query) async {
    final q = Uri.encodeQueryComponent(query.trim());
    final data = await _getJson('/api/leisure/music/search?q=$q&limit=20');
    final status = data['status'] is Map
        ? Map<String, dynamic>.from(data['status'] as Map)
        : const <String, dynamic>{};
    final rawItems = data['items'] is List ? data['items'] as List : const [];
    final items = rawItems
        .whereType<Map>()
        .map((m) => LeisureRemoteTrack.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    return LeisureSearchResult<LeisureRemoteTrack>(
      provider: (data['provider'] ?? status['provider'] ?? '').toString(),
      label: (status['label'] ?? '在线音源').toString(),
      hint: (status['hint'] ?? '').toString(),
      items: items,
    );
  }

  /// v2.5.2：通过歌单文本/链接或 AI 识图批量识别歌曲，返回候选曲目列表（可含在线音源匹配结果）。
  Future<List<({String title, String artist, LeisureRemoteTrack? matched})>> importPlaylist({
    String? text,
    String? imageBase64,
    String? imageMime,
  }) async {
    final origin = serverOrigin;
    if (origin.isEmpty) {
      throw Exception('尚未配置服务器地址');
    }
    final uri = Uri.parse('$origin/api/leisure/music/import-playlist');
    final res = await _http
        .post(
          uri,
          headers: {
            ...authHeaders,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            if (text != null && text.trim().isNotEmpty) 'text': text.trim(),
            if (imageBase64 != null && imageBase64.trim().isNotEmpty) 'image_base64': imageBase64.trim(),
            if (imageMime != null && imageMime.trim().isNotEmpty) 'image_mime': imageMime.trim(),
          }),
        )
        .timeout(const Duration(seconds: 60));
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = decoded is Map
          ? (decoded['message'] ?? decoded['error'] ?? '导入失败').toString()
          : 'HTTP ${res.statusCode}';
      throw Exception(msg);
    }
    final tracks = (decoded is Map && decoded['tracks'] is List)
        ? decoded['tracks'] as List
        : const [];
    return tracks.whereType<Map>().map((raw) {
      final m = Map<String, dynamic>.from(raw);
      final matchedRaw = m['matched'];
      final matched = matchedRaw is Map
          ? LeisureRemoteTrack.fromJson(Map<String, dynamic>.from(matchedRaw))
          : null;
      return (
        title: (m['title'] ?? '').toString().trim(),
        artist: (m['artist'] ?? '').toString().trim(),
        matched: matched,
      );
    }).where((e) => e.title.isNotEmpty).toList();
  }

  Future<LeisureSearchResult<LeisureRemoteBook>> searchBooks(String query) async {
    final q = Uri.encodeQueryComponent(query.trim());
    final data = await _getJson('/api/leisure/books/search?q=$q&limit=20');
    final status = data['status'] is Map
        ? Map<String, dynamic>.from(data['status'] as Map)
        : const <String, dynamic>{};
    final rawItems = data['items'] is List ? data['items'] as List : const [];
    final items = rawItems
        .whereType<Map>()
        .map((m) => LeisureRemoteBook.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    return LeisureSearchResult<LeisureRemoteBook>(
      provider: (data['provider'] ?? status['provider'] ?? '').toString(),
      label: (status['label'] ?? '在线书源').toString(),
      hint: (status['hint'] ?? '').toString(),
      items: items,
    );
  }

  Future<String> fetchBookText(String bookUrl) async {
    final u = Uri.encodeQueryComponent(bookUrl.trim());
    final data = await _getJson('/api/leisure/books/text?url=$u');
    return (data['content'] ?? '').toString();
  }
}
