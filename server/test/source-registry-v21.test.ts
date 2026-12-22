/**
 * §10.2 S3/S4：来源注册表 CRUD/导入/试抓/缓存/失败告警/停用跳过、集成适配（Miniflux/FreshRSS/Folo 禁用）、
 * 垂类元数据（未授权 manual_only/unverified）与授权导入（车票/课程/考试/待办 + 预览/确认/去重）。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-sources-v21-'));
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
process.env.LOG_LEVEL = 'error';
process.env.MINIFLUX_URL = 'https://miniflux.example.com';
process.env.MINIFLUX_API_TOKEN = 'mf-token';
process.env.FRESHRSS_URL = 'https://freshrss.example.com';
process.env.FRESHRSS_API_TOKEN = 'fr-token';
process.env.SOURCE_FETCH_TIMEOUT_MS = '500';

const { getDb, closeDb } = await import('../src/db/index.js');
const reg = await import('../src/lib/source-registry.js');
const vertical = await import('../src/lib/vertical-sources.js');
const authImport = await import('../src/lib/authorized-import.js');
const { onEvent } = await import('../src/lib/event-bus.js');

const db = getDb();
const ts = new Date().toISOString();
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
   VALUES ('m1', '甲', 'hash-m1', 'member', ?, 1, ?, ?)`,
).run(ts, ts, ts);

test.after(() => {
  closeDb();
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

const rssXml = (title: string, link: string) =>
  `<?xml version="1.0"?><rss><channel><item><title>${title}</title><link>${link}</link><description>摘要</description><pubDate>Mon, 21 Dec 2026 01:00:00 GMT</pubDate></item><item><title>${title}</title><link>${link}?utm_source=x</link><description>重复</description></item></channel></rss>`;

test('来源 CRUD：按 URL 去重、优先级排序、启停、软删、过期提示；非法类型/私网 URL 拒绝', () => {
  const a = reg.createSource(db, { kind: 'rss', name: '源A', url: 'https://example.com/feed?utm_source=a', priority: 1, category: 'tech' });
  assert.equal(a.duplicate, false);
  const dup = reg.createSource(db, { kind: 'rss', name: '源A2', url: 'https://example.com/feed' });
  assert.equal(dup.duplicate, true);
  assert.equal(dup.existing_id, a.source.id);
  const b = reg.createSource(db, { kind: 'rsshub', name: '源B', url: 'https://example.org/feed', priority: 9 });
  assert.throws(() => reg.createSource(db, { kind: 'rss', name: '坏', url: 'http://127.0.0.1/feed' }), /私网/);
  assert.throws(() => reg.createSource(db, { kind: 'nope' as never, name: '坏', url: 'https://ok.example.com' }), /未知的来源类型/);

  const list = reg.listSources(db, { includeDisabled: true });
  assert.equal(list[0]!.id, b.source.id, '优先级高在前');
  assert.equal(list[0]!.config, null);

  const disabled = reg.updateSource(db, b.source.id, { enabled: false });
  assert.equal(disabled.enabled, 0);
  assert.equal(reg.listSources(db, { includeDisabled: false }).some((s) => s.id === b.source.id), false);
  assert.equal(reg.listEnabledSourcesForMembers(db).some((s) => s.id === b.source.id), false);

  const expired = reg.updateSource(db, a.source.id, { expire_at: '2020-01-01' });
  assert.equal(expired.expired, true);
  assert.equal(reg.listEnabledSourcesForMembers(db).some((s) => s.id === a.source.id), false, '过期来源对成员不可见');
  reg.updateSource(db, a.source.id, { expire_at: null });

  assert.equal(reg.deleteSource(db, b.source.id), true);
  assert.equal(reg.getSourceRow(db, b.source.id), undefined);
});

test('OPML / JSON 导入：dry_run 预览不写入；去重（paylod 内 + 已存在）；实际导入成功', () => {
  const opml = `<?xml version="1.0"?><opml version="2.0"><body>
    <outline text="频道1" title="频道1" xmlUrl="https://feeds.example.com/a.xml" category="news"/>
    <outline text="频道2" xmlUrl="https://feeds.example.com/b.xml?utm_source=x"/>
    <outline text="重复频道" xmlUrl="https://feeds.example.com/a.xml"/>
    <outline text="坏链接" xmlUrl="http://localhost/feed"/>
  </body></opml>`;
  const preview = reg.importSources(db, { opml, dryRun: true });
  assert.equal(preview.preview, true);
  assert.equal(preview.would_import.length, 2);
  assert.equal(preview.duplicates.length, 1);
  assert.equal(preview.errors.length, 1);
  assert.equal(reg.findSourceByUrl(db, 'https://feeds.example.com/a.xml'), undefined, '预览不写入');

  const applied = reg.importSources(db, { opml, defaultKind: 'rss' });
  assert.equal(applied.imported.length, 2);
  const again = reg.importSources(db, { sources: [{ name: '再次', url: 'https://feeds.example.com/a.xml' }] });
  assert.equal(again.imported.length, 0);
  assert.equal(again.duplicates.length, 1);

  const jsonPreview = reg.importSources(db, { sources: [{ name: 'J1', url: 'https://json.example.com/feed', category: 'ai' }], dryRun: true });
  assert.equal(jsonPreview.would_import[0]!.name, 'J1');
});

test('试抓/抓取：成功缓存 last_good 与状态；失败隔离返回 stale 缓存、写 last_error/consecutive_failures 并派发事件；停用来源跳过', async () => {
  const events: Array<{ type: string; payload?: Record<string, unknown> }> = [];
  const off = onEvent((e) => events.push(e));
  const created = reg.createSource(db, { kind: 'rss', name: '可抓源', url: 'https://fetch.example.com/rss' });
  const id = created.source.id;

  const okRes = await reg.fetchSource(db, id, {
    fetchText: async () => rssXml('缓存标题', 'https://fetch.example.com/post/1'),
    nowMs: Date.parse('2026-12-21T00:00:00Z'),
  });
  assert.equal(okRes.ok, true);
  assert.equal(okRes.items.length, 1, '归一化链接/标题去重');
  assert.equal(okRes.stale, false);
  let row = reg.getSourceRow(db, id)!;
  assert.equal(row.last_status, 'ok');
  assert.equal(row.last_item_count, 1);
  assert.ok(row.last_good_json?.includes('缓存标题'));

  const failRes = await reg.fetchSource(db, id, {
    fetchText: async () => {
      throw new Error('upstream 503');
    },
    nowMs: Date.parse('2026-12-21T01:00:00Z'),
  });
  assert.equal(failRes.ok, false);
  assert.equal(failRes.stale, true);
  assert.equal(failRes.from_cache, true);
  assert.equal(failRes.items.length, 1, '失败时保留上次成功缓存');
  assert.ok(failRes.error?.includes('upstream 503'));
  row = reg.getSourceRow(db, id)!;
  assert.equal(row.last_status, 'failed');
  assert.equal(row.consecutive_failures, 1);
  assert.ok(row.last_error?.includes('upstream 503'));
  assert.ok(events.some((e) => e.type === 'source.fetch_failed' && e.payload?.['source_id'] === id));

  // 停用后抓取直接跳过（不抛错、不触网）
  reg.updateSource(db, id, { enabled: false });
  let called = 0;
  const skipped = await reg.fetchSource(db, id, {
    fetchText: async () => {
      called += 1;
      return '';
    },
  });
  assert.equal(skipped.skipped, true);
  assert.equal(skipped.status, 'disabled');
  assert.equal(called, 0);
  off();
});

test('集成适配：Miniflux / FreshRSS（fake fetch）可抓取；Folo 保持禁用占位', async () => {
  const statuses = reg.getIntegrationStatus();
  assert.equal(statuses.find((s) => s.provider === 'miniflux')?.configured, true);
  assert.equal(statuses.find((s) => s.provider === 'freshrss')?.configured, true);
  const folo = statuses.find((s) => s.provider === 'folo')!;
  assert.equal(folo.enabled, false);
  assert.equal(folo.configured, false);

  const mf = reg.createSource(db, { kind: 'integration', name: 'Miniflux', url: 'https://miniflux.example.com', config: { provider: 'miniflux' } });
  const mfFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    assert.ok(String(input).startsWith('https://miniflux.example.com/v1/entries'));
    assert.equal(((init?.headers ?? {}) as Record<string, string>)['X-Auth-Token'], 'mf-token');
    return new Response(
      JSON.stringify({ entries: [{ title: 'Miniflux 文章', url: 'https://mf.example.com/1', published_at: '2026-12-20T08:00:00Z' }] }),
      { status: 200, headers: { 'content-type': 'application/json' } },
    );
  }) as unknown as typeof fetch;
  const mfRes = await reg.fetchSource(db, mf.source.id, { fetchImpl: mfFetch });
  assert.equal(mfRes.ok, true);
  assert.equal(mfRes.items[0]!.title, 'Miniflux 文章');

  const fr = reg.createSource(db, { kind: 'integration', name: 'FreshRSS', url: 'https://freshrss.example.com', config: { provider: 'freshrss' } });
  const frFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    if (url.includes('/reader/api/0/stream/contents')) {
      assert.equal(((init?.headers ?? {}) as Record<string, string>)['Authorization'], 'Bearer fr-token');
      return new Response(
        JSON.stringify({
          items: [{ title: 'FreshRSS 文章', canonical: [{ href: 'https://fr.example.com/1' }], published: 1797782400 }],
        }),
        { status: 200, headers: { 'content-type': 'application/json' } },
      );
    }
    throw new Error(`unexpected url ${url}`);
  }) as unknown as typeof fetch;
  const frRes = await reg.fetchSource(db, fr.source.id, { fetchImpl: frFetch });
  assert.equal(frRes.ok, true);
  assert.equal(frRes.items[0]!.title, 'FreshRSS 文章');
  assert.equal(frRes.items[0]!.link, 'https://fr.example.com/1');

  const fl = reg.createSource(db, { kind: 'integration', name: 'Folo', url: 'https://folo.example.com', config: { provider: 'folo' } });
  const flRes = await reg.fetchSource(db, fl.source.id, { fetchImpl: mfFetch });
  assert.equal(flRes.ok, false);
  assert.ok(flRes.error?.includes('folo_disabled'));
});

test('停用 SearXNG 源：注册表状态为停用 → 搜索层跳过（可传入 disabledProviders）；URL 停用判定', () => {
  const empty = reg.getSearxngRegistryState(db);
  assert.equal(empty.present, false);
  const s = reg.createSource(db, { kind: 'searxng', name: 'SearXNG', url: 'https://searxng.example.com', enabled: false });
  const state = reg.getSearxngRegistryState(db);
  assert.equal(state.present, true);
  assert.equal(state.enabled, false);
  assert.equal(state.url, 'https://searxng.example.com');
  assert.equal(reg.isUrlDisabledInRegistry(db, 'https://searxng.example.com/'), true);
  reg.updateSource(db, s.source.id, { enabled: true });
  const enabled = reg.getSearxngRegistryState(db);
  assert.equal(enabled.enabled, true);
  assert.equal(reg.isUrlDisabledInRegistry(db, 'https://searxng.example.com'), false);
});

test('垂类注册表：天气/油价复用现有模块；汇率/快递/学术/政策/药品未配置显示 manual_only/unverified，不编造接口', async () => {
  const list = vertical.listVerticalSources();
  const ids = list.map((s) => s.id);
  for (const id of ['weather', 'oil', 'fx', 'express', 'academic', 'policy', 'drugs']) assert.ok(ids.includes(id), `缺少垂类 ${id}`);
  for (const s of list) {
    assert.ok(s.authorization && s.cost_note && s.refresh_interval_min >= 0 && s.cache_ttl_min >= 0 && s.expire_policy);
    assert.ok(s.module && s.provider);
  }
  assert.equal(vertical.getVerticalSource('weather')?.configured, true);
  assert.equal(vertical.getVerticalSource('oil')?.configured, true);
  const fx = vertical.getVerticalSource('fx')!;
  assert.equal(fx.configured, false);
  assert.equal(fx.verification_status, 'manual_only');
  const drugs = await vertical.fetchVerticalSource('drugs');
  assert.equal(drugs.skipped, true);
  assert.equal(drugs.verification_status, 'manual_only');
  assert.equal(drugs.items.length, 0);
  const weather = await vertical.fetchVerticalSource('weather');
  assert.equal(weather.skipped, true);
  assert.ok(weather.note.includes('现有天气接口'));
  const unknown = await vertical.fetchVerticalSource('nope');
  assert.equal(unknown.ok, false);
  assert.equal(unknown.verification_status, 'disabled');
});

test('授权导入：车票/课程/考试/待办结构化解析 → 预览（不写入）→ 确认写入 → 重复跳过；截图来源标 unverified', () => {
  const text = [
    'G1234 2026-12-25 08:00 成都东→重庆北 05车12号',
    '课程：高等数学 周二 第1-2节 地点：教A101',
    '考试：高等数学 2026-12-30 09:00 地点：A101',
    '待办：交高数作业 截止2026-12-28',
  ].join('\n');
  const parsed = authImport.parseAuthorizedImportText(text, { nowMs: Date.parse('2026-12-21T00:00:00Z') });
  assert.deepEqual(parsed.map((p) => p.target), ['trips', 'courses', 'exams', 'todos']);
  assert.equal(parsed[0]!.fields['transport_mode'], 'train');
  assert.equal(parsed[0]!.fields['city_name'], '重庆北');
  assert.equal(parsed[1]!.fields['weekday'], 2);
  assert.equal(parsed[2]!.fields['exam_date'], '2026-12-30');
  assert.equal(parsed[3]!.fields['due_date'], '2026-12-28');

  const preview = authImport.previewAuthorizedImport(db, { id: 'm1' }, { text, source: 'email', kind: 'auto', nowMs: Date.parse('2026-12-21T00:00:00Z') });
  assert.equal(preview.preview, true);
  assert.equal(preview.items.length, 4);
  assert.equal(preview.items.every((i) => !i.duplicate), true);
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM trips').get()!.c, 0, '预览不写入');

  const applied = authImport.applyAuthorizedImport(db, { id: 'm1' }, { text, source: 'email', kind: 'auto' }, { nowMs: Date.parse('2026-12-21T00:00:00Z') });
  assert.equal(applied.applied, true);
  assert.equal(applied.created, 4);
  assert.equal(applied.duplicates, 0);
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM trips').get()!.c, 1);
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM courses').get()!.c, 1);
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM exams').get()!.c, 1);
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM todos').get()!.c, 1);

  const again = authImport.applyAuthorizedImport(db, { id: 'm1' }, { text, source: 'email', kind: 'auto' });
  assert.equal(again.created, 0);
  assert.equal(again.duplicates, 4, '重复导入跳过');

  // 截图来源仅作为来源标记：无文本时输出 unverified 提示
  const shot = authImport.previewAuthorizedImport(db, { id: 'm1' }, { text: '', source: 'screenshot', kind: 'auto' });
  assert.equal(shot.items.length, 0);
  assert.ok(shot.warnings.some((w) => w.includes('截图')));
  assert.throws(() => authImport.applyAuthorizedImport(db, { id: 'm1' }, { text: '', source: 'screenshot' }), /nothing_to_import|未识别/);
});
