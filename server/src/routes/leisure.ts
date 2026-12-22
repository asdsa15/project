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
import { env } from '../config.js';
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

export async function registerLeisureRoutes(app: FastifyInstance): Promise<void> {
  app.get('/api/leisure/status', async () => ({
    music: getMusicSourceStatus(),
    books: getBookSourceStatus(),
  }));

  app.get('/api/leisure/music/search', async (req) => {
    const query = req.query as { q?: string; limit?: string };
    const q = (query.q ?? '').trim();
    const limit = Number(query.limit ?? 20) || 20;
    try {
      const result = await searchMusic(q, { limit });
      return {
        ...result,
        status: getMusicSourceStatus(),
      };
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      throw new HttpError(502, 'music_source_error', `音乐外部源暂不可用：${msg}`);
    }
  });

  app.get('/api/leisure/music/stream/:id', async (req, reply) => {
    const { id } = req.params as { id: string };
    const trackId = (id ?? '').trim();
    if (!trackId) {
      throw new HttpError(400, 'invalid_track_id', '缺少曲目 ID');
    }
    const status = getMusicSourceStatus();
    let upstreamUrl: string | null = null;
    if (status.provider === 'subsonic') {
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
