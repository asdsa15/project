/**
 * v2.5.3 · 酷狗音乐旁挂服务适配（KuGouMusicApi）：
 * - 按成员 owner_id 隔离登录凭证（kugou_sessions），个人歌单/我喜欢严格仅本人可见；
 * - 可选开启 share_stream_with_family，允许家人借用播放通道/搜索，但不暴露主人歌单与喜欢；
 * - 明确识别 20017 / 20018 等登录失效错误码，绝不静默失败；
 * - 播放优先返回酷狗 CDN 直链（省服务器流量），直连失败由客户端自动降级走服务端代理流。
 */
import { env } from '../config.js';
import { getDb, nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import type { RemoteMusicTrack } from './leisure-sources.js';

export interface KugouSessionRow {
  owner_id: string;
  userid: string;
  token: string;
  dfid: string;
  nickname: string;
  vip_type: number;
  share_stream_with_family: number;
  auth_status: string;
  updated_at: string;
}

export interface KugouStatusView {
  configured: boolean;
  logged_in: boolean;
  auth_expired: boolean;
  nickname: string;
  vip_type: number;
  share_stream_with_family: boolean;
  using_shared_stream: boolean;
  shared_from_nickname: string | null;
}

export interface KugouPlaylistSummary {
  id: string;
  name: string;
  count: number;
  pic: string;
  is_liked: boolean;
}

function baseUrl(): string {
  return (env.KUGOU_API_URL ?? process.env['KUGOU_API_URL'] ?? '').trim().replace(/\/+$/, '');
}

export function isKugouConfigured(): boolean {
  return baseUrl().length > 0;
}

export function getKugouSession(ownerId: string): KugouSessionRow | null {
  try {
    const row = getDb()
      .prepare(`SELECT * FROM kugou_sessions WHERE owner_id = ?`)
      .get(ownerId) as KugouSessionRow | undefined;
    return row ?? null;
  } catch {
    return null;
  }
}

export function findSharedFamilyKugouSession(excludeOwnerId: string): KugouSessionRow | null {
  try {
    const row = getDb()
      .prepare(
        `SELECT * FROM kugou_sessions
          WHERE owner_id != ?
            AND share_stream_with_family = 1
            AND auth_status = 'active'
            AND token != ''
          ORDER BY updated_at DESC
          LIMIT 1`,
      )
      .get(excludeOwnerId) as KugouSessionRow | undefined;
    return row ?? null;
  } catch {
    return null;
  }
}

export function saveKugouSession(params: {
  ownerId: string;
  userid: string;
  token: string;
  dfid?: string;
  nickname?: string;
  vipType?: number;
}): void {
  const existing = getKugouSession(params.ownerId);
  const ts = nowIso();
  getDb()
    .prepare(
      `INSERT INTO kugou_sessions (
         owner_id, userid, token, dfid, nickname, vip_type, share_stream_with_family, auth_status, updated_at
       ) VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?)
       ON CONFLICT(owner_id) DO UPDATE SET
         userid = excluded.userid,
         token = excluded.token,
         dfid = COALESCE(NULLIF(excluded.dfid, ''), kugou_sessions.dfid),
         nickname = COALESCE(NULLIF(excluded.nickname, ''), kugou_sessions.nickname),
         vip_type = excluded.vip_type,
         auth_status = 'active',
         updated_at = excluded.updated_at`,
    )
    .run(
      params.ownerId,
      params.userid,
      params.token,
      params.dfid ?? existing?.dfid ?? '',
      params.nickname ?? existing?.nickname ?? '',
      params.vipType ?? existing?.vip_type ?? 0,
      existing?.share_stream_with_family ?? 0,
      ts,
    );
}

export function markKugouExpired(ownerId: string): void {
  try {
    getDb()
      .prepare(`UPDATE kugou_sessions SET auth_status = 'expired', updated_at = ? WHERE owner_id = ?`)
      .run(nowIso(), ownerId);
  } catch {
    // ignore
  }
}

export function clearKugouSession(ownerId: string): void {
  try {
    getDb().prepare(`DELETE FROM kugou_sessions WHERE owner_id = ?`).run(ownerId);
  } catch {
    // ignore
  }
}

export function setKugouShareStream(ownerId: string, share: boolean): void {
  getDb()
    .prepare(`UPDATE kugou_sessions SET share_stream_with_family = ?, updated_at = ? WHERE owner_id = ?`)
    .run(share ? 1 : 0, nowIso(), ownerId);
}

export function getKugouStatusForMember(memberId: string): KugouStatusView {
  const configured = isKugouConfigured();
  const own = getKugouSession(memberId);
  if (own && own.token) {
    return {
      configured,
      logged_in: own.auth_status === 'active',
      auth_expired: own.auth_status === 'expired',
      nickname: own.nickname || '酷狗用户',
      vip_type: own.vip_type || 0,
      share_stream_with_family: own.share_stream_with_family === 1,
      using_shared_stream: false,
      shared_from_nickname: null,
    };
  }
  const shared = findSharedFamilyKugouSession(memberId);
  return {
    configured,
    logged_in: false,
    auth_expired: false,
    nickname: '',
    vip_type: 0,
    share_stream_with_family: false,
    using_shared_stream: Boolean(shared),
    shared_from_nickname: shared ? shared.nickname || '家人账号' : null,
  };
}

function buildCookieHeader(session: KugouSessionRow | null): string | undefined {
  if (!session || !session.token) return undefined;
  const parts = [`token=${session.token}`];
  if (session.userid) parts.push(`userid=${session.userid}`);
  if (session.dfid) parts.push(`dfid=${session.dfid}`);
  return parts.join('; ');
}

function isAuthExpiredPayload(json: Record<string, unknown>): boolean {
  const errCode = Number(json['error_code'] ?? json['errcode'] ?? 0);
  if (errCode === 20017 || errCode === 20018 || errCode === 20001) return true;
  const msg = String(json['error_msg'] ?? json['errmsg'] ?? json['message'] ?? '');
  return /token.*(失效|过期|invalid|expired)|未登录|请先登录/i.test(msg);
}

async function kugouFetch(
  path: string,
  session: KugouSessionRow | null,
  options?: { timeoutMs?: number },
): Promise<Record<string, unknown>> {
  const root = baseUrl();
  if (!root) {
    throw new HttpError(503, 'kugou_not_configured', '服务端尚未配置酷狗服务地址（KUGOU_API_URL）');
  }
  const headers: Record<string, string> = { Accept: 'application/json' };
  const cookie = buildCookieHeader(session);
  if (cookie) headers['Cookie'] = cookie;

  const url = `${root}${path.startsWith('/') ? path : `/${path}`}`;
  const res = await fetch(url, {
    headers,
    signal: AbortSignal.timeout(options?.timeoutMs ?? Math.max(env.LEISURE_SOURCE_TIMEOUT_MS, 10000)),
  });
  const text = await res.text();
  let json: Record<string, unknown> = {};
  try {
    const parsed = JSON.parse(text);
    if (parsed && typeof parsed === 'object') json = parsed as Record<string, unknown>;
  } catch {
    throw new HttpError(502, 'kugou_invalid_response', `酷狗接口返回非 JSON（HTTP ${res.status}）`);
  }
  if (session && isAuthExpiredPayload(json)) {
    markKugouExpired(session.owner_id);
    throw new HttpError(401, 'kugou_auth_expired', '酷狗登录已过期（20017/20018），请重新扫码登录');
  }
  return json;
}

/** 1. 生成酷狗扫码登录二维码 */
export async function kugouQrCreate(): Promise<{ key: string; qr_url: string; qr_img: string }> {
  const keyRes = await kugouFetch(`/login/qr/key?timestamp=${Date.now()}`, null);
  const keyData = (keyRes['data'] as Record<string, unknown> | undefined) ?? keyRes;
  const key = String(keyData['qrcode'] ?? keyData['key'] ?? '').trim();
  if (!key) {
    throw new HttpError(502, 'kugou_qr_failed', '无法获取酷狗登录二维码 key，请检查 KuGouMusicApi 服务状态');
  }
  const imgRes = await kugouFetch(
    `/login/qr/create?key=${encodeURIComponent(key)}&qrimg=true&timestamp=${Date.now()}`,
    null,
  );
  const imgData = (imgRes['data'] as Record<string, unknown> | undefined) ?? imgRes;
  return {
    key,
    qr_url: String(imgData['url'] ?? '').trim(),
    qr_img: String(imgData['base64'] ?? imgData['qrimg'] ?? '').trim(),
  };
}

/** 2. 轮询酷狗扫码登录状态（status: 0 过期 / 1 待扫码 / 2 待确认 / 4 成功） */
export async function kugouQrCheck(
  key: string,
  ownerId: string,
): Promise<{ status: number; message: string; logged_in: boolean; nickname?: string }> {
  const res = await kugouFetch(
    `/login/qr/check?key=${encodeURIComponent(key)}&timestamp=${Date.now()}`,
    null,
  );
  const data = (res['data'] as Record<string, unknown> | undefined) ?? res;
  const status = Number(data['status'] ?? 0);
  if (status === 4) {
    const token = String(data['token'] ?? '').trim();
    const userid = String(data['userid'] ?? '').trim();
    const nickname = String(data['nickname'] ?? '酷狗用户').trim();
    const vipType = Number(data['vip_type'] ?? data['is_vip'] ?? 0) || 0;
    if (token && userid) {
      saveKugouSession({ ownerId, userid, token, nickname, vipType });
      return { status: 4, message: '酷狗登录成功', logged_in: true, nickname };
    }
  }
  const msgMap: Record<number, string> = {
    0: '二维码已过期，请刷新重试',
    1: '请使用酷狗音乐 App 扫码',
    2: '已扫码，请在手机酷狗上点击确认登录',
  };
  return {
    status,
    message: msgMap[status] ?? '等待扫码确认…',
    logged_in: false,
  };
}

/** 为搜歌/播放选择可用会话：优先本人会话；若本人未登录且家人开启了音源共享，则借用家人播放通道（不暴露家人歌单） */
export function resolveStreamSessionForMember(memberId: string): {
  session: KugouSessionRow | null;
  borrowed: boolean;
} {
  const own = getKugouSession(memberId);
  if (own && own.token && own.auth_status === 'active') {
    return { session: own, borrowed: false };
  }
  const shared = findSharedFamilyKugouSession(memberId);
  if (shared) {
    return { session: shared, borrowed: true };
  }
  return { session: null, borrowed: false };
}

/** 3. 酷狗在线搜歌（支持分页，不再写死 20 首上限） */
export async function kugouSearch(
  query: string,
  memberId: string,
  limit = 30,
  page = 1,
): Promise<{ items: RemoteMusicTrack[]; page: number; page_size: number; total: number; has_more: boolean }> {
  const q = query.trim();
  const pageSize = Math.min(Math.max(Math.round(limit) || 30, 1), 50);
  const safePage = Math.max(Math.round(page) || 1, 1);
  if (!q) return { items: [], page: safePage, page_size: pageSize, total: 0, has_more: false };
  const { session } = resolveStreamSessionForMember(memberId);
  const res = await kugouFetch(
    `/search?keywords=${encodeURIComponent(q)}&page=${safePage}&pagesize=${pageSize}`,
    session,
  );
  const data = (res['data'] as Record<string, unknown> | undefined) ?? res;
  const rawList = (data['lists'] ?? data['info'] ?? []) as Array<Record<string, unknown>>;
  const total = Number(data['total'] ?? 0) || 0;
  if (!Array.isArray(rawList)) {
    return { items: [], page: safePage, page_size: pageSize, total, has_more: false };
  }
  const tracks: RemoteMusicTrack[] = [];
  for (const item of rawList) {
    const hash = String(item['FileHash'] ?? item['SQFileHash'] ?? item['HQFileHash'] ?? item['hash'] ?? '').trim();
    if (!hash) continue;
    const title = String(item['SongName'] ?? item['OriSongName'] ?? item['songname'] ?? '未命名曲目').trim();
    const artist = String(item['SingerName'] ?? item['singername'] ?? '').trim();
    const album = String(item['AlbumName'] ?? item['album_name'] ?? '').trim();
    const durationSec = Number(item['Duration'] ?? item['duration'] ?? 0) || 0;
    tracks.push({
      id: `kugou:${hash}`,
      title,
      artist,
      album,
      duration_sec: durationSec,
      stream_url: `/api/leisure/music/stream/${encodeURIComponent(`kugou:${hash}`)}`,
      provider: 'kugou',
    });
  }
  const hasMore = total > 0 ? safePage * pageSize < total : rawList.length >= pageSize;
  return {
    items: tracks,
    page: safePage,
    page_size: pageSize,
    total,
    has_more: hasMore,
  };
}

/** 4. 换取酷狗单曲直链（客户端直连酷狗 CDN 播放，省服务器流量；失败时客户端自动降级走 proxy_url） */
export async function kugouResolvePlayUrl(
  rawHash: string,
  memberId: string,
): Promise<{ direct_url: string; backup_urls: string[]; proxy_url: string }> {
  const hash = rawHash.replace(/^kugou:/i, '').trim();
  if (!hash) {
    throw new HttpError(400, 'invalid_hash', '缺少酷狗歌曲 hash');
  }
  const { session } = resolveStreamSessionForMember(memberId);
  const res = await kugouFetch(`/song/url?hash=${encodeURIComponent(hash)}`, session);
  const urlField = res['url'];
  const backupField = res['backupUrl'];
  const urls: string[] = [];
  if (Array.isArray(urlField)) {
    for (const u of urlField) {
      if (typeof u === 'string' && /^https?:\/\//i.test(u.trim())) urls.push(u.trim());
    }
  } else if (typeof urlField === 'string' && /^https?:\/\//i.test(urlField.trim())) {
    urls.push(urlField.trim());
  }
  const data = res['data'] as Record<string, unknown> | undefined;
  if (urls.length === 0 && data) {
    const playUrl = String(data['play_url'] ?? data['url'] ?? '').trim();
    if (/^https?:\/\//i.test(playUrl)) urls.push(playUrl);
  }
  if (Array.isArray(backupField)) {
    for (const u of backupField) {
      if (typeof u === 'string' && /^https?:\/\//i.test(u.trim()) && !urls.includes(u.trim())) {
        urls.push(u.trim());
      }
    }
  }
  if (urls.length === 0) {
    throw new HttpError(404, 'kugou_stream_unavailable', '暂未获取到该曲目播放链接（可能需要酷狗会员或重新扫码登录）');
  }
  return {
    direct_url: urls[0]!,
    backup_urls: urls.slice(1),
    proxy_url: `/api/leisure/music/stream/${encodeURIComponent(`kugou:${hash}`)}`,
  };
}

/** 5. 读取本人酷狗歌单与「我喜欢」（严格仅本人会话可用，绝不读取他人歌单） */
export async function kugouListUserPlaylists(ownerId: string): Promise<KugouPlaylistSummary[]> {
  const own = getKugouSession(ownerId);
  if (!own || !own.token) {
    throw new HttpError(401, 'kugou_not_logged_in', '请先扫码登录你自己的酷狗账号');
  }
  if (own.auth_status === 'expired') {
    throw new HttpError(401, 'kugou_auth_expired', '酷狗登录已过期，请重新扫码登录');
  }
  const res = await kugouFetch(`/user/playlist?pagesize=50`, own);
  const data = (res['data'] as Record<string, unknown> | undefined) ?? res;
  const list = (data['info'] ?? data['lists'] ?? []) as Array<Record<string, unknown>>;
  if (!Array.isArray(list)) return [];
  const out: KugouPlaylistSummary[] = [];
  for (const item of list) {
    const id = String(item['global_collection_id'] ?? item['listid'] ?? '').trim();
    const name = String(item['name'] ?? '').trim();
    if (!id || !name) continue;
    const count = Number(item['count'] ?? 0) || 0;
    const pic = String(item['pic'] ?? '').replace('{size}', '240');
    const isLiked = name === '我喜欢' || Number(item['type'] ?? 0) === 0;
    out.push({ id, name, count, pic, is_liked: isLiked });
  }
  return out;
}

/** 6. 读取本人指定酷狗歌单下的全部歌曲（自动分页拉全，取消 100 首上限；严格仅本人会话） */
export async function kugouListPlaylistTracks(
  ownerId: string,
  playlistId: string,
): Promise<RemoteMusicTrack[]> {
  const own = getKugouSession(ownerId);
  if (!own || !own.token) {
    throw new HttpError(401, 'kugou_not_logged_in', '请先扫码登录你自己的酷狗账号');
  }
  if (own.auth_status === 'expired') {
    throw new HttpError(401, 'kugou_auth_expired', '酷狗登录已过期，请重新扫码登录');
  }
  const pageSize = 100;
  const maxPages = 20; // 上限 2000 首，防止异常死循环
  const seenHashes = new Set<string>();
  const tracks: RemoteMusicTrack[] = [];

  for (let page = 1; page <= maxPages; page++) {
    const res = await kugouFetch(
      `/playlist/track/all?id=${encodeURIComponent(playlistId)}&page=${page}&pagesize=${pageSize}`,
      own,
      { timeoutMs: 15000 },
    );
    const data = (res['data'] as Record<string, unknown> | undefined) ?? res;
    const list = (data['songs'] ?? data['info'] ?? data['list'] ?? []) as Array<Record<string, unknown>>;
    if (!Array.isArray(list) || list.length === 0) break;

    let addedThisPage = 0;
    for (const item of list) {
      const hash = String(item['hash'] ?? item['FileHash'] ?? '').trim();
      if (!hash || seenHashes.has(hash)) continue;
      seenHashes.add(hash);
      addedThisPage++;
      const rawName = String(item['name'] ?? item['filename'] ?? '').trim();
      let title = String(item['songname'] ?? item['SongName'] ?? '').trim();
      let artist = String(item['singername'] ?? item['SingerName'] ?? '').trim();
      if (!title && rawName) {
        const parts = rawName.split(' - ');
        if (parts.length >= 2) {
          artist = artist || parts[0]!.trim();
          title = parts.slice(1).join(' - ').trim();
        } else {
          title = rawName;
        }
      }
      if (!title) title = '未命名曲目';
      const album = String(item['album_name'] ?? item['AlbumName'] ?? '').trim();
      const rawDur = Number(item['timelen'] ?? item['duration'] ?? 0) || 0;
      const durationSec = Math.round(rawDur / (rawDur > 10000 ? 1000 : 1));
      tracks.push({
        id: `kugou:${hash}`,
        title,
        artist,
        album,
        duration_sec: durationSec,
        stream_url: `/api/leisure/music/stream/${encodeURIComponent(`kugou:${hash}`)}`,
        provider: 'kugou',
      });
    }
    if (list.length < pageSize || addedThisPage === 0) break;
  }
  return tracks;
}

export interface MusicLyricsResult {
  source: 'kugou' | 'lrclib' | 'none';
  lrc: string;
  plain: string;
  cover_url: string;
}

function tryDecodeBase64Utf8(raw: string): string {
  const s = raw.trim();
  if (!s) return '';
  if (s.includes('[00:') || s.includes('[01:') || s.includes('\n')) return s;
  if (/^[A-Za-z0-9+/=\r\n]+$/.test(s) && s.length >= 16) {
    try {
      const decoded = Buffer.from(s, 'base64').toString('utf8');
      if (decoded.trim().length > 0) return decoded;
    } catch {
      // fall through
    }
  }
  return s;
}

/** 7. 拉取歌词与封面：优先酷狗 /search/lyric + /lyric（fmt=lrc），缺失或本地曲目自动降级 LRCLIB 同步歌词库 */
export async function fetchMusicLyrics(params: {
  hash?: string;
  title?: string;
  artist?: string;
  durationMs?: number;
  memberId: string;
}): Promise<MusicLyricsResult> {
  const cleanHash = (params.hash ?? '').replace(/^kugou:/i, '').trim();
  const title = (params.title ?? '').trim();
  const artist = (params.artist ?? '').trim();
  const durationMs = Math.max(0, Math.round(params.durationMs ?? 0));
  let coverUrl = '';

  // 1) 优先酷狗歌词 + 封面
  if (isKugouConfigured() && (cleanHash || title)) {
    try {
      const { session } = resolveStreamSessionForMember(params.memberId);
      const qParts: string[] = ['man=yes'];
      if (cleanHash) qParts.push(`hash=${encodeURIComponent(cleanHash)}`);
      const kw = [artist, title].filter(Boolean).join(' - ') || title;
      if (kw) qParts.push(`keywords=${encodeURIComponent(kw)}`);
      if (durationMs > 0) qParts.push(`timelength=${durationMs}`);

      const searchRes = await kugouFetch(`/search/lyric?${qParts.join('&')}`, session, { timeoutMs: 10000 });
      const candidates = (searchRes['candidates'] ??
        (searchRes['data'] as Record<string, unknown> | undefined)?.['candidates'] ??
        []) as Array<Record<string, unknown>>;
      if (Array.isArray(candidates) && candidates.length > 0) {
        const best = candidates[0]!;
        const id = String(best['id'] ?? '').trim();
        const accesskey = String(best['accesskey'] ?? '').trim();
        if (id && accesskey) {
          const lrcRes = await kugouFetch(
            `/lyric?id=${encodeURIComponent(id)}&accesskey=${encodeURIComponent(accesskey)}&fmt=lrc&decode=true`,
            session,
            { timeoutMs: 10000 },
          );
          const rawLrc = String(
            lrcRes['decodeContent'] ??
              lrcRes['content'] ??
              (lrcRes['data'] as Record<string, unknown> | undefined)?.['decodeContent'] ??
              (lrcRes['data'] as Record<string, unknown> | undefined)?.['content'] ??
              '',
          );
          const decoded = tryDecodeBase64Utf8(rawLrc).trim();
          if (decoded) {
            return {
              source: 'kugou',
              lrc: decoded,
              plain: decoded.replace(/\[[^\]]*\]/g, '').trim(),
              cover_url: coverUrl,
            };
          }
        }
      }
    } catch {
      // 酷狗歌词拉取失败时静默降级到 LRCLIB
    }
  }

  // 2) 降级：开源免费同步歌词库 LRCLIB（支持酷狗缺词曲目 & 本地音频自动匹配）
  if (title) {
    try {
      const qs = new URLSearchParams({ track_name: title });
      if (artist) qs.set('artist_name', artist);
      const res = await fetch(`https://lrclib.net/api/search?${qs.toString()}`, {
        headers: {
          Accept: 'application/json',
          'User-Agent': 'LifeOS/2.5.5 (https://github.com/asdsa15/project)',
        },
        signal: AbortSignal.timeout(8000),
      });
      if (res.ok) {
        const list = (await res.json()) as Array<Record<string, unknown>>;
        if (Array.isArray(list) && list.length > 0) {
          const withSynced = list.find((x) => typeof x['syncedLyrics'] === 'string' && String(x['syncedLyrics']).trim().length > 0);
          const picked = withSynced ?? list[0]!;
          const synced = String(picked['syncedLyrics'] ?? '').trim();
          const plain = String(picked['plainLyrics'] ?? '').trim();
          if (synced || plain) {
            return {
              source: 'lrclib',
              lrc: synced,
              plain: plain || synced.replace(/\[[^\]]*\]/g, '').trim(),
              cover_url: coverUrl,
            };
          }
        }
      }
    } catch {
      // LRCLIB 不可达时返回空
    }
  }

  return { source: 'none', lrc: '', plain: '', cover_url: coverUrl };
}
