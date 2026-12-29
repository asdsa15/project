/**
 * 多平台歌单链接解析器（纯函数解析 + 可注入 fetch 的网络解析 + SSRF 防护）。
 * 支持：网易云音乐、QQ 音乐、酷狗音乐、酷我音乐、哔哩哔哩。
 */
import { env } from '../config.js';
import { getKugouSession, type KugouSessionRow } from './kugou.js';

export interface ExtractedTrack {
  title: string;
  artist: string;
  durationMs?: number;
  hash?: string;
}

export type MusicPlatform = 'kugou' | 'netease' | 'qq' | 'kuwo' | 'bilibili' | 'unknown';

export interface ResolvedPlaylist {
  platform: MusicPlatform;
  playlistName?: string;
  tracks: ExtractedTrack[];
}

const MAX_PARSED_TRACKS = 1000;
const BROWSER_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

const PLATFORM_LABELS: Record<MusicPlatform, string> = {
  kugou: '酷狗音乐',
  netease: '网易云音乐',
  qq: 'QQ音乐',
  kuwo: '酷我音乐',
  bilibili: '哔哩哔哩',
  unknown: '未知平台',
};

/** 允许访问的音乐平台域名及其短链域名（后缀匹配，含其子域名） */
const ALLOWED_HOST_SUFFIXES = [
  'music.163.com',
  '163cn.tv',
  'y.qq.com',
  'qqmusic.qq.com',
  'kugou.com',
  'kuwo.cn',
  'bilibili.com',
  'b23.tv',
];

function asObj(v: unknown): Record<string, unknown> {
  return v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

function asArr(v: unknown): unknown[] {
  return Array.isArray(v) ? v : [];
}

function firstStr(...vals: unknown[]): string {
  for (const v of vals) {
    if (typeof v === 'string' && v.trim()) return v.trim();
    if (typeof v === 'number' && Number.isFinite(v)) return String(v);
  }
  return '';
}

function decodeHtmlEntities(s: string): string {
  return s
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&')
    .trim();
}

function hostMatches(hostname: string, suffixes: readonly string[]): boolean {
  const h = hostname.toLowerCase().replace(/\.$/, '');
  return suffixes.some((d) => h === d || h.endsWith(`.${d}`));
}

/** 从分享文案中提取 http(s) 链接，去掉尾部中文标点，保持顺序并去重。 */
export function extractUrls(text: string): string[] {
  if (!text) return [];
  // URL 字符限定为可见 ASCII 及百分号编码，遇到中文字符/中文标点即视为链接结束
  const matches = text.match(/https?:\/\/[^\s<>"'`\u3000-\u303F\u4E00-\u9FFF\uFF00-\uFFEF]+/gi) ?? [];
  const out: string[] = [];
  const seen = new Set<string>();
  for (const raw of matches) {
    const cleaned = raw.replace(/[，。；、！？）)】》\]"“”‘’]+$/g, '').trim();
    if (!cleaned || seen.has(cleaned)) continue;
    seen.add(cleaned);
    out.push(cleaned);
  }
  return out;
}

/** 识别链接所属音乐平台（按域名后缀匹配，大小写不敏感）。 */
export function detectPlaylistPlatform(url: string): MusicPlatform {
  let hostname = '';
  try {
    hostname = new URL(url).hostname.toLowerCase();
  } catch {
    return 'unknown';
  }
  if (!hostname) return 'unknown';
  if (hostMatches(hostname, ['music.163.com', '163cn.tv'])) return 'netease';
  if (hostMatches(hostname, ['y.qq.com', 'c.y.qq.com', 'qqmusic.qq.com', 'i.y.qq.com'])) return 'qq';
  if (hostMatches(hostname, ['kugou.com'])) return 'kugou';
  if (hostMatches(hostname, ['kuwo.cn'])) return 'kuwo';
  if (hostMatches(hostname, ['bilibili.com', 'b23.tv'])) return 'bilibili';
  return 'unknown';
}

function artistsFromList(list: unknown): string {
  return asArr(list)
    .map((a) => (typeof a === 'string' ? a.trim() : firstStr(asObj(a).name)))
    .filter(Boolean)
    .join(' / ');
}

/** 网易云歌单 JSON（result.tracks / playlist.tracks / songs），最多解析 1000 首。 */
export function parseNeteasePlaylistJson(json: unknown): { name?: string; tracks: ExtractedTrack[] } {
  const root = asObj(json);
  const result = asObj(root.result);
  const playlist = asObj(root.playlist);
  let list: unknown[] = [];
  if (Array.isArray(playlist.tracks) && playlist.tracks.length > 0) list = playlist.tracks;
  else if (Array.isArray(result.tracks) && result.tracks.length > 0) list = result.tracks;
  else if (Array.isArray(playlist.tracks)) list = playlist.tracks;
  else if (Array.isArray(result.tracks)) list = result.tracks;
  else list = asArr(root.songs);

  const tracks: ExtractedTrack[] = [];
  for (const raw of list) {
    if (tracks.length >= MAX_PARSED_TRACKS) break;
    const item = asObj(raw);
    const title = firstStr(item.name, item.title);
    if (!title) continue;
    const artist = artistsFromList(item.artists) || artistsFromList(item.ar) || firstStr(item.artist);
    const duration = Number(item.duration ?? 0);
    tracks.push({
      title,
      artist,
      ...(Number.isFinite(duration) && duration > 0 ? { durationMs: Math.round(duration) } : {}),
    });
  }
  const name = firstStr(playlist.name, result.name);
  return { ...(name ? { name } : {}), tracks };
}

/** QQ 音乐歌单 JSON（data.cdlist[0].songlist / data.songlist / songlist）。 */
export function parseQqPlaylistJson(json: unknown): { name?: string; tracks: ExtractedTrack[] } {
  const root = asObj(json);
  const data = asObj(root.data);
  const cdlist = asArr(data.cdlist);
  const cd0 = asObj(cdlist[0]);
  let list: unknown[] = [];
  if (Array.isArray(cd0.songlist)) list = cd0.songlist;
  else if (Array.isArray(data.songlist)) list = data.songlist;
  else if (Array.isArray(root.songlist)) list = root.songlist;

  const tracks: ExtractedTrack[] = [];
  for (const raw of list) {
    if (tracks.length >= MAX_PARSED_TRACKS) break;
    const item = asObj(raw);
    const title = firstStr(item.songname, item.name, item.title);
    if (!title) continue;
    const singerArr = asArr(item.singer);
    const artist =
      artistsFromList(singerArr) ||
      (typeof singerArr[0] === 'string' ? String(singerArr[0]).trim() : '') ||
      firstStr(item.singer, item.artist);
    const interval = Number(item.interval ?? item.duration ?? 0);
    tracks.push({
      title,
      artist,
      ...(Number.isFinite(interval) && interval > 0 ? { durationMs: Math.round(interval * 1000) } : {}),
    });
  }
  const name = firstStr(cd0.dissname, cd0.title, data.dissname, data.title);
  return { ...(name ? { name } : {}), tracks };
}

/** 哔哩哔哩视频/合集 JSON（ugc_season.episodes / music / pages[].part）。 */
export function parseBilibiliViewJson(json: unknown): { name?: string; tracks: ExtractedTrack[] } {
  const root = asObj(json);
  const data = Object.keys(asObj(root.data)).length > 0 ? asObj(root.data) : root;
  const name = firstStr(data.title);
  const ownerName = firstStr(asObj(data.owner).name);
  const tracks: ExtractedTrack[] = [];

  const episodes = asArr(asObj(data.ugc_season).episodes);
  const musicList = asArr(data.music);
  const pages = asArr(data.pages);

  if (episodes.length > 0) {
    for (const raw of episodes) {
      if (tracks.length >= MAX_PARSED_TRACKS) break;
      const ep = asObj(raw);
      const arc = asObj(ep.arc);
      const title = firstStr(ep.title, arc.title);
      if (!title) continue;
      const artist = firstStr(asObj(arc.owner).name, ownerName);
      const durSec = Number(arc.duration ?? ep.duration ?? 0);
      tracks.push({
        title,
        artist,
        ...(Number.isFinite(durSec) && durSec > 0 ? { durationMs: Math.round(durSec * 1000) } : {}),
      });
    }
  } else if (musicList.length > 0) {
    for (const raw of musicList) {
      if (tracks.length >= MAX_PARSED_TRACKS) break;
      const m = asObj(raw);
      const title = firstStr(m.title, m.name);
      if (!title) continue;
      const artist = firstStr(m.artist, m.author, asObj(m.owner).name);
      const durSec = Number(m.duration ?? 0);
      tracks.push({
        title,
        artist,
        ...(Number.isFinite(durSec) && durSec > 0 ? { durationMs: Math.round(durSec * 1000) } : {}),
      });
    }
  } else {
    for (const raw of pages) {
      if (tracks.length >= MAX_PARSED_TRACKS) break;
      const p = asObj(raw);
      const title = firstStr(p.part) || name;
      if (!title) continue;
      const durSec = Number(p.duration ?? 0);
      tracks.push({
        title,
        artist: ownerName,
        ...(Number.isFinite(durSec) && durSec > 0 ? { durationMs: Math.round(durSec * 1000) } : {}),
      });
    }
  }

  return { ...(name ? { name } : {}), tracks };
}

/** 酷狗歌单曲目 JSON（data.songs / data.info / songs / list），保留 hash 便于直接匹配。 */
export function parseKugouPlaylistTracks(json: unknown): { name?: string; tracks: ExtractedTrack[] } {
  const root = asObj(json);
  const data = asObj(root.data);
  let list: unknown[] = [];
  if (Array.isArray(data.songs)) list = data.songs;
  else if (Array.isArray(data.info)) list = data.info;
  else if (Array.isArray(root.songs)) list = root.songs;
  else if (Array.isArray(root.list)) list = root.list;
  else if (Array.isArray(data.list)) list = data.list;

  const tracks: ExtractedTrack[] = [];
  for (const raw of list) {
    if (tracks.length >= MAX_PARSED_TRACKS) break;
    const item = asObj(raw);
    const hash = firstStr(item.hash, item.Hash, item.FileHash);
    let title = firstStr(item.songname, item.SongName);
    let artist = firstStr(item.singername, item.SingerName);
    const filename = firstStr(item.filename, item.FileName);
    const nameField = firstStr(item.name, item.Name);
    const rawFallback = filename || nameField;

    if ((!title || !artist) && rawFallback.includes(' - ')) {
      const parts = rawFallback.split(' - ');
      const left = (parts[0] ?? '').trim();
      const right = parts.slice(1).join(' - ').trim();
      if (!artist && left) artist = left;
      if (!title && right) title = right;
    }
    if (!title) title = rawFallback.replace(/\.(mp3|flac|wav|m4a|ogg)$/i, '').trim();
    if (!title) continue;

    const rawDur = Number(item.timelen ?? item.duration ?? item.Duration ?? 0) || 0;
    const durationMs = rawDur > 0 ? Math.round(rawDur > 10000 ? rawDur : rawDur * 1000) : undefined;
    tracks.push({
      title,
      artist,
      ...(durationMs ? { durationMs } : {}),
      ...(hash ? { hash } : {}),
    });
  }

  const infoObj = asObj(root.info);
  const dataInfoObj = asObj(data.info);
  const name = firstStr(
    data.name,
    data.listname,
    root.listname,
    infoObj.name,
    infoObj.listname,
    dataInfoObj.name,
    dataInfoObj.listname,
  );
  return { ...(name ? { name } : {}), tracks };
}

/** 酷我歌单 JSON（musicList / list）。 */
export function parseKuwoPlaylistJson(json: unknown): { name?: string; tracks: ExtractedTrack[] } {
  const root = asObj(json);
  const data = asObj(root.data);
  let list: unknown[] = [];
  if (Array.isArray(data.musicList)) list = data.musicList;
  else if (Array.isArray(root.musicList)) list = root.musicList;
  else if (Array.isArray(data.list)) list = data.list;
  else if (Array.isArray(root.list)) list = root.list;

  const tracks: ExtractedTrack[] = [];
  for (const raw of list) {
    if (tracks.length >= MAX_PARSED_TRACKS) break;
    const item = asObj(raw);
    const title = decodeHtmlEntities(firstStr(item.name, item.songname, item.title));
    if (!title) continue;
    const rawArtist = typeof item.artist === 'string' ? item.artist : firstStr(asObj(item.artist).name);
    const artist = decodeHtmlEntities(firstStr(rawArtist, item.singer, item.singername));
    const durSec = Number(item.duration ?? 0);
    tracks.push({
      title,
      artist,
      ...(Number.isFinite(durSec) && durSec > 0 ? { durationMs: Math.round(durSec * 1000) } : {}),
    });
  }
  const name = firstStr(data.title, data.name, root.title, root.name);
  return { ...(name ? { name } : {}), tracks };
}

function isPrivateOrLoopbackHost(rawHost: string): boolean {
  const h = rawHost.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.$/, '');
  if (!h) return true;
  if (h === 'localhost' || h.endsWith('.localhost') || h.endsWith('.local') || h.endsWith('.internal')) return true;
  if (h.includes(':')) {
    if (h === '::1' || h === '::' || h.startsWith('fc') || h.startsWith('fd') || h.startsWith('fe80:')) return true;
    return false;
  }
  if (/^\d+(\.\d+){0,3}$/.test(h)) {
    const parts = h.split('.').map((p) => Number(p));
    if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return true;
    const a = parts[0]!;
    const b = parts[1]!;
    if (a === 0 || a === 10 || a === 127) return true;
    if (a === 169 && b === 254) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 100 && b >= 64 && b <= 127) return true;
  }
  return false;
}

/** SSRF 防护：只允许 http(s) + 公开的音乐平台白名单域名，拒绝内网/环回地址。 */
export function assertAllowedMusicUrl(rawUrl: string): URL {
  let u: URL;
  try {
    u = new URL(rawUrl);
  } catch {
    throw new Error(`无效的链接地址：${rawUrl.slice(0, 80)}`);
  }
  if (u.protocol !== 'http:' && u.protocol !== 'https:') {
    throw new Error(`不支持的链接协议：${u.protocol}`);
  }
  if (u.username || u.password) {
    throw new Error('链接中不允许包含用户名或密码');
  }
  if (isPrivateOrLoopbackHost(u.hostname)) {
    throw new Error(`不允许访问内网或本机地址：${u.hostname}`);
  }
  if (!hostMatches(u.hostname, ALLOWED_HOST_SUFFIXES)) {
    throw new Error(`链接域名不在支持的音乐平台白名单内：${u.hostname}`);
  }
  return u;
}

function headerValue(res: Response, name: string): string | null {
  const h = res.headers as unknown;
  if (h && typeof (h as { get?: unknown }).get === 'function') {
    return (h as { get: (k: string) => string | null }).get(name);
  }
  if (h && typeof h === 'object') {
    const rec = h as Record<string, unknown>;
    const v = rec[name.toLowerCase()] ?? rec[name];
    return typeof v === 'string' ? v : null;
  }
  return null;
}

interface FetchedResource {
  finalUrl: string;
  status: number;
  text: string;
  contentType: string;
}

async function fetchWithSafeRedirects(
  startUrl: string,
  opts: { fetchImpl: typeof fetch; referer: string; timeoutMs?: number; maxRedirects?: number },
): Promise<FetchedResource> {
  const fetchImpl = opts.fetchImpl;
  const maxRedirects = opts.maxRedirects ?? 4;
  const timeoutMs = opts.timeoutMs ?? 10_000;
  let current = startUrl;

  for (let hop = 0; hop <= maxRedirects; hop++) {
    assertAllowedMusicUrl(current);
    const res = await fetchImpl(current, {
      method: 'GET',
      redirect: 'manual',
      headers: {
        'User-Agent': BROWSER_UA,
        Accept: 'application/json, text/plain, text/html, */*',
        Referer: opts.referer,
      },
      signal: AbortSignal.timeout(timeoutMs),
    });
    if ([301, 302, 303, 307, 308].includes(res.status)) {
      if (hop >= maxRedirects) throw new Error('链接重定向次数过多（超过 4 次）');
      const location = headerValue(res, 'location');
      if (!location) throw new Error(`重定向响应（HTTP ${res.status}）缺少 Location 头`);
      const next = new URL(location, current).toString();
      assertAllowedMusicUrl(next);
      current = next;
      continue;
    }
    const text = await res.text();
    return {
      finalUrl: current,
      status: res.status,
      text: text.length > 8 * 1024 * 1024 ? text.slice(0, 8 * 1024 * 1024) : text,
      contentType: headerValue(res, 'content-type') ?? '',
    };
  }
  throw new Error('链接重定向失败');
}

function parseJsonText(text: string, label: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    throw new Error(`${label}接口返回非 JSON 内容`);
  }
}

/** 兼容 KuGouMusicApi 的请求约定（Cookie 透传 session token/userid/dfid），供歌单解析与榜单复用。 */
export async function kugouApiFetch(
  path: string,
  opts?: { session?: KugouSessionRow | null; fetchImpl?: typeof fetch; timeoutMs?: number },
): Promise<Record<string, unknown>> {
  const root = (env.KUGOU_API_URL ?? process.env['KUGOU_API_URL'] ?? '').trim().replace(/\/+$/, '');
  if (!root) throw new Error('服务端未配置酷狗服务地址（KUGOU_API_URL）');
  const session = opts?.session ?? null;
  const headers: Record<string, string> = { Accept: 'application/json' };
  if (session && session.token) {
    const parts = [`token=${session.token}`];
    if (session.userid) parts.push(`userid=${session.userid}`);
    if (session.dfid) parts.push(`dfid=${session.dfid}`);
    headers['Cookie'] = parts.join('; ');
  }
  const fetchImpl = opts?.fetchImpl ?? fetch;
  const url = `${root}${path.startsWith('/') ? path : `/${path}`}`;
  const res = await fetchImpl(url, {
    headers,
    signal: AbortSignal.timeout(opts?.timeoutMs ?? 10_000),
  });
  const text = await res.text();
  let json: Record<string, unknown>;
  try {
    json = asObj(JSON.parse(text));
  } catch {
    throw new Error(`酷狗服务返回非 JSON（HTTP ${res.status}）`);
  }
  if (!res.ok) throw new Error(`酷狗服务 HTTP ${res.status}`);
  return json;
}

function getParam(u: URL, key: string): string | null {
  const direct = u.searchParams.get(key);
  if (direct !== null) return direct;
  const qIdx = u.hash.indexOf('?');
  if (qIdx >= 0) {
    const params = new URLSearchParams(u.hash.slice(qIdx + 1));
    return params.get(key);
  }
  return null;
}

function extractKugouPlaylistId(u: URL): string | null {
  const fromQuery = getParam(u, 'id') || getParam(u, 'global_collection_id') || getParam(u, 'listid');
  if (fromQuery && fromQuery.trim()) return fromQuery.trim();
  const mSonglist = u.pathname.match(/songlist\/([^/?#]+)/i);
  if (mSonglist?.[1]) return mSonglist[1].replace(/\.html?$/i, '');
  const mPlaylist = u.pathname.match(/playlist[^/]*\/([^/?#]+)/i);
  if (mPlaylist?.[1]) return mPlaylist[1].replace(/\.html?$/i, '');
  if (/special|playlist|songlist/i.test(u.pathname)) {
    const nums = u.pathname.match(/\d{3,}/g);
    if (nums && nums.length > 0) return nums[nums.length - 1]!;
  }
  return null;
}

function extractBilibiliBvid(text: string): string | null {
  const m = text.match(/BV[a-zA-Z0-9]{8,14}/);
  return m ? m[0] : null;
}

function extractHtmlSongLinks(html: string): ExtractedTrack[] {
  const out: ExtractedTrack[] = [];
  const re = /<a[^>]+href=["'][^"']*\/song\?id=(\d+)[^"']*["'][^>]*>([\s\S]*?)<\/a>/gi;
  let m: RegExpExecArray | null;
  while ((m = re.exec(html)) !== null && out.length < MAX_PARSED_TRACKS) {
    const title = decodeHtmlEntities((m[2] ?? '').replace(/<[^>]+>/g, '').trim());
    if (title) out.push({ title, artist: '' });
  }
  return out;
}

/** 解析指定音乐平台链接，返回歌单/单曲提取结果；失败抛出带平台名的中文错误。 */
export async function resolvePlaylistFromUrl(
  url: string,
  deps?: { fetchImpl?: typeof fetch; memberId?: string },
): Promise<ResolvedPlaylist> {
  const fetchImpl = deps?.fetchImpl ?? fetch;
  const platform = detectPlaylistPlatform(url);
  const label = PLATFORM_LABELS[platform];

  const run = async (): Promise<ResolvedPlaylist> => {
    // 先做入口 URL 的 SSRF 校验（含内网 IP 拦截）
    assertAllowedMusicUrl(url);

    if (platform === 'netease') {
      const referer = 'https://music.163.com/';
      let target = new URL(url);
      let landingHtml = '';
      // 短链 / 分享页先跟随跳转拿到真实地址
      if (target.hostname.endsWith('163cn.tv') || target.pathname.startsWith('/s/')) {
        const r = await fetchWithSafeRedirects(url, { fetchImpl, referer });
        if (r.status >= 400) throw new Error(`HTTP ${r.status}`);
        target = new URL(r.finalUrl);
        landingHtml = r.text;
      }

      const plMatch = target.pathname.match(/\/playlist\/(\d+)/) || target.hash.match(/\/playlist\?[^#]*id=(\d+)/);
      const queryId = getParam(target, 'id');
      const isSongUrl = /\/song(?:\/|$)/.test(target.pathname) || target.hash.includes('/song');
      const playlistId = plMatch?.[1] ?? (target.pathname.includes('playlist') || target.hash.includes('playlist') ? queryId : null) ?? (!isSongUrl ? queryId : null);

      if (playlistId && !isSongUrl) {
        const api = await fetchWithSafeRedirects(`https://music.163.com/api/playlist/detail?id=${encodeURIComponent(playlistId)}`, { fetchImpl, referer });
        if (api.status >= 400) throw new Error(`HTTP ${api.status}`);
        const parsed = parseNeteasePlaylistJson(parseJsonText(api.text, '网易云'));
        if (parsed.tracks.length > 0) return { platform, ...(parsed.name ? { playlistName: parsed.name } : {}), tracks: parsed.tracks };
      }

      const songId = isSongUrl ? (queryId ?? target.pathname.match(/\/song\/(\d+)/)?.[1] ?? plMatch?.[1] ?? playlistId) : null;
      if (songId) {
        const api = await fetchWithSafeRedirects(
          `https://music.163.com/api/song/detail/?id=${encodeURIComponent(songId)}&ids=[${encodeURIComponent(songId)}]`,
          { fetchImpl, referer },
        );
        if (api.status >= 400) throw new Error(`HTTP ${api.status}`);
        const parsed = parseNeteasePlaylistJson(parseJsonText(api.text, '网易云'));
        if (parsed.tracks.length > 0) return { platform, tracks: parsed.tracks };
      }

      if (landingHtml) {
        const htmlTracks = extractHtmlSongLinks(landingHtml);
        if (htmlTracks.length > 0) return { platform, tracks: htmlTracks };
      }
      throw new Error('未从网易云链接中识别到有效歌单或单曲');
    }

    if (platform === 'qq') {
      const referer = 'https://y.qq.com/';
      let target = new URL(url);
      const pickId = (u: URL): string | null => {
        const q = getParam(u, 'id') || getParam(u, 'disstid');
        if (q && q.trim()) return q.trim();
        const m = u.pathname.match(/playlist\/([^/?#]+)/i);
        return m?.[1] ? m[1].replace(/\.html?$/i, '') : null;
      };
      let id = pickId(target);
      if (!id) {
        const r = await fetchWithSafeRedirects(url, { fetchImpl, referer });
        target = new URL(r.finalUrl);
        id = pickId(target) || r.text.match(/(?:disstid|playlistId|tid)["']?\s*[:=]\s*["']?(\d{3,})/)?.[1] || null;
      }
      if (!id) throw new Error('未能识别 QQ 音乐歌单 ID（disstid）');
      const api = await fetchWithSafeRedirects(
        `https://c.y.qq.com/v8/fcg-bin/fcg_v8_playlist_cp.fcg?id=${encodeURIComponent(id)}&format=json`,
        { fetchImpl, referer },
      );
      if (api.status >= 400) throw new Error(`HTTP ${api.status}`);
      const parsed = parseQqPlaylistJson(parseJsonText(api.text, 'QQ音乐'));
      if (parsed.tracks.length === 0) throw new Error('QQ 音乐歌单返回 0 首歌曲（可能为私密歌单）');
      return { platform, ...(parsed.name ? { playlistName: parsed.name } : {}), tracks: parsed.tracks };
    }

    if (platform === 'kugou') {
      // 跟随跳转解析 t1.kugou.com 等短链，拿到最终 URL
      const r = await fetchWithSafeRedirects(url, { fetchImpl, referer: 'https://www.kugou.com/' });
      const finalUrl = r.finalUrl;
      const uFinal = new URL(finalUrl);
      let id = extractKugouPlaylistId(uFinal);
      if (!id && detectPlaylistPlatform(finalUrl) !== 'kugou') {
        // 跳转后若离开酷狗域名（异常跳转），assertAllowedMusicUrl 已拦截非白名单
        throw new Error('酷狗短链跳转到了非酷狗页面');
      }
      if (!id) {
        id =
          r.text.match(/songlist\/(\d+)/)?.[1] ||
          r.text.match(/global_collection_id["']?\s*[:=]\s*["']?([A-Za-z0-9]+)/)?.[1] ||
          r.text.match(/listid["']?\s*[:=]\s*["']?(\d+)/)?.[1] ||
          null;
      }
      if (!id) throw new Error('未能从酷狗链接识别歌单 ID');

      let session: KugouSessionRow | null = null;
      if (deps?.memberId) {
        try {
          session = getKugouSession(deps.memberId);
        } catch {
          session = null;
        }
      }
      const apiPath = `/playlist/track/all?id=${encodeURIComponent(id)}&page=1&pagesize=300`;
      let json: Record<string, unknown>;
      try {
        json = await kugouApiFetch(apiPath, { session, fetchImpl });
      } catch (firstErr) {
        if (session) {
          // 会话过期时退回公共无会话重试
          json = await kugouApiFetch(apiPath, { session: null, fetchImpl });
        } else {
          throw firstErr;
        }
      }
      let parsed = parseKugouPlaylistTracks(json);
      if (parsed.tracks.length === 0) {
        try {
          const alt = await kugouApiFetch(
            `/playlist/track/all?global_collection_id=${encodeURIComponent(id)}&page=1&pagesize=300`,
            { session, fetchImpl },
          );
          const altParsed = parseKugouPlaylistTracks(alt);
          if (altParsed.tracks.length > 0) parsed = altParsed;
        } catch {
          /* 忽略备用查询失败 */
        }
      }
      if (parsed.tracks.length === 0) throw new Error('酷狗歌单返回 0 首歌曲');
      return { platform, ...(parsed.name ? { playlistName: parsed.name } : {}), tracks: parsed.tracks };
    }

    if (platform === 'kuwo') {
      const referer = 'https://www.kuwo.cn/';
      let target = new URL(url);
      const pickId = (u: URL): string | null =>
        getParam(u, 'id') || u.pathname.match(/playlist(?:_detail)?\/(\d+)/i)?.[1] || u.pathname.match(/(\d{4,})/)?.[1] || null;
      let id = pickId(target);
      if (!id) {
        const r = await fetchWithSafeRedirects(url, { fetchImpl, referer });
        target = new URL(r.finalUrl);
        id = pickId(target);
      }
      if (!id) throw new Error('未能识别酷我歌单 ID');
      const api = await fetchWithSafeRedirects(
        `https://m.kuwo.cn/newh5app/api/mobile/v1/musicList/playlistInfo?id=${encodeURIComponent(id)}`,
        { fetchImpl, referer },
      );
      if (api.status >= 400) throw new Error(`HTTP ${api.status}`);
      const parsed = parseKuwoPlaylistJson(parseJsonText(api.text, '酷我'));
      if (parsed.tracks.length === 0) throw new Error('酷我歌单返回 0 首歌曲');
      return { platform, ...(parsed.name ? { playlistName: parsed.name } : {}), tracks: parsed.tracks };
    }

    if (platform === 'bilibili') {
      const referer = 'https://www.bilibili.com/';
      let full = url;
      if (new URL(url).hostname.endsWith('b23.tv')) {
        const r = await fetchWithSafeRedirects(url, { fetchImpl, referer });
        full = r.finalUrl;
      }
      const bvid = extractBilibiliBvid(full);
      if (bvid) {
        const api = await fetchWithSafeRedirects(
          `https://api.bilibili.com/x/web-interface/view?bvid=${encodeURIComponent(bvid)}`,
          { fetchImpl, referer },
        );
        if (api.status >= 400) throw new Error(`HTTP ${api.status}`);
        const json = parseJsonText(api.text, '哔哩哔哩');
        const code = Number(asObj(json).code ?? 0);
        if (code !== 0) throw new Error(`哔哩哔哩接口返回 code=${code}`);
        const parsed = parseBilibiliViewJson(json);
        if (parsed.tracks.length === 0) throw new Error('哔哩哔哩视频未解析到分 P 曲目');
        return { platform, ...(parsed.name ? { playlistName: parsed.name } : {}), tracks: parsed.tracks };
      }
      const auMatch = full.match(/\/audio\/au(\d+)/i) || full.match(/[?&]sid=(\d+)/);
      if (auMatch?.[1]) {
        const sid = auMatch[1];
        const api = await fetchWithSafeRedirects(
          `https://www.bilibili.com/audio/music-service-c/web/song/info?sid=${encodeURIComponent(sid)}`,
          { fetchImpl, referer },
        );
        if (api.status >= 400) throw new Error(`HTTP ${api.status}`);
        const json = asObj(parseJsonText(api.text, '哔哩哔哩'));
        const data = asObj(json.data);
        const title = firstStr(data.title);
        if (!title) throw new Error('哔哩哔哩音频信息为空');
        return { platform, playlistName: title, tracks: [{ title, artist: firstStr(data.author) }] };
      }
      throw new Error('未能从哔哩哔哩链接识别 BV 号或音频 au ID');
    }

    throw new Error(`暂不支持解析该平台链接（${label}）`);
  };

  try {
    return await run();
  } catch (e) {
    if (platform === 'unknown') {
      const msg = e instanceof Error ? e.message : String(e);
      throw new Error(`链接解析失败（${msg}），请改用文本粘贴歌名列表`);
    }
    const msg = e instanceof Error ? e.message : String(e);
    throw new Error(`${label}歌单解析失败（${msg}），请改用文本粘贴歌名列表`);
  }
}
