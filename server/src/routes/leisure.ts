/**
 * 路线 D · 音乐与阅读外部源路由：
 *  - GET /api/leisure/status            查看当前生效的音乐/阅读外部源状态
 *  - GET /api/leisure/music/search      搜索在线音源（Navidrome / 自定义 API / 免费电台）
 *  - GET /api/leisure/music/stream/:id  透传音频流（支持 Range 拖动进度，凭据不暴露给客户端）
 *  - GET /api/leisure/books/search      搜索在线书源（OPDS 1.2 / Gutendex 公版书库）
 *  - GET /api/leisure/books/text        抓取远程书籍纯文本（含 SSRF 防护与 6MB 上限）
 */
import type { FastifyInstance } from 'fastify';
import { Readable } from 'node:stream';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { env } from '../config.js';
import { getDb, nowIso } from '../db/index.js';
import { isLlmConfigured } from '../lib/llm.js';
import {
  createPlaylistImportJob,
  executePlaylistImport,
  extractVisionPlaylistTracks,
  getMusicCharts,
  getMusicRecommendations,
  getPlaylistImportJob,
  isAcrCloudConfigured,
  recognizeMusicWithAcrCloud,
  recordMusicPlayEvent,
  runPlaylistImportJobNow,
  serializePlaylistImportJob,
} from '../lib/music-hub.js';
import {
  clearKugouSession,
  fetchMusicLyrics,
  getKugouStatusForMember,
  isKugouConfigured,
  kugouListPlaylistTracks,
  kugouListUserPlaylists,
  kugouQrCheck,
  kugouQrCreate,
  kugouResolvePlayUrl,
  kugouSearch,
  setKugouShareStream,
} from '../lib/kugou.js';
import {
  buildSubsonicStreamUrl,
  fetchBookText,
  getBookSourceStatus,
  getMusicSourceStatus,
  resolveCustomApiStreamUrl,
  searchBooks,
  searchMusic,
} from '../lib/leisure-sources.js';
import { HttpError } from '../lib/sync.js';
import { checkRecognizeBoundary } from '../lib/ai-boundary.js';

export async function registerLeisureRoutes(app: FastifyInstance): Promise<void> {
  app.get('/api/leisure/status', async (req) => ({
    music: isKugouConfigured()
      ? {
          provider: 'kugou',
          configured: true,
          label: '酷狗音乐（直连优先）',
          hint: '支持成员独立扫码登录、同步本人歌单/我喜欢，音频默认直连酷狗 CDN 省服务器流量',
        }
      : getMusicSourceStatus(),
    kugou: getKugouStatusForMember(req.member.id),
    books: getBookSourceStatus(),
  }));

  // ===== v2.5.3 酷狗音乐接口（成员独立会话；个人歌单严格隔离；音频直连优先、代理兜底） =====
  app.get('/api/leisure/kugou/status', async (req) => getKugouStatusForMember(req.member.id));

  app.post('/api/leisure/kugou/qr/create', async () => kugouQrCreate());

  app.get('/api/leisure/kugou/qr/check', async (req) => {
    const key = String((req.query as { key?: string }).key ?? '').trim();
    if (!key) throw new HttpError(400, 'missing_key', '缺少二维码 key');
    return kugouQrCheck(key, req.member.id);
  });

  app.post('/api/leisure/kugou/logout', async (req) => {
    clearKugouSession(req.member.id);
    return { ok: true, status: getKugouStatusForMember(req.member.id) };
  });

  app.patch('/api/leisure/kugou/settings', async (req) => {
    const body = z
      .object({ share_stream_with_family: z.boolean() })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);
    setKugouShareStream(req.member.id, body.data.share_stream_with_family);
    return { ok: true, status: getKugouStatusForMember(req.member.id) };
  });

  app.get('/api/leisure/kugou/playlists', async (req) => {
    const items = await kugouListUserPlaylists(req.member.id);
    return { items };
  });

  app.get('/api/leisure/kugou/playlists/:id/tracks', async (req) => {
    const id = String((req.params as { id?: string }).id ?? '').trim();
    if (!id) throw new HttpError(400, 'missing_id', '缺少歌单 ID');
    const items = await kugouListPlaylistTracks(req.member.id, id);
    return { items };
  });

  app.get('/api/leisure/kugou/play/:hash', async (req) => {
    const hash = String((req.params as { hash?: string }).hash ?? '').trim();
    return kugouResolvePlayUrl(hash, req.member.id);
  });

  // ===== v2.5.3 成员自建歌单（默认 owner_id 私有；可选 is_shared=1 共享为家庭歌单） =====
  let playlistShareColEnsured = false;
  const ensurePlaylistShareCol = (): void => {
    if (playlistShareColEnsured) return;
    try {
      const cols = getDb().prepare(`PRAGMA table_info(member_playlists)`).all() as Array<{ name?: string }>;
      if (cols.length > 0 && !cols.some((c) => c.name === 'is_shared')) {
        getDb().exec(`ALTER TABLE member_playlists ADD COLUMN is_shared INTEGER NOT NULL DEFAULT 0`);
      }
    } catch {
      // 最小测试库无 member_playlists 表时忽略
    }
    playlistShareColEnsured = true;
  };

  app.get('/api/leisure/playlists', async (req) => {
    ensurePlaylistShareCol();
    const scope = String((req.query as { scope?: string }).scope ?? 'mine').trim();
    const rows = (
      scope === 'family'
        ? getDb()
            .prepare(`SELECT p.id, p.name, p.tracks_json, p.is_shared, p.owner_id, p.created_at, p.updated_at, m.name AS owner_name
                      FROM member_playlists p LEFT JOIN members m ON m.id = p.owner_id
                      WHERE p.is_shared = 1 ORDER BY p.updated_at DESC LIMIT 100`)
            .all()
        : getDb()
            .prepare(`SELECT id, name, tracks_json, is_shared, owner_id, created_at, updated_at FROM member_playlists WHERE owner_id = ? ORDER BY updated_at DESC`)
            .all(req.member.id)
    ) as Array<{ id: string; name: string; tracks_json: string; is_shared?: number; owner_id?: string; owner_name?: string; created_at: string; updated_at: string }>;
    return {
      items: rows.map((r) => ({
        id: r.id,
        name: r.name,
        source: r.id.startsWith('import-') ? 'import' : 'member',
        tracks: (() => {
          try {
            const tracks = JSON.parse(r.tracks_json);
            if (!Array.isArray(tracks)) return [];
            if (r.owner_id === req.member.id) return tracks;
            return tracks.filter((track) => track && typeof track.id === 'string').map((track) => ({
              id: track.id,
              display_name: String(track.display_name ?? track.title ?? ''),
              duration_ms: Number(track.duration_ms ?? 0),
            }));
          } catch {
            return [];
          }
        })(),
        is_shared: Number(r.is_shared ?? 0) === 1,
        owner_id: r.owner_id ?? '',
        owner_name: r.owner_name ?? '',
        created_at: r.created_at,
        updated_at: r.updated_at,
      })),
    };
  });

  app.post('/api/leisure/playlists', async (req) => {
    const body = z
      .object({
        id: z.string().trim().max(64).optional(),
        name: z.string().trim().min(1, '歌单名不能为空').max(60),
        tracks: z.array(z.record(z.string(), z.unknown())).max(2000).optional(),
        is_shared: z.boolean().optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    ensurePlaylistShareCol();
    const id = body.data.id || randomUUID();
    const ts = nowIso();
    const tracksJson = JSON.stringify(body.data.tracks ?? []);
    const sharedFlag = body.data.is_shared == null ? null : (body.data.is_shared ? 1 : 0);
    const result = getDb()
      .prepare(
        `INSERT INTO member_playlists (id, owner_id, name, tracks_json, is_shared, created_at, updated_at)
         VALUES (?, ?, ?, ?, COALESCE(?, 0), ?, ?)
         ON CONFLICT(id) DO UPDATE SET
           name = excluded.name,
           tracks_json = excluded.tracks_json,
           is_shared = COALESCE(?, member_playlists.is_shared),
           updated_at = excluded.updated_at
         WHERE member_playlists.owner_id = ?`,
      )
      .run(id, req.member.id, body.data.name, tracksJson, sharedFlag, ts, ts, sharedFlag, req.member.id);
    if (result.changes !== 1) throw new HttpError(403, 'playlist_owner_required', '仅歌单所有者可修改');
    const stored = getDb().prepare('SELECT is_shared FROM member_playlists WHERE id = ? AND owner_id = ?')
      .get(id, req.member.id) as { is_shared: number };
    return { ok: true, id, name: body.data.name, is_shared: stored.is_shared === 1 };
  });

  app.delete('/api/leisure/playlists/:id', async (req) => {
    const id = String((req.params as { id?: string }).id ?? '').trim();
    const result = getDb().prepare(`DELETE FROM member_playlists WHERE id = ? AND owner_id = ?`).run(id, req.member.id);
    if (result.changes !== 1) throw new HttpError(403, 'playlist_owner_required', '仅歌单所有者可删除');
    return { ok: true };
  });

  app.get('/api/leisure/music/search', async (req) => {
    const query = req.query as { q?: string; limit?: string; page?: string };
    const q = (query.q ?? '').trim();
    const limit = Math.min(Math.max(Number(query.limit ?? 30) || 30, 1), 50);
    const page = Math.max(Number(query.page ?? 1) || 1, 1);
    try {
      if (isKugouConfigured() && q) {
        const paged = await kugouSearch(q, req.member.id, limit, page);
        return {
          provider: 'kugou',
          items: paged.items,
          page: paged.page,
          page_size: paged.page_size,
          total: paged.total,
          has_more: paged.has_more,
          status: {
            provider: 'kugou',
            configured: true,
            label: '酷狗音乐（直连优先）',
            hint: '默认手机直连酷狗 CDN 播放，省服务器流量',
          },
        };
      }
      const result = await searchMusic(q, { limit });
      return {
        ...result,
        page,
        page_size: limit,
        total: result.items.length,
        has_more: false,
        status: getMusicSourceStatus(),
      };
    } catch (e) {
      if (e instanceof HttpError) throw e;
      const msg = e instanceof Error ? e.message : String(e);
      throw new HttpError(502, 'music_source_error', `音乐外部源暂不可用：${msg}`);
    }
  });

  // v2.5.2 / v2.5.20：歌单导入（文本/多平台链接/AI 识图），支持最多 1000 首去重与限流并发匹配
  const importBodySchema = z.object({
    text: z.string().max(200_000).optional(),
    image_base64: z.string().max(4_000_000).optional(),
    image_mime: z.string().max(40).optional(),
    /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
    ocr_hint: z.string().max(20000).optional(),
    match_limit: z.coerce.number().int().min(1).max(1000).optional(),
  });

  app.post('/api/leisure/music/import-playlist', async (req) => {
    const body = importBodySchema.safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    const { text, image_base64: imageB64, image_mime: imageMime, ocr_hint: ocrHint } = body.data;
    const boundary = checkRecognizeBoundary('playlist', ocrHint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!text?.trim() && !imageB64?.trim()) {
      throw new HttpError(400, 'missing_input', '请提供歌单文本/链接或歌单截图');
    }

    if (imageB64 && imageB64.trim()) {
      const visionTracks = await extractVisionPlaylistTracks(imageB64, imageMime);
      return executePlaylistImport(
        { ...(body.data.match_limit !== undefined ? { match_limit: body.data.match_limit } : {}) },
        {
          preExtracted: visionTracks,
          memberId: req.member.id,
          ...(body.data.match_limit !== undefined ? { matchLimit: body.data.match_limit } : {}),
        },
      );
    }

    return executePlaylistImport(
      { text: text ?? '', ...(body.data.match_limit !== undefined ? { match_limit: body.data.match_limit } : {}) },
      { memberId: req.member.id },
    );
  });

  // v2.5.20：大歌单异步导入任务（立即返回 job_id，成员间严格隔离）
  app.post('/api/leisure/music/import-playlist/jobs', async (req) => {
    const body = importBodySchema.safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    const boundary = checkRecognizeBoundary('playlist', body.data.ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!body.data.text?.trim() && !body.data.image_base64?.trim()) {
      throw new HttpError(400, 'missing_input', '请提供歌单文本/链接或歌单截图');
    }
    if (body.data.image_base64?.trim() && !isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '服务端尚未配置 AI 视觉模型，无法识图提取歌单');
    }
    const job = createPlaylistImportJob(req.member.id, body.data);
    void runPlaylistImportJobNow(job.job_id, req.member.id).catch(() => {});
    return { job_id: job.job_id };
  });

  app.get('/api/leisure/music/import-playlist/jobs/:id', async (req) => {
    const { id } = req.params as { id: string };
    const job = getPlaylistImportJob(id, req.member.id);
    if (!job) throw new HttpError(404, 'job_not_found', '歌单导入任务不存在');
    return serializePlaylistImportJob(job);
  });

  // v2.5.20：电台榜单与热搜关键词
  app.get('/api/leisure/music/charts', async (req) => {
    const q = req.query as { refresh?: string };
    return getMusicCharts({ memberId: req.member.id, refresh: q.refresh === '1' });
  });

  // v2.5.20：播放行为上报与轻量场景推荐
  app.post('/api/leisure/music/scrobble', async (req) => {
    const body = z
      .object({
        track_id: z.string().min(1).max(300),
        title: z.string().min(1).max(200),
        artist: z.string().max(200).default(''),
        event: z.enum(['play', 'complete', 'skip', 'favorite']),
        hour: z.number().int().min(0).max(23).optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    recordMusicPlayEvent(getDb(), {
      ownerId: req.member.id,
      trackId: body.data.track_id,
      title: body.data.title,
      artist: body.data.artist,
      event: body.data.event,
      ...(body.data.hour !== undefined ? { hour: body.data.hour } : {}),
    });
    return { ok: true };
  });

  app.get('/api/leisure/music/recommendations', async (req) => {
    const q = req.query as { refresh?: string };
    return getMusicRecommendations(getDb(), req.member.id, { refresh: q.refresh === '1' });
  });

  // v2.5.20：可选 ACRCloud 听歌识曲
  app.get('/api/leisure/music/recognition/status', async () => ({
    enabled: isAcrCloudConfigured(),
  }));

  app.post('/api/leisure/music/recognition', async (req) => {
    const body = z
      .object({ audio_base64: z.string().min(1).max(3_000_000) })
      .safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    return recognizeMusicWithAcrCloud(body.data.audio_base64);
  });

  // v2.5.5：歌词自动匹配（酷狗优先 + LRCLIB 同步歌词库兜底，本地音频同样可匹配歌词）
  app.get('/api/leisure/music/lyrics', async (req) => {
    const q = req.query as {
      hash?: string;
      title?: string;
      artist?: string;
      duration_ms?: string;
    };
    const hash = (q.hash ?? '').trim();
    const title = (q.title ?? '').trim();
    const artist = (q.artist ?? '').trim();
    const durationMs = Number(q.duration_ms ?? 0) || 0;
    if (!hash && !title) {
      return { source: 'none', lrc: '', plain: '', cover_url: '' };
    }
    return fetchMusicLyrics({
      hash,
      title,
      artist,
      durationMs,
      memberId: req.member.id,
    });
  });

  app.get('/api/leisure/music/stream/:id', async (req, reply) => {
    const { id } = req.params as { id: string };
    const trackId = (id ?? '').trim();
    if (!trackId) {
      throw new HttpError(400, 'invalid_track_id', '缺少曲目 ID');
    }
    const status = getMusicSourceStatus();
    let upstreamUrl: string | null = null;
    if (trackId.startsWith('kugou:') && isKugouConfigured()) {
      const resolved = await kugouResolvePlayUrl(trackId, req.member.id);
      upstreamUrl = resolved.direct_url;
    } else if (status.provider === 'subsonic') {
      upstreamUrl = buildSubsonicStreamUrl(trackId);
    } else if (status.provider === 'custom_api') {
      upstreamUrl = await resolveCustomApiStreamUrl(trackId);
    }
    if (!upstreamUrl) {
      throw new HttpError(404, 'stream_unavailable', '当前音源未提供该曲目音频流');
    }

    const headers: Record<string, string> = { 'User-Agent': 'LifeOS/2.4' };
    const range = req.headers.range;
    if (typeof range === 'string' && range.trim()) {
      headers['Range'] = range;
    }

    const upstream = await fetch(upstreamUrl, {
      headers,
      redirect: 'follow',
      signal: AbortSignal.timeout(Math.max(env.LEISURE_SOURCE_TIMEOUT_MS, 20000)),
    });
    if (!upstream.ok && upstream.status !== 206) {
      throw new HttpError(502, 'upstream_stream_error', `上游音频流返回 ${upstream.status}`);
    }

    reply.code(upstream.status);
    for (const h of ['content-type', 'content-length', 'content-range', 'accept-ranges']) {
      const v = upstream.headers.get(h);
      if (v) reply.header(h, v);
    }
    reply.header('Cache-Control', 'private, max-age=300');
    if (!upstream.body) {
      return reply.send();
    }
    return reply.send(Readable.fromWeb(upstream.body as Parameters<typeof Readable.fromWeb>[0]));
  });

  app.get('/api/leisure/books/search', async (req) => {
    const query = req.query as { q?: string; limit?: string };
    const q = (query.q ?? '').trim();
    const limit = Number(query.limit ?? 20) || 20;
    try {
      const result = await searchBooks(q, { limit });
      return {
        ...result,
        status: getBookSourceStatus(),
      };
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      throw new HttpError(502, 'book_source_error', `阅读外部源暂不可用：${msg}`);
    }
  });

  app.get('/api/leisure/books/text', async (req) => {
    const query = req.query as { url?: string };
    const rawUrl = (query.url ?? '').trim();
    if (!rawUrl) {
      throw new HttpError(400, 'missing_url', '缺少书籍链接');
    }
    try {
      return await fetchBookText(rawUrl);
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      if (msg === 'disallowed_book_url') {
        throw new HttpError(400, 'disallowed_book_url', '不允许访问该书籍地址');
      }
      if (msg === 'book_too_large') {
        throw new HttpError(413, 'book_too_large', '书籍体积超过 6MB 上限');
      }
      throw new HttpError(502, 'book_fetch_error', `书籍正文获取失败：${msg}`);
    }
  });
}
