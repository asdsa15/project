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
import { chatCompletion, extractJsonObject, isLlmConfigured } from '../lib/llm.js';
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

  // ===== v2.5.3 成员私有自建歌单（按 owner_id 严格隔离，家人互不可见） =====
  app.get('/api/leisure/playlists', async (req) => {
    const rows = getDb()
      .prepare(`SELECT id, name, tracks_json, created_at, updated_at FROM member_playlists WHERE owner_id = ? ORDER BY updated_at DESC`)
      .all(req.member.id) as Array<{ id: string; name: string; tracks_json: string; created_at: string; updated_at: string }>;
    return {
      items: rows.map((r) => ({
        id: r.id,
        name: r.name,
        tracks: (() => {
          try {
            return JSON.parse(r.tracks_json);
          } catch {
            return [];
          }
        })(),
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
        tracks: z.array(z.record(z.string(), z.unknown())).max(500).optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    const id = body.data.id || randomUUID();
    const ts = nowIso();
    const tracksJson = JSON.stringify(body.data.tracks ?? []);
    getDb()
      .prepare(
        `INSERT INTO member_playlists (id, owner_id, name, tracks_json, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?)
         ON CONFLICT(id) DO UPDATE SET
           name = excluded.name,
           tracks_json = excluded.tracks_json,
           updated_at = excluded.updated_at
         WHERE member_playlists.owner_id = ?`,
      )
      .run(id, req.member.id, body.data.name, tracksJson, ts, ts, req.member.id);
    return { ok: true, id, name: body.data.name };
  });

  app.delete('/api/leisure/playlists/:id', async (req) => {
    const id = String((req.params as { id?: string }).id ?? '').trim();
    getDb().prepare(`DELETE FROM member_playlists WHERE id = ? AND owner_id = ?`).run(id, req.member.id);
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

  // v2.5.2：歌单导入（粘贴歌单文本/链接）或 AI 识图批量识别歌单截图，并自动尝试匹配在线音源
  app.post('/api/leisure/music/import-playlist', async (req) => {
    const body = z
      .object({
        text: z.string().max(40_000).optional(),
        image_base64: z.string().max(4_000_000).optional(),
        image_mime: z.string().max(40).optional(),
        /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
        ocr_hint: z.string().max(20000).optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    const { text, image_base64: imageB64, image_mime: imageMime, ocr_hint: ocrHint } = body.data;
    // §2 发送前数据边界：歌单截图为允许型固定 kind=playlist，仅对可选 OCR 提示做敏感文本拦截，
    // 命中时在调用视觉模型前直接 403（服务端无法独立 OCR 验证图片像素内容）。
    const boundary = checkRecognizeBoundary('playlist', ocrHint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!text?.trim() && !imageB64?.trim()) {
      throw new HttpError(400, 'missing_input', '请提供歌单文本/链接或歌单截图');
    }

    type ExtractedTrack = { title: string; artist: string };
    const extracted: ExtractedTrack[] = [];

    if (imageB64 && imageB64.trim()) {
      if (!isLlmConfigured()) {
        throw new HttpError(503, 'llm_not_configured', '服务端尚未配置 AI 视觉模型，无法识图提取歌单');
      }
      const cleaned = imageB64.replace(/^data:image\/[a-zA-Z0-9+.-]+;base64,/, '').trim();
      const mime = (imageMime ?? 'image/jpeg').trim() || 'image/jpeg';
      const dataUrl = `data:${mime};base64,${cleaned}`;
      const llmRes = await chatCompletion(
        [
          {
            role: 'system',
            content:
              '你是音乐歌单识别助手。请从用户上传的音乐 App 歌单/我喜欢截图中提取所有歌曲名称和歌手名。' +
              '严格只输出 JSON：{"tracks":[{"title":"歌名","artist":"歌手"}]}，忽略电量/时间/按钮/音质标签(SQ/VIP/Hi-Res)等无关文字。',
          },
          {
            role: 'user',
            content: [
              { type: 'text', text: '请识别这张截图中的所有歌曲名和歌手，返回 JSON。' },
              { type: 'image_url', image_url: { url: dataUrl } },
            ] as unknown as string,
          },
        ],
        { feature: 'vision', temperature: 0.1, maxTokens: 2048 },
      );
      const parsed = extractJsonObject(llmRes.content) as { tracks?: Array<{ title?: unknown; artist?: unknown }> } | null;
      const list = Array.isArray(parsed?.tracks) ? parsed!.tracks : [];
      for (const item of list) {
        const title = String(item?.title ?? '').trim();
        const artist = String(item?.artist ?? '').trim();
        if (title) extracted.push({ title, artist });
      }
    } else if (text && text.trim()) {
      // 解析粘贴的歌单文本（支持「1. 晴天 - 周杰伦」「晴天 — 周杰伦」「《晴天》周杰伦」等格式）
      const lines = text
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter((l) => l.length > 0 && !/^https?:\/\//i.test(l));
      for (const raw of lines) {
        const cleaned = raw.replace(/^\d+[\.\)、\s]+/, '').trim();
        if (!cleaned) continue;
        const m = cleaned.match(/^(.+?)\s*[-—–·\/]\s*(.+)$/);
        if (m) {
          const title = m[1]!.replace(/^[《「"']+|[》」"']+$/g, '').trim();
          const artist = m[2]!.trim();
          if (title) extracted.push({ title, artist });
        } else {
          extracted.push({ title: cleaned.replace(/^[《「"']+|[》」"']+$/g, '').trim(), artist: '' });
        }
      }
    }

    // 去重并限制单次最多 40 首
    const seen = new Set<string>();
    const unique: ExtractedTrack[] = [];
    for (const t of extracted) {
      const k = `${t.title.toLowerCase()}|${t.artist.toLowerCase()}`;
      if (seen.has(k)) continue;
      seen.add(k);
      unique.push(t);
      if (unique.length >= 40) break;
    }

    // 若服务端已配置在线音源（含酷狗），尝试为前 20 首匹配真实可播流
    const useKugou = isKugouConfigured();
    const status = useKugou
      ? {
          provider: 'kugou',
          configured: true,
          label: '酷狗音乐（直连优先）',
          hint: '自动匹配酷狗音源',
        }
      : getMusicSourceStatus();
    const canMatch = useKugou || status.provider === 'subsonic' || status.provider === 'custom_api';
    const results = await Promise.all(
      unique.map(async (t, idx) => {
        if (!canMatch || idx >= 20) {
          return { ...t, matched: null };
        }
        try {
          const q = t.artist ? `${t.title} ${t.artist}` : t.title;
          if (useKugou) {
            const found = await kugouSearch(q, req.member.id, 1, 1);
            return { ...t, matched: found.items[0] ?? null };
          }
          const found = await searchMusic(q, { limit: 1 });
          return { ...t, matched: found.items[0] ?? null };
        } catch {
          return { ...t, matched: null };
        }
      }),
    );

    return {
      tracks: results,
      source: imageB64 ? 'vision' : 'text',
      music_status: status,
    };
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
