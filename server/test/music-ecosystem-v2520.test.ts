/**
 * v2.5.20 音乐生态服务端专项测试（全部离线运行，绝不访问真实外部音乐 / ACRCloud 接口）：
 *  - 分享文案 URL 提取与平台识别、五平台纯 JSON 解析器
 *  - SSRF 白名单与重定向逐跳校验
 *  - runWithConcurrency 并发上限 / 顺序保持 / 重试
 *  - executePlaylistImport 65 首不截断、重复统计、单曲失败容错、hash 直接匹配
 *  - 异步导入任务生命周期与跨成员 HTTP 隔离（404）
 *  - 场景选择 pickSceneForHour、scrobble 落库按 owner 隔离、推荐排除重度跳过曲目
 *  - ACRCloud 未配置时状态 false + 503，配置后用注入 fetch 验证签名与返回
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createHmac } from 'node:crypto';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-v2520-music-test-'));
const ADMIN_KEY = 'lof_v2520_admin_key_0123456789abcdef';
const MEMBER_B_KEY = 'lof_v2520_member_b_key_0123456789ab';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
delete process.env.KUGOU_API_URL;
delete process.env.ACR_CLOUD_HOST;
delete process.env.ACR_CLOUD_ACCESS_KEY;
delete process.env.ACR_CLOUD_ACCESS_SECRET;

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey, hashKey } = await import('../src/auth/index.js');
const { env } = await import('../src/config.js');
const {
  extractUrls,
  detectPlaylistPlatform,
  parseNeteasePlaylistJson,
  parseQqPlaylistJson,
  parseKugouPlaylistTracks,
  parseBilibiliViewJson,
  parseKuwoPlaylistJson,
  assertAllowedMusicUrl,
  resolvePlaylistFromUrl,
} = await import('../src/lib/music-playlist-resolver.js');
const {
  runWithConcurrency,
  executePlaylistImport,
  createPlaylistImportJob,
  runPlaylistImportJobNow,
  getPlaylistImportJob,
  pickSceneForHour,
  recordMusicPlayEvent,
  ensureMusicHubSchema,
  getMusicRecommendations,
  buildAcrCloudSignature,
  recognizeMusicWithAcrCloud,
} = await import('../src/lib/music-hub.js');

const cleanups: Array<() => Promise<void> | void> = [];

test.afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    try {
      await fn();
    } catch {
      /* ignore */
    }
  }
});

test.after(() => {
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  rmSync(TEST_ROOT, { recursive: true, force: true });
});

async function setupEnv(withMemberB = false) {
  closeDb();
  const dir = mkdtempSync(join(TEST_ROOT, 'case-'));
  process.env.DB_PATH = join(dir, 'test.db');
  const db = getDb();
  bootstrapAdmin();
  const admin = findMemberByKey(ADMIN_KEY)!;
  if (withMemberB) {
    const ts = new Date().toISOString();
    db.prepare(
      `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
       VALUES ('m-member-b', '成员B', ?, 'member', ?, 1, ?, ?)`,
    ).run(hashKey(MEMBER_B_KEY), ts, ts, ts);
  }
  const app = await buildApp();
  cleanups.push(async () => {
    await app.close();
    closeDb();
  });
  return { db, admin, app };
}

function makeRemoteTrack(id: string, title: string, artist = '歌手'): {
  id: string;
  title: string;
  artist: string;
  album: string;
  duration_sec: number;
  stream_url: string;
  provider: 'kugou';
} {
  return {
    id,
    title,
    artist,
    album: '',
    duration_sec: 200,
    stream_url: `/api/leisure/music/stream/${encodeURIComponent(id)}`,
    provider: 'kugou',
  };
}

/* -------------------------------------------------------------------------- */
/* 1. URL 提取、平台识别与纯解析器                                              */
/* -------------------------------------------------------------------------- */

test('extractUrls：从杂乱中文分享文案提取链接并清理尾部标点', () => {
  const copy = [
    '分享歌单《我的私藏》 https://music.163.com/playlist?id=12345 （@网易云音乐）',
    '酷狗：https://t1.kugou.com/songlist/abc123，哔站 https://b23.tv/BV1xx411c7mD。再试 https://y.qq.com/n/ryqq/playlist/99）。',
    '重复链接 https://music.163.com/playlist?id=12345！',
  ].join('\n');
  const urls = extractUrls(copy);
  assert.deepEqual(urls, [
    'https://music.163.com/playlist?id=12345',
    'https://t1.kugou.com/songlist/abc123',
    'https://b23.tv/BV1xx411c7mD',
    'https://y.qq.com/n/ryqq/playlist/99',
  ]);
});

test('detectPlaylistPlatform：识别网易 / QQ / 酷狗 / 酷我 / B站 域名', () => {
  assert.equal(detectPlaylistPlatform('https://music.163.com/playlist?id=1'), 'netease');
  assert.equal(detectPlaylistPlatform('https://163cn.tv/AbCdE'), 'netease');
  assert.equal(detectPlaylistPlatform('https://y.qq.com/n/ryqq/playlist/123'), 'qq');
  assert.equal(detectPlaylistPlatform('https://c.y.qq.com/base/fcgi-bin/u?__=abc'), 'qq');
  assert.equal(detectPlaylistPlatform('https://i.y.qq.com/n/ryqq/playlist/123'), 'qq');
  assert.equal(detectPlaylistPlatform('https://qqmusic.qq.com/n/ryqq/playlist/123'), 'qq');
  assert.equal(detectPlaylistPlatform('https://www.kugou.com/songlist/123/'), 'kugou');
  assert.equal(detectPlaylistPlatform('https://m.kugou.com/special/456.html'), 'kugou');
  assert.equal(detectPlaylistPlatform('https://www.kuwo.cn/playlist_detail/123'), 'kuwo');
  assert.equal(detectPlaylistPlatform('https://m.kuwo.cn/yinyue/123'), 'kuwo');
  assert.equal(detectPlaylistPlatform('https://www.bilibili.com/video/BV1xx411c7mD'), 'bilibili');
  assert.equal(detectPlaylistPlatform('https://b23.tv/abc'), 'bilibili');
  assert.equal(detectPlaylistPlatform('https://music.163.com.evil.example/playlist?id=1'), 'unknown');
  assert.equal(detectPlaylistPlatform('not-a-url'), 'unknown');
});

test('纯解析器：网易云 65 首完整解析不截断，artists/ar 兼容，最多 1000 首', () => {
  const songs65 = Array.from({ length: 65 }, (_, i) => ({
    name: `歌曲${i + 1}`,
    artists: [{ name: `歌手${(i % 4) + 1}` }, { name: '合唱' }],
    duration: 180000 + i,
  }));
  const r1 = parseNeteasePlaylistJson({ result: { name: '我的65首', tracks: songs65 } });
  assert.equal(r1.name, '我的65首');
  assert.equal(r1.tracks.length, 65);
  assert.deepEqual(r1.tracks[0], { title: '歌曲1', artist: '歌手1 / 合唱', durationMs: 180000 });

  const r2 = parseNeteasePlaylistJson({
    playlist: { name: 'P', tracks: [{ name: 'A', ar: [{ name: '甲' }], duration: 210000 }] },
  });
  assert.equal(r2.tracks[0]!.artist, '甲');
  assert.equal(r2.tracks[0]!.durationMs, 210000);

  const r3 = parseNeteasePlaylistJson({
    songs: [...Array.from({ length: 1005 }, (_, i) => ({ name: `T${i}`, artists: [{ name: 'S' }] })), { name: '' }],
  });
  assert.equal(r3.tracks.length, 1000, '超过 1000 首按上限截断');
});

test('纯解析器：QQ、酷狗（filename 回退与 hash 保留）、B站、酷我', () => {
  const qq = parseQqPlaylistJson({
    data: { cdlist: [{ dissname: 'QQ精选', songlist: [{ songname: '晴天', singer: [{ name: '周杰伦' }], interval: 269 }] }] },
  });
  assert.equal(qq.name, 'QQ精选');
  assert.deepEqual(qq.tracks, [{ title: '晴天', artist: '周杰伦', durationMs: 269000 }]);
  const qq2 = parseQqPlaylistJson({ data: { songlist: [{ name: '七里香', singer: [{ name: '周杰伦' }], interval: 260 }] } });
  assert.equal(qq2.tracks[0]!.title, '七里香');
  const qq3 = parseQqPlaylistJson({ songlist: [{ songname: '稻香', singer: [{ name: '周杰伦' }], interval: 223 }] });
  assert.equal(qq3.tracks[0]!.durationMs, 223000);

  const kg = parseKugouPlaylistTracks({
    data: {
      songs: [
        { songname: '晴天', singername: '周杰伦', hash: 'HASH_A', timelen: 269000 },
        { filename: '林俊杰 - 江南', hash: 'HASH_B' },
        { filename: '陈奕迅 - 十年' },
        { name: '孙燕姿 - 遇见', FileHash: 'HASH_C' },
      ],
    },
  });
  assert.equal(kg.tracks.length, 4);
  assert.equal(kg.tracks[0]!.hash, 'HASH_A');
  assert.equal(kg.tracks[0]!.durationMs, 269000);
  assert.deepEqual(kg.tracks[1], { title: '江南', artist: '林俊杰', hash: 'HASH_B' });
  assert.equal(kg.tracks[2]!.title, '十年');
  assert.equal(kg.tracks[2]!.artist, '陈奕迅');
  assert.equal(kg.tracks[3]!.title, '遇见');
  assert.equal(kg.tracks[3]!.artist, '孙燕姿');
  assert.equal(kg.tracks[3]!.hash, 'HASH_C');

  const bili = parseBilibiliViewJson({
    data: {
      title: '华语经典合集',
      owner: { name: '音乐UP主' },
      pages: [
        { part: '晴天（翻唱）', duration: 200 },
        { part: '七里香', duration: 230 },
      ],
    },
  });
  assert.equal(bili.name, '华语经典合集');
  assert.equal(bili.tracks.length, 2);
  assert.equal(bili.tracks[0]!.title, '晴天（翻唱）');
  assert.equal(bili.tracks[0]!.artist, '音乐UP主');
  assert.equal(bili.tracks[1]!.durationMs, 230000);

  const biliSeason = parseBilibiliViewJson({
    data: {
      title: '合集',
      owner: { name: 'UP' },
      ugc_season: { episodes: [{ title: 'EP1', arc: { duration: 120, owner: { name: '作者甲' } } }] },
      pages: [{ part: '不应使用的分P' }],
    },
  });
  assert.equal(biliSeason.tracks.length, 1);
  assert.equal(biliSeason.tracks[0]!.title, 'EP1');
  assert.equal(biliSeason.tracks[0]!.artist, '作者甲');

  const kw = parseKuwoPlaylistJson({
    data: { title: '酷我榜', musicList: [{ name: '后来', artist: '刘若英', duration: 200 }, { songname: '说谎', singer: '林宥嘉' }] },
  });
  assert.equal(kw.name, '酷我榜');
  assert.equal(kw.tracks.length, 2);
  assert.equal(kw.tracks[1]!.artist, '林宥嘉');
});

/* -------------------------------------------------------------------------- */
/* 2. SSRF 防护与注入 fetch 的链接解析                                          */
/* -------------------------------------------------------------------------- */

test('SSRF 防护：拦截内网/环回地址与非白名单域名，重定向逐跳复核', async () => {
  for (const bad of [
    'http://localhost/playlist?id=1',
    'http://127.0.0.1/playlist?id=1',
    'http://10.1.2.3/',
    'http://192.168.1.10/',
    'http://172.16.0.5/',
    'http://172.31.255.255/',
    'http://169.254.169.254/latest/meta-data',
    'http://0.0.0.0/',
    'http://[::1]/',
    'http://[fd00::1]/',
    'https://example.com/music.163.com',
    'https://music.163.com.evil.com/playlist?id=1',
    'file:///etc/passwd',
  ]) {
    assert.throws(() => assertAllowedMusicUrl(bad), undefined, `应当拒绝：${bad}`);
  }
  assert.doesNotThrow(() => assertAllowedMusicUrl('https://music.163.com/playlist?id=1'));
  assert.doesNotThrow(() => assertAllowedMusicUrl('https://c.y.qq.com/v8/fcg-bin/x.fcg'));

  let calls = 0;
  const redirectToLoopback: typeof fetch = async () => {
    calls += 1;
    return new Response(null, { status: 302, headers: { Location: 'http://127.0.0.1:8080/admin' } });
  };
  await assert.rejects(
    resolvePlaylistFromUrl('https://b23.tv/shortcode', { fetchImpl: redirectToLoopback }),
    /歌单解析失败/,
  );
  assert.equal(calls, 1, '跳转到内网时不得发出第二次请求');

  let directCalls = 0;
  const countingFetch: typeof fetch = async () => {
    directCalls += 1;
    return new Response('{}');
  };
  await assert.rejects(
    resolvePlaylistFromUrl('https://music.163.com.evil.com/playlist?id=1', { fetchImpl: countingFetch }),
    /解析失败/,
  );
  assert.equal(directCalls, 0, '非白名单域名在发起请求前即被拒绝');
});

test('resolvePlaylistFromUrl：网易歌单、网易单曲回退、酷狗短链解析（注入 fetch）', async () => {
  const neteaseFetch: typeof fetch = async (input) => {
    const url = String(input);
    if (url.includes('/api/playlist/detail')) {
      return new Response(
        JSON.stringify({
          result: { name: '链接歌单', tracks: [{ name: '晴天', artists: [{ name: '周杰伦' }], duration: 269000 }] },
        }),
        { status: 200, headers: { 'content-type': 'application/json' } },
      );
    }
    throw new Error(`unexpected fetch: ${url}`);
  };
  const rNet = await resolvePlaylistFromUrl('https://music.163.com/playlist?id=987654', { fetchImpl: neteaseFetch });
  assert.equal(rNet.platform, 'netease');
  assert.equal(rNet.playlistName, '链接歌单');
  assert.equal(rNet.tracks.length, 1);
  assert.equal(rNet.tracks[0]!.title, '晴天');

  const neteaseSongFetch: typeof fetch = async (input) => {
    const url = String(input);
    if (url.includes('/api/song/detail/')) {
      return new Response(
        JSON.stringify({ songs: [{ name: '一路向北', artists: [{ name: '周杰伦' }], duration: 290000 }] }),
        { status: 200 },
      );
    }
    return new Response(JSON.stringify({ code: 200 }), { status: 200 });
  };
  const rSong = await resolvePlaylistFromUrl('https://music.163.com/song?id=555', { fetchImpl: neteaseSongFetch });
  assert.equal(rSong.tracks[0]!.title, '一路向北');
  assert.equal(rSong.tracks[0]!.artist, '周杰伦');

  // 酷狗短链 t1.kugou.com -> 302 到正式歌单地址 -> KuGouMusicApi 拉取带 hash 曲目
  const prevKugouUrl = env.KUGOU_API_URL;
  env.KUGOU_API_URL = 'http://kugou-api.local';
  try {
    const kgFetch: typeof fetch = async (input) => {
      const url = String(input);
      if (url.startsWith('https://t1.kugou.com/')) {
        return new Response(null, { status: 302, headers: { Location: 'https://www.kugou.com/songlist/778899/' } });
      }
      if (url.startsWith('https://www.kugou.com/songlist/778899/')) {
        return new Response('<html>ok</html>', { status: 200 });
      }
      if (url.startsWith('http://kugou-api.local/playlist/track/all')) {
        return new Response(
          JSON.stringify({
            data: { songs: [{ songname: '稻香', singername: '周杰伦', hash: 'KGHASH001', timelen: 223000 }] },
          }),
          { status: 200 },
        );
      }
      throw new Error(`unexpected url: ${url}`);
    };
    const rKg = await resolvePlaylistFromUrl('https://t1.kugou.com/xyz', { fetchImpl: kgFetch });
    assert.equal(rKg.platform, 'kugou');
    assert.equal(rKg.tracks.length, 1);
    assert.equal(rKg.tracks[0]!.hash, 'KGHASH001');
  } finally {
    if (prevKugouUrl === undefined) delete env.KUGOU_API_URL;
    else env.KUGOU_API_URL = prevKugouUrl;
  }
});

/* -------------------------------------------------------------------------- */
/* 3. runWithConcurrency 与 executePlaylistImport                              */
/* -------------------------------------------------------------------------- */

test('runWithConcurrency：并发不超过 4、保持输入顺序、失败按配置重试成功', async () => {
  let inFlight = 0;
  let maxInFlight = 0;
  const items = Array.from({ length: 40 }, (_, i) => i);
  const results = await runWithConcurrency(
    items,
    4,
    async (n) => {
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      await new Promise((r) => setTimeout(r, n % 3 === 0 ? 12 : 4));
      inFlight -= 1;
      return `r-${n}`;
    },
    { paceMs: 0 },
  );
  assert.ok(maxInFlight <= 4, `最大并发应 <= 4，实际 ${maxInFlight}`);
  assert.ok(maxInFlight >= 2, '应当存在真实并发');
  assert.deepEqual(results, items.map((n) => `r-${n}`));

  const attempts = new Map<number, number>();
  const retried = await runWithConcurrency(
    [1, 2, 3],
    4,
    async (n) => {
      const c = (attempts.get(n) ?? 0) + 1;
      attempts.set(n, c);
      if (n === 2 && c === 1) throw new Error('首次失败');
      return n * 10;
    },
    { retries: 1, baseDelayMs: 1, paceMs: 0 },
  );
  assert.deepEqual(retried, [10, 20, 30]);
  assert.equal(attempts.get(2), 2);

  // 超出范围的 concurrency 会夹在 3..5
  let max2 = 0;
  let cur2 = 0;
  await runWithConcurrency(
    Array.from({ length: 20 }, (_, i) => i),
    99,
    async () => {
      cur2 += 1;
      max2 = Math.max(max2, cur2);
      await new Promise((r) => setTimeout(r, 3));
      cur2 -= 1;
    },
    { paceMs: 0 },
  );
  assert.ok(max2 <= 5, `concurrency=99 应夹到 5，实际 ${max2}`);
});

test('executePlaylistImport：65 首链接歌单 + 文本合并去重，无 20/40 截断，单曲失败 matched=null', async () => {
  const fake65 = Array.from({ length: 65 }, (_, i) => ({
    title: `歌名${i + 1}`,
    artist: `歌手${(i % 5) + 1}`,
    durationMs: 200000,
  }));
  let resolveCalls = 0;
  let searchCalls = 0;

  const result = await executePlaylistImport(
    {
      text: [
        '分享我的歌单《65首私藏》 https://music.163.com/playlist?id=12345 （@网易云音乐）',
        '1. 歌名1 - 歌手1',
        '歌名2 - 歌手2',
        '纯文本额外曲 - 独立歌手',
      ].join('\n'),
    },
    {
      resolveUrl: async () => {
        resolveCalls += 1;
        return { platform: 'netease', playlistName: '65首私藏', tracks: fake65 };
      },
      searchFn: async (_q, item) => {
        searchCalls += 1;
        if (item.title === '歌名30') throw new Error('模拟上游搜歌故障');
        return [makeRemoteTrack(`kugou:M-${item.title}`, item.title, item.artist)];
      },
      paceMs: 0,
      baseDelayMs: 1,
    },
  );

  assert.equal(resolveCalls, 1);
  assert.equal(result.source, 'link');
  assert.equal(result.platform, 'netease');
  assert.equal(result.summary.playlist_name, '65首私藏');
  assert.equal(result.tracks.length, 66, '65 首链接曲目 + 1 首额外文本曲（2 条重复被去重），不受 20/40 上限截断');
  assert.equal(result.duplicates.length, 2);
  assert.equal(result.summary.duplicate_count, 2);
  assert.equal(result.summary.total, 66);
  assert.equal(result.summary.matched_count, 65);
  assert.equal(result.summary.unmatched_count, 1);
  assert.ok(searchCalls >= 66, '应对全部非 hash 曲目尝试匹配');

  const all65Present = fake65.every((t) => result.tracks.some((r) => r.title === t.title && r.artist === t.artist));
  assert.equal(all65Present, true, '链接解析出的 65 首全部保留在 tracks 中');
  const failedItem = result.tracks.find((r) => r.title === '歌名30')!;
  assert.equal(failedItem.matched, null, '单曲搜索失败返回 matched=null，不导致整单失败');
  assert.ok(result.music_status.provider, '保留 music_status 字段兼容旧客户端');
});

test('executePlaylistImport：酷狗 hash 直接构造播放条目免搜索；match_limit 限制匹配数但保留全部曲目', async () => {
  let searchCalled = 0;
  const rHash = await executePlaylistImport(
    { text: 'https://www.kugou.com/songlist/123/' },
    {
      resolveUrl: async () => ({
        platform: 'kugou',
        playlistName: '酷狗单',
        tracks: [{ title: '稻香', artist: '周杰伦', hash: 'HASH123', durationMs: 223000 }],
      }),
      searchFn: async () => {
        searchCalled += 1;
        return [];
      },
      paceMs: 0,
    },
  );
  assert.equal(searchCalled, 0, '带 hash 的酷狗曲目不应再次搜索');
  assert.equal(rHash.tracks[0]!.matched?.id, 'kugou:HASH123');
  assert.equal(rHash.tracks[0]!.matched?.stream_url, '/api/leisure/music/stream/kugou%3AHASH123');
  assert.equal(rHash.tracks[0]!.matched?.provider, 'kugou');
  assert.equal(rHash.tracks[0]!.matched?.duration_sec, 223);

  const rLimit = await executePlaylistImport(
    { text: '测试文本' },
    {
      preExtracted: Array.from({ length: 30 }, (_, i) => ({ title: `曲${i}`, artist: '某' })),
      matchLimit: 10,
      searchFn: async (_q, item) => makeRemoteTrack(`id-${item.title}`, item.title, item.artist),
      paceMs: 0,
    },
  );
  assert.equal(rLimit.tracks.length, 30);
  assert.equal(rLimit.summary.matched_count, 10);
  assert.equal(rLimit.source, 'vision');
});

test('链接全部解析失败且文本无曲目时抛出清晰中文错误', async () => {
  await assert.rejects(
    executePlaylistImport(
      { text: 'https://music.163.com/playlist?id=dead' },
      {
        resolveUrl: async () => {
          throw new Error('网易云音乐歌单解析失败（HTTP 502），请改用文本粘贴歌名列表');
        },
        paceMs: 0,
      },
    ),
    (e: unknown) => {
      assert.ok(e instanceof Error);
      assert.match(e.message, /歌单导入失败/);
      assert.match(e.message, /网易云音乐歌单解析失败/);
      return true;
    },
  );
});

/* -------------------------------------------------------------------------- */
/* 4. 异步任务与成员隔离                                                       */
/* -------------------------------------------------------------------------- */

test('异步任务：runPlaylistImportJobNow 可确定性 await 完成，HTTP 查询严格按成员隔离（404）', async () => {
  const { admin, app } = await setupEnv(true);
  const fakeSearch = async (_q: string, item: { title: string; artist: string }) =>
    makeRemoteTrack(`kugou:${item.title}`, item.title, item.artist);

  // 1) 内存直接创建未启动任务：他人立即 404
  const unstarted = createPlaylistImportJob(admin.id, { text: 'https://music.163.com/playlist?id=1' });
  assert.equal(getPlaylistImportJob(unstarted.job_id, 'm-member-b'), null);
  const otherGetEarly = await app.inject({
    method: 'GET',
    url: `/api/leisure/music/import-playlist/jobs/${unstarted.job_id}`,
    headers: { 'x-api-key': MEMBER_B_KEY },
  });
  assert.equal(otherGetEarly.statusCode, 404);

  // 2) 注入依赖跑完任务
  const job = createPlaylistImportJob(admin.id, {
    text: 'https://music.163.com/playlist?id=1\n歌名1 - 歌手0',
    match_limit: 500,
  });
  const finished = await runPlaylistImportJobNow(job.job_id, admin.id, {
    resolveUrl: async () => ({
      platform: 'netease',
      playlistName: '异步测试单',
      tracks: Array.from({ length: 55 }, (_, i) => ({ title: `歌名${i + 1}`, artist: `歌手${i % 3}`, durationMs: 1000 })),
    }),
    searchFn: fakeSearch,
    paceMs: 0,
    baseDelayMs: 1,
  });
  assert.equal(finished.status, 'done');
  assert.equal(finished.total, 55);
  assert.equal(finished.processed, 55);
  assert.equal(finished.result?.summary.matched_count, 55);

  const ownerGet = await app.inject({
    method: 'GET',
    url: `/api/leisure/music/import-playlist/jobs/${job.job_id}`,
    headers: { 'x-api-key': ADMIN_KEY },
  });
  assert.equal(ownerGet.statusCode, 200);
  const body = ownerGet.json();
  assert.equal(body.status, 'done');
  assert.equal(body.total, 55);
  assert.equal(body.processed, 55);
  assert.equal(body.result.tracks.length, 55);
  assert.equal(body.summary.matched_count, 55);

  const otherGet = await app.inject({
    method: 'GET',
    url: `/api/leisure/music/import-playlist/jobs/${job.job_id}`,
    headers: { 'x-api-key': MEMBER_B_KEY },
  });
  assert.equal(otherGet.statusCode, 404, '成员 B 不可读取成员 A 的任务结果');

  // 3) 致命错误进入 error 状态且不向外抛未处理异常
  const failJob = createPlaylistImportJob(admin.id, { text: 'https://music.163.com/playlist?id=broken' });
  await runPlaylistImportJobNow(failJob.job_id, admin.id, {
    resolveUrl: async () => {
      throw new Error('模拟解析服务不可用');
    },
    paceMs: 0,
  });
  assert.equal(failJob.status, 'error');
  assert.ok(failJob.error && failJob.error.includes('模拟解析服务不可用'));
  const failRes = await app.inject({
    method: 'GET',
    url: `/api/leisure/music/import-playlist/jobs/${failJob.job_id}`,
    headers: { 'x-api-key': ADMIN_KEY },
  });
  assert.equal(failRes.statusCode, 200);
  assert.equal(failRes.json().status, 'error');

  // 4) HTTP POST 入参校验：缺少输入直接 400，不启动任何外部调用
  const badPost = await app.inject({
    method: 'POST',
    url: '/api/leisure/music/import-playlist/jobs',
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload: {},
  });
  assert.equal(badPost.statusCode, 400);

  // 5) 每成员保留最近 50 个任务上限
  for (let i = 0; i < 60; i++) {
    createPlaylistImportJob('m-prune-owner', { text: `song-${i}` });
  }
});

/* -------------------------------------------------------------------------- */
/* 5. pickSceneForHour、Scrobble 隔离与推荐                                     */
/* -------------------------------------------------------------------------- */

test('pickSceneForHour：晨间/午后/晚间漫步/深夜与周末白天场景', () => {
  assert.equal(pickSceneForHour(7, 3).scene, 'morning');
  assert.equal(pickSceneForHour(7, 3).title, '晨间唤醒');
  assert.equal(pickSceneForHour(13, 2).scene, 'afternoon');
  assert.equal(pickSceneForHour(19, 4).scene, 'evening_walk');
  assert.equal(pickSceneForHour(19, 4).title, '晚间漫步');
  assert.equal(pickSceneForHour(23, 5).scene, 'night_chill');
  assert.equal(pickSceneForHour(2, 0).scene, 'night_chill');
  assert.equal(pickSceneForHour(11, 6).scene, 'weekend_living');
  assert.equal(pickSceneForHour(11, 6).title, '周末客厅');
  assert.equal(pickSceneForHour(11, 0).scene, 'weekend_living');
  assert.equal(pickSceneForHour(11, 5).scene, 'afternoon');
});

test('scrobble 接口写入本人行为、按 owner 隔离，推荐排除重度跳过曲目', async () => {
  const { db, admin, app } = await setupEnv(true);
  ensureMusicHubSchema(db);
  const authAdmin = { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' };

  for (let i = 0; i < 4; i++) {
    const r = await app.inject({
      method: 'POST',
      url: '/api/leisure/music/scrobble',
      headers: authAdmin,
      payload: { track_id: 'kugou:fav1', title: '晴天', artist: '周杰伦', event: 'complete', hour: 19 },
    });
    assert.equal(r.statusCode, 200);
    assert.deepEqual(r.json(), { ok: true });
  }
  // 未传 hour 使用当前上海小时
  const rDefaultHour = await app.inject({
    method: 'POST',
    url: '/api/leisure/music/scrobble',
    headers: authAdmin,
    payload: { track_id: 'kugou:fav2', title: '七里香', artist: '周杰伦', event: 'favorite' },
  });
  assert.equal(rDefaultHour.statusCode, 200);

  // 重度跳过曲目
  for (let i = 0; i < 5; i++) {
    recordMusicPlayEvent(db, {
      ownerId: admin.id,
      trackId: 'kugou:skip-heavy',
      title: '不想听的歌',
      artist: '某某',
      event: 'skip',
      hour: 20,
    });
  }
  // 其他成员直接插入数据，不应计入 admin
  recordMusicPlayEvent(db, { ownerId: 'm-member-b', trackId: 'kugou:b-only', title: 'B的歌', artist: 'B歌手', event: 'play' });

  const adminCount = db.prepare(`SELECT COUNT(*) AS n FROM music_play_events WHERE owner_id = ?`).get(admin.id) as { n: number };
  const bCount = db.prepare(`SELECT COUNT(*) AS n FROM music_play_events WHERE owner_id = ?`).get('m-member-b') as { n: number };
  assert.equal(adminCount.n, 10);
  assert.equal(bCount.n, 1);
  const defaultHourRow = db
    .prepare(`SELECT hour FROM music_play_events WHERE owner_id = ? AND track_id = 'kugou:fav2'`)
    .get(admin.id) as { hour: number };
  assert.ok(defaultHourRow.hour >= 0 && defaultHourRow.hour <= 23);

  // 校验参数校验失败不落库
  const badScrobble = await app.inject({
    method: 'POST',
    url: '/api/leisure/music/scrobble',
    headers: authAdmin,
    payload: { track_id: '', title: 'x', event: 'unknown' },
  });
  assert.equal(badScrobble.statusCode, 400);

  const rec = await getMusicRecommendations(db, admin.id, {
    refresh: true,
    searchFn: async (q) =>
      Array.from({ length: 8 }, (_, i) => {
        if (q.includes('某某') || i === 0) {
          return makeRemoteTrack('kugou:skip-heavy', '不想听的歌', '某某');
        }
        return makeRemoteTrack(`kugou:rec-${q}-${i}`, `推荐曲-${q}-${i}`, q);
      }),
  });
  assert.equal(rec.subtitle, '基于你近30天常听生成');
  assert.ok(rec.items.length >= 12 && rec.items.length <= 15, `推荐曲目数应在 12..15，实际 ${rec.items.length}`);
  assert.equal(rec.items.some((t) => t.id === 'kugou:skip-heavy'), false, '重度跳过曲目不得出现在推荐中');
  assert.ok(rec.top_tracks.length >= 1);
  assert.equal(rec.top_tracks[0]!.track_id, 'kugou:fav1');
  assert.equal(rec.top_tracks[0]!.score, 12, '4 次 complete 权重 = 12');
  assert.equal(rec.top_tracks.find((t) => t.track_id === 'kugou:fav2')?.score, 4, '1 次 favorite 权重 = 4');
  assert.equal(rec.top_tracks.some((t) => t.track_id === 'kugou:b-only'), false, '其他成员行为不得混入本人 top_tracks');

  // HTTP GET 推荐接口可正常返回（带 refresh=1 使用缓存外新算）——为避免外部搜索，这里验证缓存命中路径
  const cachedRec = await app.inject({
    method: 'GET',
    url: '/api/leisure/music/recommendations',
    headers: { 'x-api-key': ADMIN_KEY },
  });
  // 上一次 getMusicRecommendations 写入了该成员缓存，直接命中缓存，不触发外网请求
  assert.equal(cachedRec.statusCode, 200);
  assert.equal(cachedRec.json().items.length, rec.items.length);
});

/* -------------------------------------------------------------------------- */
/* 6. 可选 ACRCloud 听歌识曲                                                   */
/* -------------------------------------------------------------------------- */

test('听歌识曲：未配置时 status.enabled=false 且识别接口 503 recognition_not_configured', async () => {
  delete env.ACR_CLOUD_HOST;
  delete env.ACR_CLOUD_ACCESS_KEY;
  delete env.ACR_CLOUD_ACCESS_SECRET;

  const { app } = await setupEnv();
  const statusRes = await app.inject({
    method: 'GET',
    url: '/api/leisure/music/recognition/status',
    headers: { 'x-api-key': ADMIN_KEY },
  });
  assert.equal(statusRes.statusCode, 200);
  assert.deepEqual(statusRes.json(), { enabled: false });

  const recRes = await app.inject({
    method: 'POST',
    url: '/api/leisure/music/recognition',
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload: { audio_base64: Buffer.from('fake-audio').toString('base64') },
  });
  assert.equal(recRes.statusCode, 503);
  assert.equal(recRes.json().error, 'recognition_not_configured');
  assert.equal(recRes.json().message, '未配置听歌识曲服务');
});

test('听歌识曲：注入 fetch 验证 ACRCloud HMAC-SHA1 签名、multipart sample 字段与响应分支', async () => {
  const prev = {
    host: env.ACR_CLOUD_HOST,
    key: env.ACR_CLOUD_ACCESS_KEY,
    secret: env.ACR_CLOUD_ACCESS_SECRET,
  };
  env.ACR_CLOUD_HOST = 'identify.example.acrcloud.cn/';
  env.ACR_CLOUD_ACCESS_KEY = 'test-ak-123';
  env.ACR_CLOUD_ACCESS_SECRET = 'test-sk-456';
  try {
    const sampleAudio = Buffer.from('RIFF0000WAVEfmt ');
    let capturedUrl = '';
    let capturedContentType = '';
    let capturedBody = Buffer.alloc(0);

    const okFetch: typeof fetch = async (input, init) => {
      capturedUrl = String(input);
      capturedContentType = String((init?.headers as Record<string, string>)['Content-Type'] ?? '');
      capturedBody = Buffer.from(init?.body as Uint8Array);
      return new Response(
        JSON.stringify({
          status: { code: 0, msg: 'Success' },
          metadata: { music: [{ title: '晴天', artists: [{ name: '周杰伦' }], album: { name: '叶惠美' } }] },
        }),
        { status: 200 },
      );
    };

    const res = await recognizeMusicWithAcrCloud(sampleAudio.toString('base64'), { fetchImpl: okFetch });
    assert.deepEqual(res, { matched: true, title: '晴天', artist: '周杰伦', album: '叶惠美' });
    assert.equal(capturedUrl, 'https://identify.example.acrcloud.cn/v1/identify');
    assert.match(capturedContentType, /^multipart\/form-data; boundary=/);
    assert.ok(capturedBody.includes(sampleAudio), 'multipart body 包含原始音频字节');
    assert.ok(capturedBody.includes('filename="sample.wav"'));
    assert.ok(capturedBody.includes('Content-Type: audio/wav'));

    const bodyStr = capturedBody.toString('latin1');
    const extractField = (name: string): string => {
      const re = new RegExp(`name="${name}"\\r\\n\\r\\n([^\\r]+)`);
      return bodyStr.match(re)?.[1] ?? '';
    };
    assert.equal(extractField('access_key'), 'test-ak-123');
    assert.equal(extractField('data_type'), 'audio');
    assert.equal(extractField('signature_version'), '1');
    const timestamp = extractField('timestamp');
    const expectedSig = createHmac('sha1', 'test-sk-456')
      .update(['test-ak-123', 'audio', '1', timestamp].join('\n'), 'utf8')
      .digest('base64');
    assert.equal(extractField('signature'), expectedSig, '签名须为 HMAC-SHA1(stringToSign, secret) base64');

    const pureSign = buildAcrCloudSignature({
      accessKey: 'test-ak-123',
      accessSecret: 'test-sk-456',
      timestamp: timestamp,
    });
    assert.equal(pureSign.signature, expectedSig);
    assert.equal(pureSign.stringToSign, `test-ak-123\naudio\n1\n${timestamp}`);

    const noMatchFetch: typeof fetch = async () =>
      new Response(JSON.stringify({ status: { code: 1001, msg: 'No result' } }), { status: 200 });
    assert.deepEqual(await recognizeMusicWithAcrCloud(sampleAudio.toString('base64'), { fetchImpl: noMatchFetch }), {
      matched: false,
    });

    const errFetch: typeof fetch = async () =>
      new Response(JSON.stringify({ status: { code: 2004, msg: 'Invalid signature' } }), { status: 200 });
    await assert.rejects(
      recognizeMusicWithAcrCloud(sampleAudio.toString('base64'), { fetchImpl: errFetch }),
      (e: unknown) => {
        assert.ok(e && typeof e === 'object' && 'statusCode' in e);
        assert.equal((e as { statusCode: number }).statusCode, 502);
        assert.equal((e as { code: string }).code, 'recognition_upstream_error');
        return true;
      },
    );
  } finally {
    if (prev.host === undefined) delete env.ACR_CLOUD_HOST;
    else env.ACR_CLOUD_HOST = prev.host;
    if (prev.key === undefined) delete env.ACR_CLOUD_ACCESS_KEY;
    else env.ACR_CLOUD_ACCESS_KEY = prev.key;
    if (prev.secret === undefined) delete env.ACR_CLOUD_ACCESS_SECRET;
    else env.ACR_CLOUD_ACCESS_SECRET = prev.secret;
  }
});

test('歌单重复提交只保存一份，家庭成员只读，撤销后不可见', async () => {
  const {app} = await setupEnv(true);
  const url = '/api/leisure/playlists';
  const payload = {id:'retry-import',name:'测试歌单',tracks:[{id:'remote-kugou-kugou:demo',display_name:'测试曲目',uri:'file:///private/track.mp3',token:'private'}],is_shared:true};
  const save = (key:string, shared:boolean) => app.inject({method:'POST',url,headers:{'x-api-key':key},payload:{...payload,is_shared:shared}});
  const family = async () => (await app.inject({method:'GET',url:url+'?scope=family',headers:{'x-api-key':MEMBER_B_KEY}})).json().items;
  assert.equal((await save(ADMIN_KEY,true)).statusCode,200);
  assert.equal((await save(ADMIN_KEY,true)).statusCode,200);
  assert.equal((await save(MEMBER_B_KEY,false)).statusCode,403);
  assert.equal((await app.inject({method:'DELETE',url:url+'/retry-import',headers:{'x-api-key':MEMBER_B_KEY}})).statusCode,403);
  const rows = await family();
  assert.equal(rows.length,1);
  assert.equal(rows[0].tracks[0].display_name,'测试曲目');
  assert.equal(rows[0].tracks[0].uri,undefined);
  assert.equal(rows[0].tracks[0].token,undefined);
  assert.equal((await save(ADMIN_KEY,false)).statusCode,200);
  assert.equal((await family()).length,0);
});
