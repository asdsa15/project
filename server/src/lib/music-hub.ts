/**
 * 音乐生态扩展能力：
 *  - 限流并发匹配与歌单导入（文本/链接/识图），同步与异步任务
 *  - 榜单与热搜关键词（酷狗优先 + 种子搜索兜底 + 15 分钟缓存）
 *  - 播放行为上报（scrobble）与轻量场景推荐（6 小时缓存）
 *  - 可选 ACRCloud 听歌识曲
 */
import { createHmac, randomBytes, randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { env } from '../config.js';
import { nowIso } from '../db/index.js';
import { chatCompletion, extractJsonObject, isLlmConfigured } from './llm.js';
import { isKugouConfigured, kugouSearch } from './kugou.js';
import { getMusicSourceStatus, searchMusic, type LeisureSourceStatus, type RemoteMusicTrack } from './leisure-sources.js';
import { HttpError } from './sync.js';
import {
  detectPlaylistPlatform,
  extractUrls,
  kugouApiFetch,
  resolvePlaylistFromUrl,
  type ExtractedTrack,
  type ResolvedPlaylist,
} from './music-playlist-resolver.js';

const MAX_UNIQUE_TRACKS = 1000;
const DEFAULT_MATCH_LIMIT = 500;
const MAX_MATCH_LIMIT = 1000;

function sleep(ms: number): Promise<void> {
  if (ms <= 0) return Promise.resolve();
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function asObj(v: unknown): Record<string, unknown> {
  return v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

function firstStr(...vals: unknown[]): string {
  for (const v of vals) {
    if (typeof v === 'string' && v.trim()) return v.trim();
    if (typeof v === 'number' && Number.isFinite(v)) return String(v);
  }
  return '';
}

/** 从酷狗 hash 直接构造可播 RemoteMusicTrack（不重复搜索）。 */
export function kugouTrackFromHash(
  hash: string,
  title: string,
  artist: string,
  durationSec = 0,
  album = '',
): RemoteMusicTrack {
  const cleanHash = hash.replace(/^kugou:/i, '').trim();
  return {
    id: `kugou:${cleanHash}`,
    title,
    artist,
    album,
    duration_sec: durationSec,
    stream_url: `/api/leisure/music/stream/${encodeURIComponent(`kugou:${cleanHash}`)}`,
    provider: 'kugou',
  };
}

export function buildMusicSourceStatusView(): LeisureSourceStatus {
  return isKugouConfigured()
    ? {
        provider: 'kugou',
        configured: true,
        label: '酷狗音乐（直连优先）',
        hint: '自动匹配酷狗音源',
      }
    : getMusicSourceStatus();
}

/**
 * 通用限流并发执行器：
 *  - concurrency 夹在 3..5（默认 4）
 *  - 抛错最多重试 retries 次（默认 1 次），重试前退避 baseDelayMs（默认 200ms）
 *  - 返回顺序与输入严格一致；可选 paceMs 在同一条工作通道内错开下一次启动时间
 */
export async function runWithConcurrency<T, R>(
  items: T[],
  concurrency: number,
  worker: (item: T, index: number) => Promise<R>,
  opts?: { retries?: number; baseDelayMs?: number; paceMs?: number },
): Promise<R[]> {
  const laneCount = Math.min(5, Math.max(3, Math.round(concurrency) || 4));
  const maxAttempts = Math.max(1, 1 + (opts?.retries ?? 1));
  const baseDelayMs = opts?.baseDelayMs ?? 200;
  const paceMs = Math.max(0, opts?.paceMs ?? 0);
  const results = new Array<R>(items.length);
  let nextIndex = 0;

  const runOne = async (item: T, index: number): Promise<R> => {
    let lastErr: unknown;
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        return await worker(item, index);
      } catch (e) {
        lastErr = e;
        if (attempt < maxAttempts && baseDelayMs > 0) {
          await sleep(baseDelayMs * attempt);
        }
      }
    }
    throw lastErr;
  };

  const runLane = async (lane: number): Promise<void> => {
    if (paceMs > 0 && lane > 0) {
      await sleep(Math.round((paceMs * lane) / Math.min(laneCount, Math.max(1, items.length))));
    }
    for (;;) {
      const i = nextIndex++;
      if (i >= items.length) return;
      results[i] = await runOne(items[i] as T, i);
      if (paceMs > 0 && nextIndex < items.length) await sleep(paceMs);
    }
  };

  const activeLanes = Math.min(laneCount, Math.max(1, items.length));
  await Promise.all(Array.from({ length: activeLanes }, (_, lane) => runLane(lane)));
  return results;
}

/** 从歌单截图提取曲目（保持原有视觉模型提示词与 503 行为）。 */
export async function extractVisionPlaylistTracks(imageBase64: string, imageMime?: string): Promise<ExtractedTrack[]> {
  if (!isLlmConfigured()) {
    throw new HttpError(503, 'llm_not_configured', '服务端尚未配置 AI 视觉模型，无法识图提取歌单');
  }
  const cleaned = imageBase64.replace(/^data:image\/[a-zA-Z0-9+.-]+;base64,/, '').trim();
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
  const out: ExtractedTrack[] = [];
  for (const item of list) {
    const title = String(item?.title ?? '').trim();
    const artist = String(item?.artist ?? '').trim();
    if (title) out.push({ title, artist });
  }
  return out;
}

export interface PlaylistImportTrackEntry {
  title: string;
  artist: string;
  matched: RemoteMusicTrack | null;
}

export interface PlaylistImportSummary {
  total: number;
  matched_count: number;
  unmatched_count: number;
  duplicate_count: number;
  platform: string;
  playlist_name: string;
}

export interface PlaylistImportResult {
  tracks: PlaylistImportTrackEntry[];
  duplicates: Array<{ title: string; artist: string }>;
  summary: PlaylistImportSummary;
  source: 'link' | 'text' | 'vision';
  platform: string;
  playlist_name?: string;
  warnings: string[];
  music_status: LeisureSourceStatus;
}

type SearchFnResult = RemoteMusicTrack | RemoteMusicTrack[] | { items: RemoteMusicTrack[] } | null | undefined;
export type PlaylistSearchFn = (query: string, item: ExtractedTrack) => Promise<SearchFnResult>;

function firstTrackFromSearch(res: SearchFnResult): RemoteMusicTrack | null {
  if (!res) return null;
  if (Array.isArray(res)) return res[0] ?? null;
  if (typeof res === 'object' && 'items' in res && Array.isArray((res as { items: unknown }).items)) {
    return (res as { items: RemoteMusicTrack[] }).items[0] ?? null;
  }
  return (res as RemoteMusicTrack).id ? (res as RemoteMusicTrack) : null;
}

async function defaultSearchTracks(query: string, memberId: string, limit: number): Promise<RemoteMusicTrack[]> {
  if (isKugouConfigured()) {
    const found = await kugouSearch(query, memberId, Math.min(limit, 50), 1);
    return found.items;
  }
  const found = await searchMusic(query, { limit });
  return found.items;
}

/** 解析不含 URL 的歌单文本行（保持原有「歌名 - 歌手」「《歌名》歌手」等规则）。 */
export function parsePlaylistTextLines(text: string): ExtractedTrack[] {
  const lines = text
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l.length > 0 && !/https?:\/\//i.test(l));
  const out: ExtractedTrack[] = [];
  for (const raw of lines) {
    const cleaned = raw.replace(/^\d+[\.\)、\s]+/, '').trim();
    if (!cleaned) continue;
    const m = cleaned.match(/^(.+?)\s*[-—–·\/]\s*(.+)$/);
    if (m) {
      const title = m[1]!.replace(/^[《「"']+|[》」"']+$/g, '').trim();
      const artist = m[2]!.trim();
      if (title) out.push({ title, artist });
    } else {
      const title = cleaned.replace(/^[《「"']+|[》」"']+$/g, '').trim();
      if (title) out.push({ title, artist: '' });
    }
  }
  return out;
}

export interface ExecutePlaylistImportDeps {
  memberId?: string;
  matchLimit?: number;
  concurrency?: number;
  resolveUrl?: (url: string) => Promise<ResolvedPlaylist>;
  searchFn?: PlaylistSearchFn;
  preExtracted?: ExtractedTrack[];
  onProgress?: (processed: number, total: number) => void;
  paceMs?: number;
  baseDelayMs?: number;
}

/** 同步/异步共用的歌单提取 + 去重 + 限流匹配核心流程。 */
export async function executePlaylistImport(
  input: { text?: string; match_limit?: number },
  deps: ExecutePlaylistImportDeps = {},
): Promise<PlaylistImportResult> {
  const warnings: string[] = [];
  const allExtracted: ExtractedTrack[] = [];
  const memberId = deps.memberId ?? '';
  let source: 'link' | 'text' | 'vision' = 'text';
  let primaryPlatform = '';
  let playlistName = '';

  if (deps.preExtracted) {
    source = 'vision';
    primaryPlatform = 'vision';
    allExtracted.push(...deps.preExtracted);
  } else {
    const text = input.text ?? '';
    const urls = extractUrls(text);
    const supportedUrls = urls.filter((u) => detectPlaylistPlatform(u) !== 'unknown');
    const resolveUrl =
      deps.resolveUrl ??
      ((u: string) => resolvePlaylistFromUrl(u, { ...(memberId ? { memberId } : {}) }));

    if (supportedUrls.length > 0) {
      source = 'link';
      for (const u of supportedUrls) {
        try {
          const r = await resolveUrl(u);
          allExtracted.push(...r.tracks);
          if (!primaryPlatform || primaryPlatform === 'unknown') primaryPlatform = r.platform;
          if (!playlistName && r.playlistName) playlistName = r.playlistName;
          if (r.tracks.length === 0) warnings.push(`${u} 未解析到曲目`);
        } catch (e) {
          warnings.push(e instanceof Error ? e.message : String(e));
        }
      }
    }

    // 非链接文本行照旧解析「歌名 - 歌手」
    allExtracted.push(...parsePlaylistTextLines(text));

    if (allExtracted.length === 0) {
      const detail = warnings.length > 0 ? warnings.join('；') : '未识别到歌名，请使用「歌名 - 歌手」格式粘贴';
      throw new HttpError(
        warnings.length > 0 ? 502 : 400,
        'playlist_extract_empty',
        `歌单导入失败：${detail}`,
      );
    }
  }

  // 去重（保留最多 1000 首唯一曲目），记录重复项
  const seen = new Set<string>();
  const unique: ExtractedTrack[] = [];
  const duplicates: Array<{ title: string; artist: string }> = [];
  let truncatedByCap = false;
  for (const raw of allExtracted) {
    const title = (raw.title ?? '').trim();
    if (!title) continue;
    const artist = (raw.artist ?? '').trim();
    const key = `${title.toLowerCase()}|${artist.toLowerCase()}`;
    if (seen.has(key)) {
      duplicates.push({ title, artist });
      continue;
    }
    if (unique.length >= MAX_UNIQUE_TRACKS) {
      truncatedByCap = true;
      continue;
    }
    seen.add(key);
    unique.push({ ...raw, title, artist });
  }
  if (truncatedByCap) warnings.push(`单次最多导入 ${MAX_UNIQUE_TRACKS} 首，超出部分已忽略`);

  const rawLimit = deps.matchLimit ?? input.match_limit ?? DEFAULT_MATCH_LIMIT;
  const matchLimit = Math.min(MAX_MATCH_LIMIT, Math.max(1, Math.round(rawLimit) || DEFAULT_MATCH_LIMIT));

  const searchFn: PlaylistSearchFn =
    deps.searchFn ?? ((q: string) => defaultSearchTracks(q, memberId, 5));

  const matchOne = async (t: ExtractedTrack, idx: number): Promise<PlaylistImportTrackEntry> => {
    // 酷狗歌单解析自带 hash 时直接构造可播条目，无需再次搜索
    if (t.hash && t.hash.trim()) {
      const durSec = t.durationMs && t.durationMs > 0 ? Math.round(t.durationMs / 1000) : 0;
      return {
        title: t.title,
        artist: t.artist,
        matched: kugouTrackFromHash(t.hash, t.title, t.artist, durSec),
      };
    }
    if (idx >= matchLimit) {
      return { title: t.title, artist: t.artist, matched: null };
    }
    try {
      const q = t.artist ? `${t.title} ${t.artist}` : t.title;
      const found = await searchFn(q, t);
      return { title: t.title, artist: t.artist, matched: firstTrackFromSearch(found) };
    } catch {
      return { title: t.title, artist: t.artist, matched: null };
    }
  };

  let completed = 0;
  deps.onProgress?.(0, unique.length);
  const results = await runWithConcurrency(
    unique,
    deps.concurrency ?? 4,
    async (t, idx) => {
      const entry = await matchOne(t, idx);
      completed += 1;
      deps.onProgress?.(completed, unique.length);
      return entry;
    },
    { retries: 1, baseDelayMs: deps.baseDelayMs ?? 200, paceMs: deps.paceMs ?? 80 },
  );

  const matchedCount = results.filter((r) => r.matched !== null).length;
  const platform = primaryPlatform || (source === 'vision' ? 'vision' : 'text');
  const summary: PlaylistImportSummary = {
    total: results.length,
    matched_count: matchedCount,
    unmatched_count: results.length - matchedCount,
    duplicate_count: duplicates.length,
    platform,
    playlist_name: playlistName,
  };

  return {
    tracks: results,
    duplicates,
    summary,
    source,
    platform,
    ...(playlistName ? { playlist_name: playlistName } : {}),
    warnings,
    music_status: buildMusicSourceStatusView(),
  };
}

/* -------------------------------------------------------------------------- */
/* 异步歌单导入任务（内存有界，按成员隔离）                                      */
/* -------------------------------------------------------------------------- */

export interface PlaylistImportJobInput {
  text?: string;
  image_base64?: string;
  image_mime?: string;
  ocr_hint?: string;
  match_limit?: number;
}

export interface PlaylistImportJob {
  job_id: string;
  owner_id: string;
  status: 'running' | 'done' | 'error';
  total: number;
  processed: number;
  input: PlaylistImportJobInput;
  result?: PlaylistImportResult;
  summary?: PlaylistImportSummary;
  error?: string;
  created_at: string;
  updated_at: string;
}

const MAX_JOBS_PER_MEMBER = 50;
const playlistJobs = new Map<string, PlaylistImportJob>();
const playlistJobRuns = new Map<string, Promise<PlaylistImportJob>>();

function pruneJobsForOwner(ownerId: string): void {
  const ownIds: string[] = [];
  for (const [id, job] of playlistJobs) {
    if (job.owner_id === ownerId) ownIds.push(id);
  }
  if (ownIds.length <= MAX_JOBS_PER_MEMBER) return;
  const removeCount = ownIds.length - MAX_JOBS_PER_MEMBER;
  for (let i = 0; i < removeCount; i++) {
    const id = ownIds[i]!;
    if (!playlistJobRuns.has(`${ownerId}:${id}`)) playlistJobs.delete(id);
  }
}

/** 创建任务（不阻塞执行；路由或测试随后调用 runPlaylistImportJobNow 驱动）。 */
export function createPlaylistImportJob(ownerId: string, input: PlaylistImportJobInput): PlaylistImportJob {
  const ts = nowIso();
  const job: PlaylistImportJob = {
    job_id: randomUUID(),
    owner_id: ownerId,
    status: 'running',
    total: 0,
    processed: 0,
    input: { ...input },
    created_at: ts,
    updated_at: ts,
  };
  playlistJobs.set(job.job_id, job);
  pruneJobsForOwner(ownerId);
  return job;
}

export function getPlaylistImportJob(jobId: string, ownerId: string): PlaylistImportJob | null {
  const job = playlistJobs.get(jobId);
  if (!job || job.owner_id !== ownerId) return null;
  return job;
}

export function serializePlaylistImportJob(job: PlaylistImportJob): Record<string, unknown> {
  const summary = job.summary ?? job.result?.summary;
  return {
    job_id: job.job_id,
    status: job.status,
    total: job.total,
    processed: job.processed,
    ...(summary ? { summary } : {}),
    ...(job.result ? { result: job.result } : {}),
    ...(job.error !== undefined ? { error: job.error } : {}),
  };
}

/** 立即执行指定任务（后台触发与单测均可直接 await）。 */
export async function runPlaylistImportJobNow(
  jobId: string,
  ownerId: string,
  deps: ExecutePlaylistImportDeps = {},
): Promise<PlaylistImportJob> {
  const runKey = `${ownerId}:${jobId}`;
  const existing = playlistJobRuns.get(runKey);
  if (existing) return existing;
  const job = playlistJobs.get(jobId);
  if (!job || job.owner_id !== ownerId) throw new Error('歌单导入任务不存在或无权访问');

  const p = (async (): Promise<PlaylistImportJob> => {
    try {
      let preExtracted: ExtractedTrack[] | undefined;
      if (job.input.image_base64 && job.input.image_base64.trim()) {
        preExtracted = await extractVisionPlaylistTracks(job.input.image_base64, job.input.image_mime);
      }
      const result = await executePlaylistImport(
        { ...(job.input.text !== undefined ? { text: job.input.text } : {}), match_limit: job.input.match_limit },
        {
          ...deps,
          ...(deps.memberId === undefined ? { memberId: ownerId } : {}),
          ...(job.input.match_limit !== undefined && deps.matchLimit === undefined
            ? { matchLimit: job.input.match_limit }
            : {}),
          ...(preExtracted ? { preExtracted } : {}),
          onProgress: (processed, total) => {
            job.total = total;
            job.processed = processed;
            job.updated_at = nowIso();
          },
        },
      );
      job.result = result;
      job.summary = result.summary;
      job.total = result.tracks.length;
      job.processed = result.tracks.length;
      job.status = 'done';
      job.updated_at = nowIso();
    } catch (e) {
      job.status = 'error';
      job.error = e instanceof Error ? e.message : String(e);
      job.updated_at = nowIso();
    }
    return job;
  })();

  playlistJobRuns.set(runKey, p);
  try {
    return await p;
  } finally {
    playlistJobRuns.delete(runKey);
  }
}

/* -------------------------------------------------------------------------- */
/* 榜单与热搜关键词（15 分钟内存缓存）                                           */
/* -------------------------------------------------------------------------- */

interface ChartDef {
  id: 'hot' | 'soaring' | 'nostalgia' | 'cantonese' | 'family';
  title: string;
  subtitle: string;
  seed: string;
  rankPattern?: RegExp;
}

const CHART_DEFS: ChartDef[] = [
  { id: 'hot', title: '热歌榜', subtitle: '当下热播华语金曲', seed: '热歌榜 流行', rankPattern: /热歌榜/ },
  { id: 'soaring', title: '飙升榜', subtitle: '近期热度快速攀升', seed: '抖音飙升榜', rankPattern: /飙升榜/ },
  { id: 'nostalgia', title: '怀旧经典', subtitle: '百听不厌的时代记忆', seed: '经典老歌 怀旧', rankPattern: /怀旧|经典老歌|老歌/ },
  { id: 'cantonese', title: '粤语精选', subtitle: '港乐粤语经典与新秀', seed: '粤语经典', rankPattern: /粤语/ },
  { id: 'family', title: '家庭精选', subtitle: '温暖治愈全家共享', seed: '温暖治愈 家庭', rankPattern: /家庭|亲子|温馨/ },
];

const BASE_HOT_KEYWORDS = ['周杰伦', '粤语经典', '晴天', '陈奕迅', '林俊杰', '治愈纯音乐', '晚间散步', '王菲', '孙燕姿', '邓紫棋'];

export interface MusicChartGroup {
  id: ChartDef['id'];
  title: string;
  subtitle: string;
  items: RemoteMusicTrack[];
}

export interface MusicChartsPayload {
  charts: MusicChartGroup[];
  hot_keywords: string[];
}

let chartsCache: { expiresAt: number; payload: MusicChartsPayload } | null = null;

function mapKugouRankItem(item: Record<string, unknown>): RemoteMusicTrack | null {
  const hash = firstStr(item['FileHash'], item['hash'], item['HQFileHash']);
  if (!hash) return null;
  let title = firstStr(item['SongName'], item['songname'], item['OriSongName']);
  let artist = firstStr(item['SingerName'], item['singername']);
  const rawName = firstStr(item['name'], item['filename']);
  if ((!title || !artist) && rawName.includes(' - ')) {
    const parts = rawName.split(' - ');
    if (!artist) artist = (parts[0] ?? '').trim();
    if (!title) title = parts.slice(1).join(' - ').trim();
  }
  if (!title) title = rawName || '未命名曲目';
  const album = firstStr(item['AlbumName'], item['album_name']);
  const rawDur = Number(item['Duration'] ?? item['duration'] ?? item['timelen'] ?? 0) || 0;
  const durationSec = Math.round(rawDur / (rawDur > 10000 ? 1000 : 1));
  return kugouTrackFromHash(hash, title, artist, durationSec, album);
}

export async function getMusicCharts(opts?: {
  memberId?: string;
  refresh?: boolean;
  fetchImpl?: typeof fetch;
}): Promise<MusicChartsPayload> {
  if (!opts?.refresh && chartsCache && chartsCache.expiresAt > Date.now()) {
    return chartsCache.payload;
  }
  const memberId = opts?.memberId ?? '';
  const useKugou = isKugouConfigured();
  const fetchImpl = opts?.fetchImpl ?? fetch;

  let rankList: Array<{ id: string; name: string }> = [];
  if (useKugou) {
    try {
      const res = await kugouApiFetch('/rank/audio', { session: null, fetchImpl });
      const data = asObj(res['data']);
      const arr = Array.isArray(res['info'])
        ? (res['info'] as unknown[])
        : Array.isArray(data['info'])
          ? (data['info'] as unknown[])
          : Array.isArray(res['data'])
            ? (res['data'] as unknown[])
            : Array.isArray(data['lists'])
              ? (data['lists'] as unknown[])
              : [];
      for (const raw of arr) {
        const r = asObj(raw);
        const id = firstStr(r['rankid'], r['id']);
        const name = firstStr(r['rankname'], r['name']);
        if (id && name) rankList.push({ id, name });
      }
    } catch {
      rankList = [];
    }
  }

  const seedSearch = async (seed: string): Promise<RemoteMusicTrack[]> => {
    if (useKugou) {
      const r = await kugouSearch(seed, memberId, 15, 1);
      return r.items.slice(0, 15);
    }
    const r = await searchMusic(seed, { limit: 15 });
    return r.items.slice(0, 15);
  };

  const charts: MusicChartGroup[] = await Promise.all(
    CHART_DEFS.map(async (def): Promise<MusicChartGroup> => {
      let items: RemoteMusicTrack[] = [];
      let isRanking = false;
      try {
        if (useKugou && rankList.length > 0 && def.rankPattern) {
          const matchedRank = rankList.find((r) => def.rankPattern!.test(r.name));
          if (matchedRank) {
            try {
              const info = await kugouApiFetch(`/rank/info?rankid=${encodeURIComponent(matchedRank.id)}`, {
                session: null,
                fetchImpl,
              });
              const d = asObj(info['data']);
              const songs = Array.isArray(info['songs'])
                ? (info['songs'] as unknown[])
                : Array.isArray(d['songs'])
                  ? (d['songs'] as unknown[])
                  : Array.isArray(d['info'])
                    ? (d['info'] as unknown[])
                    : [];
              items = (songs as Array<Record<string, unknown>>)
                .map(mapKugouRankItem)
                .filter((x): x is RemoteMusicTrack => x !== null)
                .slice(0, 15);
            } catch {
              items = [];
            }
          }
        }
        isRanking = items.length > 0;
        if (!isRanking) {
          items = await seedSearch(def.seed);
        }
      } catch {
        items = [];
      }
      return { id: def.id, title: isRanking ? def.title : def.seed + '精选', subtitle: isRanking ? def.subtitle : '关键词精选', items };
    }),
  );

  const rankKeywords = rankList
    .map((r) => r.name.replace(/榜$/, '').trim())
    .filter((k) => k.length >= 2 && k.length <= 8);
  const hotKeywords: string[] = [];
  for (const k of [...BASE_HOT_KEYWORDS, ...rankKeywords]) {
    if (!hotKeywords.includes(k)) hotKeywords.push(k);
    if (hotKeywords.length >= 16) break;
  }

  const payload: MusicChartsPayload = { charts, hot_keywords: hotKeywords };
  chartsCache = { expiresAt: Date.now() + 15 * 60 * 1000, payload };
  return payload;
}

export function clearMusicHubCachesForTests(): void {
  chartsCache = null;
  recommendationCache.clear();
}

/* -------------------------------------------------------------------------- */
/* Scrobble + 轻量推荐                                                         */
/* -------------------------------------------------------------------------- */

export function ensureMusicHubSchema(db: Database.Database): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS music_play_events (
      id TEXT PRIMARY KEY,
      owner_id TEXT NOT NULL,
      track_id TEXT NOT NULL,
      title TEXT NOT NULL,
      artist TEXT NOT NULL DEFAULT '',
      event TEXT NOT NULL CHECK(event IN ('play','complete','skip','favorite')),
      hour INTEGER NOT NULL,
      created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_music_play_events_owner ON music_play_events(owner_id, created_at DESC);
  `);
}

export type MusicPlayEventKind = 'play' | 'complete' | 'skip' | 'favorite';

export function currentShanghaiHour(nowMs = Date.now()): number {
  return new Date(nowMs + 8 * 3600e3).getUTCHours();
}

export function recordMusicPlayEvent(
  db: Database.Database,
  params: {
    ownerId: string;
    trackId: string;
    title: string;
    artist?: string;
    event: MusicPlayEventKind;
    hour?: number;
  },
): void {
  ensureMusicHubSchema(db);
  const hour = params.hour ?? currentShanghaiHour();
  db.prepare(
    `INSERT INTO music_play_events (id, owner_id, track_id, title, artist, event, hour, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(randomUUID(), params.ownerId, params.trackId, params.title, params.artist ?? '', params.event, hour, nowIso());
}

export type MusicScene = 'morning' | 'afternoon' | 'evening_walk' | 'night_chill' | 'weekend_living';

/**
 * 按上海小时与星期选择场景。
 * dayOfWeek 采用 JS getDay() 约定（0=周日，6=周六；兼容 7=周日）。
 */
export function pickSceneForHour(hour: number, dayOfWeek: number): { scene: MusicScene; title: string } {
  const isWeekend = dayOfWeek === 0 || dayOfWeek === 6 || dayOfWeek === 7;
  if (isWeekend && hour >= 9 && hour < 18) {
    return { scene: 'weekend_living', title: '周末客厅' };
  }
  if (hour >= 5 && hour < 11) return { scene: 'morning', title: '晨间唤醒' };
  if (hour >= 11 && hour <= 16) return { scene: 'afternoon', title: '午后阳光' };
  if (hour >= 17 && hour <= 22) return { scene: 'evening_walk', title: '晚间漫步' };
  return { scene: 'night_chill', title: '深夜放松' };
}

const SCENE_SEARCH_KEYWORDS: Record<MusicScene, string[]> = {
  morning: ['晨间唤醒 轻快', '清晨 元气 流行'],
  afternoon: ['午后阳光 轻松', '下午茶 慵懒 华语'],
  evening_walk: ['晚间漫步 治愈', '散步 轻快 华语'],
  night_chill: ['深夜放松 助眠', '夜晚 安静 纯音乐'],
  weekend_living: ['周末客厅 轻松', '周末 慵懒 咖啡'],
};

const EVENT_WEIGHTS: Record<MusicPlayEventKind, number> = {
  complete: 3,
  play: 1,
  favorite: 4,
  skip: -1.5,
};

export interface MusicRecommendationsPayload {
  scene: MusicScene;
  title: string;
  subtitle: string;
  items: RemoteMusicTrack[];
  top_tracks: Array<{ track_id: string; title: string; artist: string; score: number }>;
}

const recommendationCache = new Map<string, { expiresAt: number; payload: MusicRecommendationsPayload }>();

export async function getMusicRecommendations(
  db: Database.Database,
  memberId: string,
  opts?: { refresh?: boolean; nowMs?: number; searchFn?: (query: string) => Promise<RemoteMusicTrack[]> },
): Promise<MusicRecommendationsPayload> {
  ensureMusicHubSchema(db);
  const nowMs = opts?.nowMs ?? Date.now();
  if (!opts?.refresh) {
    const cached = recommendationCache.get(memberId);
    if (cached && cached.expiresAt > nowMs) return cached.payload;
  }

  const cutoffIso = new Date(nowMs - 30 * 24 * 3600e3).toISOString();
  const rows = db
    .prepare(
      `SELECT track_id, title, artist, event FROM music_play_events
        WHERE owner_id = ? AND created_at >= ?
        ORDER BY created_at DESC LIMIT 20000`,
    )
    .all(memberId, cutoffIso) as Array<{ track_id: string; title: string; artist: string; event: MusicPlayEventKind }>;

  const trackAgg = new Map<string, { track_id: string; title: string; artist: string; score: number; skips: number }>();
  const artistScore = new Map<string, number>();
  for (const r of rows) {
    const delta = EVENT_WEIGHTS[r.event] ?? 0;
    const t = trackAgg.get(r.track_id) ?? { track_id: r.track_id, title: r.title, artist: r.artist, score: 0, skips: 0 };
    t.score += delta;
    if (r.event === 'skip') t.skips += 1;
    t.title = r.title || t.title;
    t.artist = r.artist || t.artist;
    trackAgg.set(r.track_id, t);
    if (r.artist && r.artist.trim()) {
      artistScore.set(r.artist.trim(), (artistScore.get(r.artist.trim()) ?? 0) + delta);
    }
  }

  const topTracks = [...trackAgg.values()]
    .sort((a, b) => b.score - a.score)
    .slice(0, 15)
    .map((t) => ({
      track_id: t.track_id,
      title: t.title,
      artist: t.artist,
      score: Math.round(t.score * 100) / 100,
    }));

  const topArtists = [...artistScore.entries()]
    .filter(([, score]) => score > 0)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 5)
    .map(([artist]) => artist);

  const shanghaiNow = new Date(nowMs + 8 * 3600e3);
  const { scene, title } = pickSceneForHour(shanghaiNow.getUTCHours(), shanghaiNow.getUTCDay());

  const excludedIds = new Set<string>();
  const excludedKeys = new Set<string>();
  for (const t of trackAgg.values()) {
    if (t.score < 0 || (t.skips >= 2 && t.score <= 1)) {
      excludedIds.add(t.track_id);
      excludedKeys.add(`${t.title.toLowerCase()}|${t.artist.toLowerCase()}`);
    }
  }

  const queries = [...topArtists, ...SCENE_SEARCH_KEYWORDS[scene]];
  const searchFn =
    opts?.searchFn ?? ((q: string) => defaultSearchTracks(q, memberId, 15));

  const buckets = await runWithConcurrency(
    queries,
    4,
    async (q) => {
      try {
        return await searchFn(q);
      } catch {
        return [] as RemoteMusicTrack[];
      }
    },
    { retries: 0, baseDelayMs: 0, paceMs: 40 },
  );

  const items: RemoteMusicTrack[] = [];
  const seenIds = new Set<string>();
  const nonEmptyBuckets = buckets.filter((b) => b.length > 0);
  const maxBucketLen = nonEmptyBuckets.reduce((m, b) => Math.max(m, b.length), 0);
  for (let round = 0; round < maxBucketLen && items.length < 15; round++) {
    for (const bucket of nonEmptyBuckets) {
      if (items.length >= 15) break;
      const candidate = bucket[round];
      if (!candidate || seenIds.has(candidate.id)) continue;
      const k = `${candidate.title.toLowerCase()}|${candidate.artist.toLowerCase()}`;
      if (excludedIds.has(candidate.id) || excludedKeys.has(k)) continue;
      seenIds.add(candidate.id);
      items.push(candidate);
    }
  }

  const payload: MusicRecommendationsPayload = {
    scene,
    title,
    subtitle: '基于你近30天常听生成',
    items,
    top_tracks: topTracks,
  };
  recommendationCache.set(memberId, { expiresAt: nowMs + 6 * 3600e3, payload });
  return payload;
}

/* -------------------------------------------------------------------------- */
/* 可选 ACRCloud 听歌识曲                                                      */
/* -------------------------------------------------------------------------- */

export function isAcrCloudConfigured(): boolean {
  return Boolean(
    (env.ACR_CLOUD_HOST ?? '').trim() &&
      (env.ACR_CLOUD_ACCESS_KEY ?? '').trim() &&
      (env.ACR_CLOUD_ACCESS_SECRET ?? '').trim(),
  );
}

export function buildAcrCloudSignature(params: {
  accessKey: string;
  accessSecret: string;
  dataType?: string;
  signatureVersion?: string;
  timestamp: string;
}): { stringToSign: string; signature: string } {
  const dataType = params.dataType ?? 'audio';
  const signatureVersion = params.signatureVersion ?? '1';
  const stringToSign = [params.accessKey, dataType, signatureVersion, params.timestamp].join('\n');
  const signature = createHmac('sha1', params.accessSecret).update(stringToSign, 'utf8').digest('base64');
  return { stringToSign, signature };
}

export interface RecognitionResult {
  matched: boolean;
  title?: string;
  artist?: string;
  album?: string;
}

export async function recognizeMusicWithAcrCloud(
  audioBase64: string,
  opts?: { fetchImpl?: typeof fetch },
): Promise<RecognitionResult> {
  if (!isAcrCloudConfigured()) {
    throw new HttpError(503, 'recognition_not_configured', '未配置听歌识曲服务');
  }
  const cleaned = audioBase64.replace(/^data:[a-zA-Z0-9+.-]*\/[a-zA-Z0-9+.-]+;base64,/, '').replace(/\s+/g, '');
  const audioBuf = Buffer.from(cleaned, 'base64');
  if (audioBuf.length === 0 || audioBuf.length > 2 * 1024 * 1024) {
    throw new HttpError(400, 'invalid_audio_sample', '音频采样需为 1B ~ 2MB 的非空音频数据');
  }

  const host = (env.ACR_CLOUD_HOST ?? '')
    .trim()
    .replace(/^https?:\/\//i, '')
    .replace(/\/+$/, '');
  const accessKey = (env.ACR_CLOUD_ACCESS_KEY ?? '').trim();
  const accessSecret = (env.ACR_CLOUD_ACCESS_SECRET ?? '').trim();
  const dataType = 'audio';
  const signatureVersion = '1';
  const timestamp = Math.floor(Date.now() / 1000).toString();
  const { signature } = buildAcrCloudSignature({ accessKey, accessSecret, dataType, signatureVersion, timestamp });

  const boundary = `----LifeOSBoundary${randomBytes(12).toString('hex')}`;
  const fields: Array<[string, string]> = [
    ['access_key', accessKey],
    ['data_type', dataType],
    ['signature_version', signatureVersion],
    ['timestamp', timestamp],
    ['signature', signature],
  ];
  const parts: Buffer[] = [];
  for (const [name, value] of fields) {
    parts.push(Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="${name}"\r\n\r\n${value}\r\n`, 'utf8'));
  }
  parts.push(
    Buffer.from(
      `--${boundary}\r\nContent-Disposition: form-data; name="sample"; filename="sample.wav"\r\nContent-Type: audio/wav\r\n\r\n`,
      'utf8',
    ),
  );
  parts.push(audioBuf);
  parts.push(Buffer.from(`\r\n--${boundary}--\r\n`, 'utf8'));
  const bodyBuf = Buffer.concat(parts);

  const fetchImpl = opts?.fetchImpl ?? fetch;
  let res: Response;
  try {
    res = await fetchImpl(`https://${host}/v1/identify`, {
      method: 'POST',
      headers: {
        'Content-Type': `multipart/form-data; boundary=${boundary}`,
        'Content-Length': String(bodyBuf.length),
      },
      body: new Uint8Array(bodyBuf),
      signal: AbortSignal.timeout(15_000),
    });
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    throw new HttpError(502, 'recognition_upstream_error', `听歌识曲服务连接失败：${msg}`);
  }

  const text = await res.text();
  let json: Record<string, unknown> = {};
  try {
    json = asObj(JSON.parse(text));
  } catch {
    throw new HttpError(502, 'recognition_upstream_error', `听歌识曲服务返回非 JSON（HTTP ${res.status}）`);
  }
  const statusObj = asObj(json['status']);
  const code = Number(statusObj['code']);
  if (code === 0) {
    const metadata = asObj(json['metadata']);
    const musicList = Array.isArray(metadata['music']) ? (metadata['music'] as unknown[]) : [];
    const music = asObj(musicList[0]);
    if (!music['title']) return { matched: false };
    const artists = Array.isArray(music['artists']) ? (music['artists'] as unknown[]) : [];
    const album = asObj(music['album']);
    return {
      matched: true,
      title: String(music['title']),
      artist: String(asObj(artists[0])['name'] ?? ''),
      album: album['name'] !== undefined ? String(album['name']) : '',
    };
  }
  if (code === 1001) {
    return { matched: false };
  }
  const msg = firstStr(statusObj['msg'], statusObj['message']) || `HTTP ${res.status}`;
  throw new HttpError(502, 'recognition_upstream_error', `听歌识曲识别失败：${msg}`);
}
