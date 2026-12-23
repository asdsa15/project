/**
 * 路线 D · 音乐与阅读外部源适配层（服务端统一代理与解析，客户端纯播放/纯渲染）。
 *
 * 音乐支持（按优先级自动选择）：
 *  1. Navidrome / Subsonic API（MUSIC_SUBSONIC_URL + USER + PASS，推荐自建零失效）
 *  2. 自定义开源音乐 API（MUSIC_API_URL，兼容 /search?keywords= 与 /url?id=）
 *  3. 零配置免费公网电台（radio-browser.info，开箱即测流媒体播放）
 *
 * 阅读支持（按优先级自动选择）：
 *  1. 标准 OPDS 1.2 书库（READER_OPDS_URL，兼容 Calibre-Web / Kavita / Komga）
 *  2. 零配置公版免费书库（gutendex.com，Project Gutenberg UTF-8 TXT）
 */
import { createHash, randomBytes } from 'node:crypto';
import { env } from '../config.js';

export interface RemoteMusicTrack {
  id: string;
  title: string;
  artist: string;
  album: string;
  duration_sec: number;
  stream_url: string;
  cover_url?: string;
  provider: 'subsonic' | 'custom_api' | 'radio_browser' | 'kugou';
  is_live?: boolean;
}

export interface RemoteBookItem {
  id: string;
  title: string;
  author: string;
  summary: string;
  text_url: string;
  format: 'txt' | 'html' | 'other';
  provider: 'opds' | 'gutendex';
}

export interface LeisureSourceStatus {
  provider: string;
  label: string;
  configured: boolean;
  hint: string;
}

export type FetchLike = typeof fetch;

const MAX_BOOK_TEXT_BYTES = 6 * 1024 * 1024; // 单本 TXT 上限 6MB

function trimEnv(v: string | undefined): string {
  return (v ?? '').trim();
}

function stripTrailingSlash(url: string): string {
  return url.replace(/\/+$/, '');
}

export function getMusicSourceStatus(): LeisureSourceStatus {
  const subUrl = trimEnv(env.MUSIC_SUBSONIC_URL);
  const subUser = trimEnv(env.MUSIC_SUBSONIC_USER);
  const subPass = trimEnv(env.MUSIC_SUBSONIC_PASS);
  if (subUrl && subUser && subPass) {
    return {
      provider: 'subsonic',
      label: 'Navidrome / Subsonic 自建曲库',
      configured: true,
      hint: '已连接自建曲库，支持搜索与无损流式播放',
    };
  }
  const customUrl = trimEnv(env.MUSIC_API_URL);
  if (customUrl) {
    return {
      provider: 'custom_api',
      label: '自定义开源音源',
      configured: true,
      hint: '已连接自定义开源音乐 API',
    };
  }
  return {
    provider: 'radio_browser',
    label: '免费公网电台（默认）',
    configured: false,
    hint: '未配置自建曲库，当前提供免费公网电台；配置 MUSIC_SUBSONIC_URL 可接入 Navidrome',
  };
}

export function getBookSourceStatus(): LeisureSourceStatus {
  const opdsUrl = trimEnv(env.READER_OPDS_URL);
  if (opdsUrl) {
    return {
      provider: 'opds',
      label: 'OPDS 私人书库',
      configured: true,
      hint: '已连接 OPDS 书库（Calibre-Web / Kavita）',
    };
  }
  return {
    provider: 'gutendex',
    label: '公版免费书库（默认）',
    configured: false,
    hint: '未配置私人书库，当前提供公版免费 TXT 书库；配置 READER_OPDS_URL 可接入 Calibre-Web / Kavita',
  };
}

export function buildSubsonicAuthParams(
  user: string,
  pass: string,
  salt?: string,
): URLSearchParams {
  const s = salt ?? randomBytes(6).toString('hex');
  const token = createHash('md5').update(`${pass}${s}`).digest('hex');
  return new URLSearchParams({
    u: user,
    t: token,
    s,
    v: '1.16.1',
    c: 'LifeOS',
    f: 'json',
  });
}

export function buildSubsonicStreamUrl(trackId: string): string | null {
  const base = stripTrailingSlash(trimEnv(env.MUSIC_SUBSONIC_URL));
  const user = trimEnv(env.MUSIC_SUBSONIC_USER);
  const pass = trimEnv(env.MUSIC_SUBSONIC_PASS);
  if (!base || !user || !pass) return null;
  const params = buildSubsonicAuthParams(user, pass);
  params.set('id', trackId);
  return `${base}/rest/stream.view?${params.toString()}`;
}

export async function searchMusic(
  query: string,
  opts?: { limit?: number; fetchImpl?: FetchLike },
): Promise<{ provider: string; items: RemoteMusicTrack[] }> {
  const q = query.trim();
  const limit = Math.min(Math.max(opts?.limit ?? 20, 1), 40);
  const fetchImpl = opts?.fetchImpl ?? fetch;
  const timeoutMs = env.LEISURE_SOURCE_TIMEOUT_MS;
  const status = getMusicSourceStatus();

  if (status.provider === 'subsonic') {
    const base = stripTrailingSlash(trimEnv(env.MUSIC_SUBSONIC_URL));
    const params = buildSubsonicAuthParams(
      trimEnv(env.MUSIC_SUBSONIC_USER),
      trimEnv(env.MUSIC_SUBSONIC_PASS),
    );
    params.set('query', q || ' ');
    params.set('songCount', String(limit));
    params.set('artistCount', '0');
    params.set('albumCount', '0');
    const res = await fetchImpl(`${base}/rest/search3.view?${params.toString()}`, {
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (!res.ok) throw new Error(`subsonic_http_${res.status}`);
    const json = (await res.json()) as {
      'subsonic-response'?: {
        status?: string;
        searchResult3?: { song?: Array<Record<string, unknown>> };
      };
    };
    const songs = json['subsonic-response']?.searchResult3?.song ?? [];
    const items: RemoteMusicTrack[] = songs
      .map<RemoteMusicTrack | null>((s) => {
        const id = String(s.id ?? '').trim();
        if (!id) return null;
        return {
          id,
          title: String(s.title ?? '未命名曲目').trim() || '未命名曲目',
          artist: String(s.artist ?? '未知歌手').trim() || '未知歌手',
          album: String(s.album ?? '').trim(),
          duration_sec: Number(s.duration ?? 0) || 0,
          stream_url: `/api/leisure/music/stream/${encodeURIComponent(id)}`,
          provider: 'subsonic' as const,
          is_live: false,
        };
      })
      .filter((x): x is RemoteMusicTrack => x !== null);
    return { provider: 'subsonic', items };
  }

  if (status.provider === 'custom_api') {
    const base = stripTrailingSlash(trimEnv(env.MUSIC_API_URL));
    const token = trimEnv(env.MUSIC_API_TOKEN);
    const headers: Record<string, string> = { Accept: 'application/json' };
    if (token) headers['Authorization'] = `Bearer ${token}`;
    const res = await fetchImpl(
      `${base}/search?keywords=${encodeURIComponent(q)}&limit=${limit}`,
      { headers, signal: AbortSignal.timeout(timeoutMs) },
    );
    if (!res.ok) throw new Error(`music_api_http_${res.status}`);
    const raw = (await res.json()) as Record<string, unknown>;
    const listRaw =
      (Array.isArray(raw) ? raw : null) ??
      (Array.isArray(raw.items) ? raw.items : null) ??
      (Array.isArray((raw.result as Record<string, unknown> | undefined)?.songs)
        ? ((raw.result as Record<string, unknown>).songs as unknown[])
        : null) ??
      (Array.isArray((raw.data as Record<string, unknown> | undefined)?.list)
        ? ((raw.data as Record<string, unknown>).list as unknown[])
        : []);
    const items: RemoteMusicTrack[] = (listRaw as Array<Record<string, unknown>>)
      .slice(0, limit)
      .map<RemoteMusicTrack | null>((s) => {
        const id = String(s.id ?? s.songid ?? '').trim();
        const directUrl = String(s.url ?? s.stream_url ?? '').trim();
        if (!id && !directUrl) return null;
        const artistsArr = Array.isArray(s.artists)
          ? (s.artists as Array<Record<string, unknown>>)
              .map((a) => String(a.name ?? '').trim())
              .filter(Boolean)
              .join(' / ')
          : '';
        return {
          id: id || createHash('sha1').update(directUrl).digest('hex').slice(0, 12),
          title: String(s.title ?? s.name ?? '未命名曲目').trim() || '未命名曲目',
          artist: String(s.artist ?? artistsArr ?? '未知歌手').trim() || '未知歌手',
          album: String((s.album as Record<string, unknown> | undefined)?.name ?? s.album ?? '').trim(),
          duration_sec: Math.round((Number(s.duration ?? s.dt ?? 0) || 0) / (Number(s.duration ?? 0) > 10000 ? 1000 : 1)),
          stream_url: directUrl || `/api/leisure/music/stream/${encodeURIComponent(id)}`,
          provider: 'custom_api' as const,
          is_live: false,
        };
      })
      .filter((x): x is RemoteMusicTrack => x !== null);
    return { provider: 'custom_api', items };
  }

  // 零配置免费公网电台（radio-browser.info）
  const rbParams = new URLSearchParams({
    limit: String(limit),
    hidebroken: 'true',
    order: 'clickcount',
    reverse: 'true',
  });
  if (q) {
    rbParams.set('name', q);
  } else {
    rbParams.set('tag', 'music');
  }
  const res = await fetchImpl(
    `https://de1.api.radio-browser.info/json/stations/search?${rbParams.toString()}`,
    {
      headers: { 'User-Agent': 'LifeOS/2.4' },
      signal: AbortSignal.timeout(timeoutMs),
    },
  );
  if (!res.ok) throw new Error(`radio_browser_http_${res.status}`);
  const stations = (await res.json()) as Array<Record<string, unknown>>;
  const items: RemoteMusicTrack[] = (Array.isArray(stations) ? stations : [])
    .map<RemoteMusicTrack | null>((s) => {
      const url = String(s.url_resolved ?? s.url ?? '').trim();
      if (!url.startsWith('http://') && !url.startsWith('https://')) return null;
      const id = String(s.stationuuid ?? '').trim() || createHash('sha1').update(url).digest('hex').slice(0, 12);
      const country = String(s.country ?? '').trim();
      const tags = String(s.tags ?? '').split(',').map((t) => t.trim()).filter(Boolean).slice(0, 2).join(' · ');
      const coverUrl = String(s.favicon ?? '').trim();
      return {
        id,
        title: String(s.name ?? '公网电台').trim() || '公网电台',
        artist: tags || country || '在线电台',
        album: country,
        duration_sec: 0,
        stream_url: url,
        ...(coverUrl ? { cover_url: coverUrl } : {}),
        provider: 'radio_browser' as const,
        is_live: true,
      };
    })
    .filter((x): x is RemoteMusicTrack => x !== null);
  return { provider: 'radio_browser', items };
}

export async function resolveCustomApiStreamUrl(
  trackId: string,
  fetchImpl: FetchLike = fetch,
): Promise<string | null> {
  const base = stripTrailingSlash(trimEnv(env.MUSIC_API_URL));
  if (!base) return null;
  const token = trimEnv(env.MUSIC_API_TOKEN);
  const headers: Record<string, string> = { Accept: 'application/json' };
  if (token) headers['Authorization'] = `Bearer ${token}`;
  const res = await fetchImpl(`${base}/url?id=${encodeURIComponent(trackId)}`, {
    headers,
    signal: AbortSignal.timeout(env.LEISURE_SOURCE_TIMEOUT_MS),
  });
  if (!res.ok) return null;
  const json = (await res.json()) as Record<string, unknown>;
  const direct =
    String(json.url ?? '').trim() ||
    String(((json.data as Array<Record<string, unknown>> | undefined)?.[0]?.url) ?? '').trim() ||
    String((json.data as Record<string, unknown> | undefined)?.url ?? '').trim();
  return direct.startsWith('http://') || direct.startsWith('https://') ? direct : null;
}

// ---------------------------------------------------------------------------
// 阅读外部源（OPDS 1.2 + Gutendex 公版免费书库）
// ---------------------------------------------------------------------------

function decodeXmlEntities(s: string): string {
  return s
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(Number(n)))
    .trim();
}

function extractTagText(block: string, tag: string): string {
  const m = block.match(new RegExp(`<${tag}[^>]*>([\\s\\S]*?)</${tag}>`, 'i'));
  if (!m) return '';
  return decodeXmlEntities((m[1] ?? '').replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1').replace(/<[^>]+>/g, ' '));
}

export function parseOpdsFeed(xml: string, baseUrl: string): RemoteBookItem[] {
  const entries = xml.match(/<entry\b[\s\S]*?<\/entry>/gi) ?? [];
  const out: RemoteBookItem[] = [];
  for (const entry of entries) {
    const title = extractTagText(entry, 'title');
    if (!title) continue;
    const id = extractTagText(entry, 'id') || createHash('sha1').update(title).digest('hex').slice(0, 12);
    const authorBlock = entry.match(/<author\b[\s\S]*?<\/author>/i)?.[0] ?? '';
    const author = extractTagText(authorBlock, 'name') || '未知作者';
    const summary = (extractTagText(entry, 'summary') || extractTagText(entry, 'content')).slice(0, 160);

    const linkTags = entry.match(/<link\b[^>]*\/?>/gi) ?? [];
    let bestUrl = '';
    let bestFormat: 'txt' | 'html' | 'other' = 'other';
    for (const tag of linkTags) {
      const href = tag.match(/href=["']([^"']+)["']/i)?.[1] ?? '';
      const type = (tag.match(/type=["']([^"']+)["']/i)?.[1] ?? '').toLowerCase();
      const rel = (tag.match(/rel=["']([^"']+)["']/i)?.[1] ?? '').toLowerCase();
      if (!href) continue;
      let resolved = href;
      try {
        resolved = new URL(decodeXmlEntities(href), baseUrl).toString();
      } catch {
        continue;
      }
      if (type.includes('text/plain')) {
        bestUrl = resolved;
        bestFormat = 'txt';
        break;
      }
      if (!bestUrl && (type.includes('text/html') || rel.includes('acquisition'))) {
        bestUrl = resolved;
        bestFormat = type.includes('text/html') ? 'html' : 'other';
      }
    }
    if (!bestUrl) continue;
    out.push({
      id,
      title,
      author,
      summary,
      text_url: bestUrl,
      format: bestFormat,
      provider: 'opds',
    });
  }
  return out;
}

export async function searchBooks(
  query: string,
  opts?: { limit?: number; fetchImpl?: FetchLike },
): Promise<{ provider: string; items: RemoteBookItem[] }> {
  const q = query.trim();
  const limit = Math.min(Math.max(opts?.limit ?? 20, 1), 40);
  const fetchImpl = opts?.fetchImpl ?? fetch;
  const timeoutMs = env.LEISURE_SOURCE_TIMEOUT_MS;
  const opdsBase = trimEnv(env.READER_OPDS_URL);

  if (opdsBase) {
    let target = opdsBase;
    if (q) {
      if (target.includes('{searchTerms}')) {
        target = target.replace('{searchTerms}', encodeURIComponent(q));
      } else {
        const sep = target.includes('?') ? '&' : '?';
        target = `${target}${sep}q=${encodeURIComponent(q)}`;
      }
    } else {
      target = target.replace('{searchTerms}', '');
    }
    const headers: Record<string, string> = { Accept: 'application/atom+xml, application/xml, text/xml' };
    const user = trimEnv(env.READER_OPDS_USER);
    const pass = trimEnv(env.READER_OPDS_PASS);
    if (user || pass) {
      headers['Authorization'] = `Basic ${Buffer.from(`${user}:${pass}`).toString('base64')}`;
    }
    const res = await fetchImpl(target, { headers, signal: AbortSignal.timeout(timeoutMs) });
    if (!res.ok) throw new Error(`opds_http_${res.status}`);
    const xml = await res.text();
    return { provider: 'opds', items: parseOpdsFeed(xml, target).slice(0, limit) };
  }

  // 零配置公版免费书库（Project Gutenberg / Gutendex）
  const gParams = new URLSearchParams();
  if (q) gParams.set('search', q);
  else gParams.set('languages', 'zh');
  const res = await fetchImpl(`https://gutendex.com/books/?${gParams.toString()}`, {
    headers: { Accept: 'application/json' },
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) throw new Error(`gutendex_http_${res.status}`);
  const json = (await res.json()) as { results?: Array<Record<string, unknown>> };
  const results = Array.isArray(json.results) ? json.results : [];
  const items: RemoteBookItem[] = [];
  for (const b of results) {
    const formats = (b.formats ?? {}) as Record<string, string>;
    const txtUrl =
      formats['text/plain; charset=utf-8'] ||
      formats['text/plain; charset=us-ascii'] ||
      formats['text/plain'] ||
      '';
    if (!txtUrl || (!txtUrl.startsWith('http://') && !txtUrl.startsWith('https://'))) continue;
    const authors = Array.isArray(b.authors)
      ? (b.authors as Array<Record<string, unknown>>)
          .map((a) => String(a.name ?? '').trim())
          .filter(Boolean)
          .join(' / ')
      : '';
    const subjects = Array.isArray(b.subjects)
      ? (b.subjects as string[]).slice(0, 2).join(' · ')
      : '';
    items.push({
      id: `gutenberg-${b.id}`,
      title: String(b.title ?? '未命名书籍').trim() || '未命名书籍',
      author: authors || '公版作者',
      summary: subjects,
      text_url: txtUrl,
      format: 'txt',
      provider: 'gutendex',
    });
    if (items.length >= limit) break;
  }
  return { provider: 'gutendex', items };
}

export function htmlToPlainText(html: string): string {
  return decodeXmlEntities(
    html
      .replace(/<script\b[\s\S]*?<\/script>/gi, '')
      .replace(/<style\b[\s\S]*?<\/style>/gi, '')
      .replace(/<\/?(?:p|div|br|h[1-6]|li|section|article|blockquote)[^>]*>/gi, '\n')
      .replace(/<[^>]+>/g, ''),
  )
    .replace(/\r\n?/g, '\n')
    .replace(/[ \t]+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

export function isAllowedRemoteBookUrl(rawUrl: string): boolean {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return false;
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return false;
  const host = parsed.hostname.toLowerCase();
  // 允许用户显式配置的 OPDS 自建书库域名/内网 IP
  const opdsBase = trimEnv(env.READER_OPDS_URL);
  if (opdsBase) {
    try {
      if (new URL(opdsBase).hostname.toLowerCase() === host) return true;
    } catch {
      // ignore
    }
  }
  // 否则禁止内网/回环/元数据地址（SSRF 防护）
  if (
    host === 'localhost' ||
    host === '::1' ||
    host.endsWith('.local') ||
    /^127\./.test(host) ||
    /^10\./.test(host) ||
    /^192\.168\./.test(host) ||
    /^169\.254\./.test(host) ||
    /^172\.(1[6-9]|2\d|3[0-1])\./.test(host)
  ) {
    return false;
  }
  return true;
}

export async function fetchBookText(
  rawUrl: string,
  opts?: { fetchImpl?: FetchLike },
): Promise<{ content: string; bytes: number; content_type: string }> {
  if (!isAllowedRemoteBookUrl(rawUrl)) {
    throw new Error('disallowed_book_url');
  }
  const fetchImpl = opts?.fetchImpl ?? fetch;
  const headers: Record<string, string> = { 'User-Agent': 'LifeOS/2.4' };
  const opdsBase = trimEnv(env.READER_OPDS_URL);
  if (opdsBase) {
    try {
      if (new URL(opdsBase).hostname === new URL(rawUrl).hostname) {
        const user = trimEnv(env.READER_OPDS_USER);
        const pass = trimEnv(env.READER_OPDS_PASS);
        if (user || pass) {
          headers['Authorization'] = `Basic ${Buffer.from(`${user}:${pass}`).toString('base64')}`;
        }
      }
    } catch {
      // ignore
    }
  }
  const res = await fetchImpl(rawUrl, {
    headers,
    redirect: 'follow',
    signal: AbortSignal.timeout(Math.max(env.LEISURE_SOURCE_TIMEOUT_MS, 15000)),
  });
  if (!res.ok) throw new Error(`book_fetch_http_${res.status}`);
  const ct = (res.headers.get('content-type') ?? 'text/plain').toLowerCase();
  const rawBuf = Buffer.from(await res.arrayBuffer());
  if (rawBuf.byteLength > MAX_BOOK_TEXT_BYTES) {
    throw new Error('book_too_large');
  }
  const text = rawBuf.toString('utf8');
  const content = ct.includes('html') ? htmlToPlainText(text) : text.replace(/\r\n?/g, '\n');
  return { content, bytes: Buffer.byteLength(content, 'utf8'), content_type: ct };
}
