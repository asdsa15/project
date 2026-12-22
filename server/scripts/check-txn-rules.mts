/**
 * LifeOS v16 批次 0.8 · 记账轻量规则（txn-rules）端到端验收脚本（离线，只用临时 SQLite）
 *
 * 覆盖：纯函数匹配（NFKC/大小写/空白/中文/字面量/优先级/启用/字段映射）、
 *      CRUD、20 条上限与删除释放、owner 隔离、非法输入、试用端点、
 *      apply（dry-run 不写 / 只补空分类 / 不覆盖已分类 / 不碰 transfer、已删、他人交易 / 幂等）、
 *      新交易自动分类（PUT /api/transactions、POST /api/transactions/sync、CSV 导入）。
 *
 * 运行（cwd = server）：  npx tsx scripts/check-txn-rules.mts
 */
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-txn-rules-'));
process.env['DB_PATH'] = join(tmpDir, 'rules.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-txn-rules-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}
globalThis.fetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const rules = await import('../src/lib/txn-rules.js');

type Json = Record<string, any>;

// ---- 极简测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
const sha256 = (s: string): string => createHash('sha256').update(s, 'utf8').digest('hex');

try {
  // =========================================================================
  section('1. 纯函数：归一化、包含匹配、优先级、启用、字段映射');
  // =========================================================================
  await check('normalizeMatchText：NFKC + 小写 + 折叠空白（含全角空格/制表/换行）+ 去首尾空白', () => {
    assert.equal(rules.normalizeMatchText('  ＳＴＡＲＢＵＣＫＳ　ＣＯＦＦＥＥ  '), 'starbucks coffee');
    assert.equal(rules.normalizeMatchText('Ａ\u3000Ｂ\t\n  C'), 'a b c');
    assert.equal(rules.normalizeMatchText(null), '');
    assert.equal(rules.normalizeMatchText(undefined), '');
    assert.equal(rules.normalizeMatchText(123), '123');
  });

  await check('applyRulesToText：priority 降序取第一条 enabled 命中；disabled 被跳过；不修改入参数组', () => {
    const list = [
      { id: 'low', keyword: '星巴克', category: '餐饮·咖啡', priority: 50, enabled: 1 },
      { id: 'off', keyword: '星巴克', category: '禁用规则', priority: 300, enabled: 0 },
      { id: 'high', keyword: '星巴克', category: '餐饮', priority: 100, enabled: 1 },
      { id: 'disabled-only', keyword: '美团', category: '外卖', priority: 200, enabled: false },
    ];
    const snapshot = list.map((r) => r.id);
    assert.equal(rules.applyRulesToText({ counterparty: '星巴克咖啡（国贸店）' }, list)?.id, 'high');
    assert.equal(rules.applyRulesToText({ merchant: '星巴克' }, list)?.id, 'high');
    assert.equal(rules.applyRulesToText({ counterparty: '美团外卖' }, list), null);
    assert.deepEqual(list.map((r) => r.id), snapshot, '入参数组顺序不应被修改');
  });

  await check('等优先级：created_at 早者先命中；created_at 相同按输入顺序；enabled 缺省视为启用', () => {
    const list = [
      { id: 'b', keyword: '咖啡', category: 'B', priority: 100, enabled: 1, created_at: '2026-01-02T00:00:00.000Z' },
      { id: 'a', keyword: '咖啡', category: 'A', priority: 100, enabled: 1, created_at: '2026-01-01T00:00:00.000Z' },
    ];
    assert.equal(rules.applyRulesToText({ note: '咖啡' }, list)?.id, 'a');
    const same = [
      { id: 'first', keyword: '咖啡', category: '1', priority: 100, enabled: 1, created_at: '2026-01-01T00:00:00.000Z' },
      { id: 'second', keyword: '咖啡', category: '2', priority: 100, enabled: 1, created_at: '2026-01-01T00:00:00.000Z' },
    ];
    assert.equal(rules.applyRulesToText({ note: '咖啡' }, same)?.id, 'first');
    assert.equal(rules.applyRulesToText({ note: '咖啡' }, [{ id: 'd', keyword: '咖啡', category: 'x' }])?.category, 'x');
  });

  await check('全角/大小写/中文/空白折叠；关键词两侧与内部多空格归一后匹配', () => {
    const list = [
      { id: 'latin', keyword: 'ＳＴＡＲＢＵＣＫＳ', category: '咖啡', priority: 130, enabled: 1 },
      { id: 'space', keyword: '瑞幸   咖啡', category: '瑞幸', priority: 100, enabled: 1, match_field: 'note' },
      { id: 'cn', keyword: '星巴克', category: '咖啡', priority: 50, enabled: 1 },
    ];
    assert.equal(rules.applyRulesToText({ counterparty: 'Starbucks' }, list)?.id, 'latin');
    assert.equal(rules.applyRulesToText({ note: 'Luckin  瑞幸　咖啡  门店' }, list)?.id, 'space');
    assert.equal(rules.applyRulesToText({ note: '瑞幸咖啡' }, list), null, '关键词内部单空格要求文本中也存在空白边界');
    assert.equal(rules.applyRulesToText({ merchant: '星巴克' }, list)?.id, 'cn');
  });

  await check('字面量包含：正则元字符按普通字符处理；空关键词永不命中', () => {
    const list = [{ id: 're', keyword: 'a.*b', category: '字面量', priority: 100, enabled: 1, match_field: 'note' }];
    assert.equal(rules.applyRulesToText({ note: '前缀 a.*b 后缀' }, list)?.id, 're');
    assert.equal(rules.applyRulesToText({ note: 'aXXb' }, list), null, '不得把 .* 当正则');
    assert.equal(rules.applyRulesToText({ note: 'aXXb' }, [{ id: 'x', keyword: '   ', category: 'x', enabled: 1 }]), null);
  });

  await check('字段映射：match_field=merchant 无显式 merchant 时回退为 counterparty+note；note/category 字段隔离', () => {
    const merchant = [{ id: 'm', keyword: '瑞幸 生椰', category: '咖啡', priority: 100, enabled: 1 }];
    assert.equal(rules.applyRulesToText({ counterparty: '瑞幸', note: '生椰拿铁' }, merchant)?.id, 'm');
    const noteOnly = [{ id: 'n', keyword: '滴滴', category: '打车', priority: 100, enabled: 1, match_field: 'note' }];
    assert.equal(rules.applyRulesToText({ counterparty: '滴滴', note: null }, noteOnly), null);
    assert.equal(rules.applyRulesToText({ counterparty: 'x', note: '去滴滴打车' }, noteOnly)?.id, 'n');
    const merchantOnly = [{ id: 'mm', keyword: '滴滴', category: '打车', priority: 100, enabled: 1 }];
    assert.equal(rules.applyRulesToText({ counterparty: 'x', note: '去滴滴打车' }, merchantOnly)?.id, 'mm', 'merchant 规则匹配派生文本 对方+备注');
    const cat = [{ id: 'c', keyword: '餐饮', category: '美食', priority: 100, enabled: 1, match_field: 'category' }];
    assert.equal(rules.applyRulesToText({ category: '餐饮·咖啡' }, cat)?.id, 'c');
    assert.equal(rules.applyRulesToText({ counterparty: '餐饮', category: null }, cat), null);
  });

  // =========================================================================
  section('2. HTTP：鉴权、初始列表、非法输入');
  // =========================================================================
  const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY']!;
  const ADMIN: Record<string, string> = { 'x-api-key': ADMIN_KEY };
  const SECOND_KEY = 'second-member-key-for-txn-rules-check-0123456789abcdef';
  const SECOND: Record<string, string> = { 'x-api-key': SECOND_KEY };
  bootstrapAdmin();
  const app = await buildApp();
  const db = getDb();
  const ts = nowIso();
  const ADMIN_ID = (db.prepare(`SELECT id FROM members WHERE role = 'admin' ORDER BY created_at ASC LIMIT 1`).get() as Json)['id'] as string;
  assert.ok(ADMIN_ID.length > 0, 'admin member must exist after bootstrapAdmin');
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`,
  ).run('m-second', '第二位成员', sha256(SECOND_KEY), ts, ts, ts);
  const B_ID = 'm-second';

  async function api(
    method: 'GET' | 'POST' | 'DELETE' | 'PUT' | 'PATCH',
    url: string,
    payload?: unknown,
    headers: Record<string, string> = ADMIN,
  ): Promise<{ status: number; body: Json; raw: string }> {
    const res = await app.inject({ method, url, headers, ...(payload === undefined ? {} : { payload: payload as Json }) });
    let body: Json = {};
    try {
      body = res.json() as Json;
    } catch {
      body = { raw: res.body };
    }
    return { status: res.statusCode, body, raw: res.body };
  }

  await check('未认证 GET/POST → 401', async () => {
    assert.equal((await api('GET', '/api/txn-rules', undefined, {})).status, 401);
    assert.equal((await api('POST', '/api/txn-rules', { keyword: 'a', category: 'b' }, {})).status, 401);
  });

  await check('初始列表：{rules: [], count: 0, limit: 20}', async () => {
    const r = await api('GET', '/api/txn-rules');
    assert.equal(r.status, 200, r.raw);
    assert.deepEqual(r.body, { rules: [], count: 0, limit: 20 });
  });

  await check('非法输入 → 400 invalid_rule 中文 message，且不占额度', async () => {
    const bad: Array<[string, unknown, string]> = [
      ['空对象', {}, '关键词必填'],
      ['关键词全空白', { keyword: '   ', category: '餐饮' }, '关键词不能为空'],
      ['关键词 51 字符', { keyword: '字'.repeat(51), category: '餐饮' }, '关键词不能超过 50'],
      ['关键词非字符串', { keyword: 123, category: '餐饮' }, '关键词必须是字符串'],
      ['分类缺失', { keyword: '星巴克' }, '分类必填'],
      ['分类全空白', { keyword: '星巴克', category: '\u3000 ' }, '分类不能为空'],
      ['分类 31 字符', { keyword: '星巴克', category: '类'.repeat(31) }, '分类不能超过 30'],
      ['match_field 非法', { keyword: '星巴克', category: '餐饮', match_field: 'regex' }, '匹配字段只能是'],
      ['priority 负数', { keyword: '星巴克', category: '餐饮', priority: -1 }, '优先级不能小于 0'],
      ['priority 小数', { keyword: '星巴克', category: '餐饮', priority: 1.5 }, '优先级必须是整数'],
      ['priority 字符串', { keyword: '星巴克', category: '餐饮', priority: '100' }, '优先级必须是数字'],
      ['priority 超上限', { keyword: '星巴克', category: '餐饮', priority: 100001 }, '优先级不能超过'],
      ['enabled=2', { keyword: '星巴克', category: '餐饮', enabled: 2 }, '启用状态只能是'],
      ['name 41 字符', { keyword: '星巴克', category: '餐饮', name: '名'.repeat(41) }, '规则名称不能超过 40'],
    ];
    for (const [label, payload, expect] of bad) {
      const r = await api('POST', '/api/txn-rules', payload);
      assert.equal(r.status, 400, `${label}: ${r.raw}`);
      assert.equal(r.body['error'], 'invalid_rule', `${label}: ${r.raw}`);
      assert.ok(String(r.body['message']).includes('参数校验失败'), `${label}: ${r.raw}`);
      assert.ok(String(r.body['message']).includes(expect), `${label}: 期望包含「${expect}」实际 ${r.body['message']}`);
    }
    const arr = await api('POST', '/api/txn-rules', [1, 2]);
    assert.equal(arr.status, 400);
    const list = await api('GET', '/api/txn-rules');
    assert.equal(list.body['count'], 0, '非法创建不得占额度');
  });

  // =========================================================================
  section('3. HTTP：CRUD、部分更新、删除、owner 隔离');
  // =========================================================================
  let tempId = '';
  await check('POST 创建：去首尾空白、默认值（merchant/priority 100/enabled 1/hit_count 0），201', async () => {
    const r = await api('POST', '/api/txn-rules', {
      name: ' 临时规则 ',
      keyword: '  ＴＭＰＫＥＹ  ',
      category: ' 临时分类 ',
      enabled: true,
    });
    assert.equal(r.status, 201, r.raw);
    const rule = r.body['rule'] as Json;
    tempId = rule['id'];
    assert.ok(typeof tempId === 'string' && tempId.length > 0);
    assert.equal(rule['owner_id'], ADMIN_ID);
    assert.equal(rule['name'], '临时规则');
    assert.equal(rule['keyword'], 'ＴＭＰＫＥＹ');
    assert.equal(rule['category'], '临时分类');
    assert.equal(rule['match_field'], 'merchant');
    assert.equal(rule['priority'], 100);
    assert.equal(rule['enabled'], 1);
    assert.equal(rule['hit_count'], 0);
    assert.ok(typeof rule['created_at'] === 'string' && typeof rule['updated_at'] === 'string');
    assert.equal(r.body['count'], 1);
    assert.equal(r.body['limit'], 20);
  });

  await check('PATCH 部分更新 enabled/priority；PUT 也接受部分字段；hit_count 不可被客户端改写', async () => {
    const p1 = await api('PATCH', `/api/txn-rules/${tempId}`, { enabled: 0, hit_count: 999, owner_id: 'hacker' });
    assert.equal(p1.status, 200, p1.raw);
    assert.equal(p1.body['rule']['enabled'], 0);
    assert.equal(p1.body['rule']['hit_count'], 0);
    assert.equal(p1.body['rule']['owner_id'], ADMIN_ID);
    assert.equal(p1.body['rule']['keyword'], 'ＴＭＰＫＥＹ');
    const p2 = await api('PATCH', `/api/txn-rules/${tempId}`, { priority: 300 });
    assert.equal(p2.body['rule']['priority'], 300);
    assert.equal(p2.body['rule']['enabled'], 0, '未提供的字段保持不变');
    const p3 = await api('PUT', `/api/txn-rules/${tempId}`, { keyword: ' 新词 ', category: ' 新分类 ', name: '' });
    assert.equal(p3.status, 200, p3.raw);
    assert.equal(p3.body['rule']['keyword'], '新词');
    assert.equal(p3.body['rule']['category'], '新分类');
    assert.equal(p3.body['rule']['name'], null);
    assert.equal(p3.body['rule']['priority'], 300, 'PUT 为部分更新：未提供字段保持');
    assert.equal(p3.body['rule']['enabled'], 0);
  });

  await check('非法更新：空 patch、空关键词 → 400；不存在/他人规则 → 404 rule_not_found', async () => {
    const e1 = await api('PATCH', `/api/txn-rules/${tempId}`, {});
    assert.equal(e1.status, 400, e1.raw);
    assert.equal(e1.body['error'], 'invalid_rule');
    assert.ok(String(e1.body['message']).includes('至少需要提供一个要更新的字段'));
    const e2 = await api('PATCH', `/api/txn-rules/${tempId}`, { keyword: '   ' });
    assert.equal(e2.status, 400, e2.raw);
    assert.ok(String(e2.body['message']).includes('关键词不能为空'));
    const e3 = await api('PATCH', `/api/txn-rules/${tempId}`, { category: '类'.repeat(31) });
    assert.equal(e3.status, 400, e3.raw);
    const nf = await api('PATCH', '/api/txn-rules/no-such-rule', { enabled: 1 });
    assert.equal(nf.status, 404, nf.raw);
    assert.equal(nf.body['error'], 'rule_not_found');
    const cross = await api('PATCH', `/api/txn-rules/${tempId}`, { keyword: '偷改' }, SECOND);
    assert.equal(cross.status, 404, cross.raw);
    assert.equal(cross.body['error'], 'rule_not_found');
    const crossDel = await api('DELETE', `/api/txn-rules/${tempId}`, undefined, SECOND);
    assert.equal(crossDel.status, 404, crossDel.raw);
    const still = await api('GET', '/api/txn-rules');
    assert.equal(still.body['count'], 1);
    assert.equal(still.body['rules'][0]['keyword'], '新词', '他人更新/删除不得生效');
  });

  await check('DELETE 释放额度；重复删除 → 404', async () => {
    const d = await api('DELETE', `/api/txn-rules/${tempId}`);
    assert.equal(d.status, 200, d.raw);
    assert.deepEqual(d.body, { id: tempId, deleted: true, count: 0, limit: 20 });
    const again = await api('DELETE', `/api/txn-rules/${tempId}`);
    assert.equal(again.status, 404);
    assert.equal(again.body['error'], 'rule_not_found');
    const list = await api('GET', '/api/txn-rules');
    assert.deepEqual(list.body, { rules: [], count: 0, limit: 20 });
  });

  // =========================================================================
  section('4. HTTP：规则集、排序、20 条上限、释放、owner 隔离');
  // =========================================================================
  const created: Json[] = [];
  async function createRule(payload: Json, headers: Record<string, string> = ADMIN): Promise<Json> {
    const r = await api('POST', '/api/txn-rules', payload, headers);
    assert.equal(r.status, 201, `create ${JSON.stringify(payload)} → ${r.raw}`);
    return r.body;
  }
  async function seedRule(payload: Json): Promise<Json> {
    const b = await createRule(payload);
    created.push(b['rule'] as Json);
    return b['rule'] as Json;
  }

  let R_STAR: Json, R_DIDI_NOTE: Json, R_DIDI_OFF: Json, R_METRO: Json, R_LATIN: Json, R_LUCKIN: Json;
  await check('创建 6 条业务规则（默认优先级的 3 条按创建顺序排列；禁用规则不参与匹配）', async () => {
    R_STAR = await seedRule({ name: '星巴克', keyword: '星巴克', category: '餐饮·咖啡', priority: 50 });
    R_DIDI_NOTE = await seedRule({ name: '滴滴备注', keyword: '滴滴', category: '交通·打车', priority: 120, match_field: 'note' });
    R_DIDI_OFF = await seedRule({ name: '滴滴禁用', keyword: '滴滴', category: '交通·错误', priority: 200, match_field: 'merchant', enabled: false });
    R_METRO = await seedRule({ keyword: '地铁', category: '交通·地铁' });
    R_LATIN = await seedRule({ keyword: 'ＳＴＡＲＢＵＣＫＳ', category: '餐饮·咖啡', priority: 130 });
    R_LUCKIN = await seedRule({ keyword: '  瑞幸   咖啡 ', category: '餐饮·瑞幸', priority: 100, match_field: 'note' });
    assert.equal(R_DIDI_OFF['enabled'], 0);
    assert.equal(R_LATIN['keyword'], 'ＳＴＡＲＢＵＣＫＳ');
    assert.equal(R_LUCKIN['keyword'], '瑞幸   咖啡', '仅去首尾空白，内部空白在匹配时折叠');
    assert.equal(R_LUCKIN['priority'], 100);
  });

  await check('GET 列表：priority DESC（禁用规则也按优先级列出），同优先级按创建顺序：200(禁用滴滴),130,120,100(地铁),100(瑞幸),50', async () => {
    const r = await api('GET', '/api/txn-rules');
    assert.equal(r.status, 200, r.raw);
    assert.equal(r.body['count'], 6);
    assert.equal(r.body['limit'], 20);
    const ids = (r.body['rules'] as Json[]).map((x) => x['id']);
    assert.deepEqual(ids, [R_DIDI_OFF['id'], R_LATIN['id'], R_DIDI_NOTE['id'], R_METRO['id'], R_LUCKIN['id'], R_STAR['id']]);
  });

  const fillers: Json[] = [];
  await check('20 条上限（含 disabled）：第 20 条成功；第 21 条（即使 disabled）→ 409 rule_limit_reached', async () => {
    for (let i = 0; i < 13; i++) {
      const b = await createRule({ name: `填充${i}`, keyword: `不存在的填充词${String(i).padStart(2, '0')}`, category: '其他', priority: 1 });
      fillers.push(b['rule'] as Json);
      assert.equal(b['count'], 7 + i);
    }
    const twentieth = await createRule({ name: '第20条', keyword: '不存在的第二十条', category: '其他', priority: 1, enabled: 0 });
    assert.equal(twentieth['count'], 20);
    assert.equal(twentieth['limit'], 20);
    fillers.push(twentieth['rule'] as Json);
    const before = await api('GET', '/api/txn-rules');
    assert.equal(before.body['count'], 20);
    const over = await api('POST', '/api/txn-rules', { keyword: '第二十一条', category: '其他', enabled: 0 });
    assert.equal(over.status, 409, over.raw);
    assert.equal(over.body['error'], 'rule_limit_reached');
    assert.ok(String(over.body['message']).includes('最多只能保存 20 条'), over.raw);
    const after = await api('GET', '/api/txn-rules');
    assert.equal(after.body['count'], 20, '被拒绝的创建不得落库');
  });

  let B_RULE: Json | null = null;
  await check('owner 隔离：A 满 20 条不影响 B；B 的列表/更新/删除/试用只作用于自己的规则', async () => {
    const b = await createRule({ keyword: '星巴克', category: 'B的咖啡', priority: 500 }, SECOND);
    assert.equal(b['count'], 1);
    assert.equal(b['limit'], 20);
    B_RULE = b['rule'] as Json;
    assert.equal(B_RULE['owner_id'], B_ID);
    const listB = await api('GET', '/api/txn-rules', undefined, SECOND);
    assert.equal(listB.body['count'], 1);
    assert.deepEqual((listB.body['rules'] as Json[]).map((x) => x['id']), [B_RULE['id']]);
    const aTry = await api('GET', '/api/txn-rules', undefined, ADMIN);
    assert.ok(!(aTry.body['rules'] as Json[]).some((x) => x['id'] === B_RULE!['id']));
    const crossTest = await api('POST', `/api/txn-rules/${B_RULE['id']}/test?sample=${encodeURIComponent('星巴克')}`, undefined, ADMIN);
    assert.equal(crossTest.status, 404, crossTest.raw);
    const crossDelete = await api('DELETE', `/api/txn-rules/${B_RULE['id']}`, undefined, ADMIN);
    assert.equal(crossDelete.status, 404, crossDelete.raw);
  });

  await check('删除一条后释放额度：A 可再创建（count 回到 20），被删规则不能再用', async () => {
    const removed = fillers.shift()!;
    const d = await api('DELETE', `/api/txn-rules/${removed['id']}`);
    assert.equal(d.status, 200, d.raw);
    assert.equal(d.body['count'], 19);
    const recreate = await createRule({ name: '替补', keyword: '不存在的替补词', category: '其他', priority: 1, enabled: 0 });
    assert.equal(recreate['count'], 20);
    fillers.push(recreate['rule'] as Json);
    const over = await api('POST', '/api/txn-rules', { keyword: '又一条', category: '其他' });
    assert.equal(over.status, 409, over.raw);
    assert.equal(over.body['error'], 'rule_limit_reached');
    const testDeleted = await api('POST', `/api/txn-rules/${removed['id']}/test?sample=x`);
    assert.equal(testDeleted.status, 404, testDeleted.raw);
  });

  // =========================================================================
  section('5. HTTP：试用端点 /:id/test');
  // =========================================================================
  await check('试用：全角/大小写归一；空样例/不命中；note 字段内部空白；非本人规则 404', async () => {
    const q = (id: string, sample: string) => `/api/txn-rules/${id}/test?sample=${encodeURIComponent(sample)}`;
    const t1 = await api('POST', q(R_STAR['id'], '  星巴克咖啡（国贸店） '));
    assert.equal(t1.status, 200, t1.raw);
    assert.equal(t1.body['matched'], true);
    assert.equal(t1.body['normalized_sample'], '星巴克咖啡(国贸店)');
    assert.equal(t1.body['rule_id'], R_STAR['id']);
    assert.equal(t1.body['match_field'], 'merchant');
    assert.equal(t1.body['category'], '餐饮·咖啡');
    const t2 = await api('POST', q(R_STAR['id'], '瑞幸咖啡'));
    assert.equal(t2.body['matched'], false);
    const t3 = await api('POST', q(R_STAR['id'], ''));
    assert.equal(t3.status, 200, t3.raw);
    assert.equal(t3.body['matched'], false);
    const t4 = await api('POST', q(R_LATIN['id'], 'starbucks  coffee'));
    assert.equal(t4.body['matched'], true, '全角关键词 ＳＴＡＲＢＵＣＫＳ 归一为 starbucks，匹配 latin 文本');
    const t5 = await api('POST', q(R_LUCKIN['id'], 'Luckin  瑞幸　咖啡  门店'));
    assert.equal(t5.body['matched'], true);
    const t6 = await api('POST', q(R_DIDI_OFF['id'], '滴滴'));
    assert.equal(t6.body['matched'], true, '试用不要求规则启用');
    assert.equal(t6.body['enabled'], 0);
    const t7 = await api('POST', q('no-such-rule', 'x'));
    assert.equal(t7.status, 404, t7.raw);
    const t8 = await api('POST', `/api/txn-rules/${R_STAR['id']}/test`, { sample: '星巴克' });
    assert.equal(t8.body['matched'], true, 'sample 可放 JSON body');
  });

  // =========================================================================
  section('6. HTTP：apply（dry-run / 实写 / 只补空分类 / 不碰他人与已删 / 幂等）');
  // =========================================================================
  interface SeedTxn {
    id?: string;
    category?: string | null;
    note?: string | null;
    counterparty?: string | null;
    kind?: string;
    deleted?: boolean;
    occurred?: string;
  }
  function seedTxn(ownerId: string, f: SeedTxn = {}): string {
    const id = f.id ?? randomUUID();
    const when = f.occurred ?? nowIso();
    db.prepare(
      `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, kind, counterparty, occurred_at, created_at, updated_at, deleted_at)
       VALUES (?, ?, 25, 'expense', ?, 'manual', 'confirmed', ?, ?, ?, ?, ?, ?, ?)`,
    ).run(id, ownerId, f.category === undefined ? null : f.category, f.note ?? null, f.kind ?? 'payment', f.counterparty ?? null, when, when, when, f.deleted ? when : null);
    return id;
  }
  const T: Record<string, string> = {};
  await check('播种交易：A 的 11 条（未分类/空串/空格/已分类/transfer/已删/不命中/全角大小写/备注空白/仅备注规则/禁用规则）+ B 的 2 条', () => {
    T.t1 = seedTxn(ADMIN_ID, { counterparty: '星巴克(国贸店)', note: '拿铁', occurred: '2026-12-01T10:01:00.000Z' });
    T.t2 = seedTxn(ADMIN_ID, { category: '', counterparty: '滴滴出行', note: '滴滴快车', occurred: '2026-12-01T10:02:00.000Z' });
    T.t3 = seedTxn(ADMIN_ID, { category: '已分类', counterparty: '星巴克', note: '拿铁', occurred: '2026-12-01T10:03:00.000Z' });
    T.t4 = seedTxn(ADMIN_ID, { counterparty: '星巴克', kind: 'transfer', occurred: '2026-12-01T10:04:00.000Z' });
    T.t5 = seedTxn(ADMIN_ID, { counterparty: '星巴克', deleted: true, occurred: '2026-12-01T10:05:00.000Z' });
    T.t6 = seedTxn(ADMIN_ID, { counterparty: '楼下小店', note: '矿泉水', occurred: '2026-12-01T10:06:00.000Z' });
    T.t7 = seedTxn(ADMIN_ID, { counterparty: 'Starbucks', note: null, occurred: '2026-12-01T10:07:00.000Z' });
    T.t8 = seedTxn(ADMIN_ID, { counterparty: 'luckin', note: 'Luckin  瑞幸   咖啡  门店', occurred: '2026-12-01T10:08:00.000Z' });
    T.t9 = seedTxn(ADMIN_ID, { counterparty: 'xx', note: '去滴滴打车', occurred: '2026-12-01T10:09:00.000Z' });
    T.t10 = seedTxn(ADMIN_ID, { counterparty: '滴滴', note: null, occurred: '2026-12-01T10:10:00.000Z' });
    T.t11 = seedTxn(ADMIN_ID, { category: '   ', counterparty: '地铁', note: null, occurred: '2026-12-01T10:11:00.000Z' });
    T.b1 = seedTxn(B_ID, { counterparty: '星巴克', note: null, occurred: '2026-12-01T10:12:00.000Z' });
    T.b2 = seedTxn(B_ID, { counterparty: '地铁', note: null, occurred: '2026-12-01T10:13:00.000Z' });
  });

  const catOf = (id: string): string | null => (db.prepare('SELECT category FROM transactions WHERE id = ?').get(id) as Json)['category'] as string | null;
  const ruleRow = (id: string): Json => db.prepare('SELECT * FROM transaction_rules WHERE id = ?').get(id) as Json;
  const hitOf = (id: string): number => ruleRow(id)['hit_count'] as number;

  // v2.0：可自动分类场景放宽为 payment/transfer/auto_debit（t4 transfer 也进入扫描并按规则命中）
  await check('dry_run=true（query）：scanned 9、matched 7、applied 0、samples 7 条；不写分类、不加 hit_count', async () => {
    const r = await api('POST', '/api/txn-rules/apply?dry_run=true');
    assert.equal(r.status, 200, r.raw);
    assert.equal(r.body['dry_run'], true);
    assert.equal(r.body['scanned'], 9);
    assert.equal(r.body['matched'], 7);
    assert.equal(r.body['applied'], 0);
    const samples = r.body['samples'] as Json[];
    assert.equal(samples.length, 7);
    for (const s of samples) {
      assert.ok(typeof s['transaction_id'] === 'string' && typeof s['rule_id'] === 'string');
      assert.ok(typeof s['keyword'] === 'string' && typeof s['category'] === 'string');
    }
    assert.equal(catOf(T.t1), null, 'dry-run 不得写 transactions');
    assert.equal(catOf(T.t2), '');
    for (const rule of [R_STAR, R_DIDI_NOTE, R_DIDI_OFF, R_METRO, R_LATIN, R_LUCKIN]) {
      assert.equal(hitOf(rule['id']), 0, 'dry-run 不得写 hit_count');
    }
    assert.equal(catOf(T.b1), null);
    const d2 = await api('POST', '/api/txn-rules/apply', { dry_run: true });
    assert.equal(d2.status, 200, d2.raw);
    assert.equal(d2.body['matched'], 7);
    assert.equal(d2.body['applied'], 0);
    const bad = await api('POST', '/api/txn-rules/apply?dry_run=maybe');
    assert.equal(bad.status, 400, bad.raw);
    assert.equal(bad.body['error'], 'invalid_dry_run');
  });

  await check('实际 apply：补 A 的 7 条空分类/解析器猜测交易（含 transfer）；已分类/已删/不命中/他人交易不变；hit_count 精确', async () => {
    const r = await api('POST', '/api/txn-rules/apply?dry_run=false');
    assert.equal(r.status, 200, r.raw);
    assert.equal(r.body['dry_run'], false);
    assert.equal(r.body['scanned'], 9);
    assert.equal(r.body['matched'], 7);
    assert.equal(r.body['applied'], 7);
    assert.equal((r.body['samples'] as Json[]).length, 7);
    assert.equal(catOf(T.t1), '餐饮·咖啡', '星巴克 → priority 50 规则');
    assert.equal(catOf(T.t2), '交通·打车', '空串分类 + note 命中滴滴 → 120 规则');
    assert.equal(catOf(T.t7), '餐饮·咖啡', '全角大写关键词规则命中 Starbucks');
    assert.equal(catOf(T.t8), '餐饮·瑞幸', '关键词内部多空格折叠后命中');
    assert.equal(catOf(T.t9), '交通·打车', 'note 规则');
    assert.equal(catOf(T.t11), '交通·地铁', '纯空白分类视为未分类');
    assert.equal(catOf(T.t3), '已分类', '已分类不得覆盖');
    assert.equal(catOf(T.t4), '餐饮·咖啡', 'v2.0：transfer 空分类同样套用规则');
    assert.equal((db.prepare('SELECT category_source FROM transactions WHERE id = ?').get(T.t4) as Json)['category_source'], 'rule');
    assert.equal(catOf(T.t5), null, '已软删不得触碰');
    const del = (db.prepare('SELECT deleted_at FROM transactions WHERE id = ?').get(T.t5) as Json)['deleted_at'];
    assert.ok(del !== null, '已删交易的 deleted_at 保持');
    assert.equal(catOf(T.t6), null, '不命中保持空分类');
    assert.equal(catOf(T.t10), null, 'note 规则不匹配 counterparty；禁用的 merchant 规则被跳过');
    assert.equal(catOf(T.b1), null, '不得触碰他人交易');
    assert.equal(catOf(T.b2), null);
    assert.equal(hitOf(R_STAR['id']), 2, 't1 + t4 两条命中星巴克规则');
    assert.equal(hitOf(R_DIDI_NOTE['id']), 2);
    assert.equal(hitOf(R_DIDI_OFF['id']), 0, '禁用规则不记命中');
    assert.equal(hitOf(R_METRO['id']), 1);
    assert.equal(hitOf(R_LATIN['id']), 1);
    assert.equal(hitOf(R_LUCKIN['id']), 1);
    for (const f of fillers) assert.equal(hitOf(f['id']), 0);
    assert.equal(hitOf(B_RULE!['id']), 0, 'A 的 apply 不得影响 B 的规则命中数');
    const t6Updated = (db.prepare('SELECT updated_at FROM transactions WHERE id = ?').get(T.t6) as Json)['updated_at'];
    assert.equal(t6Updated, (db.prepare('SELECT created_at FROM transactions WHERE id = ?').get(T.t6) as Json)['created_at'], '未命中交易不应被写');
  });

  await check('幂等：再次 apply → scanned 2、matched 0、applied 0、hit_count 不变、已分类不被改写', async () => {
    const snapshot = db.prepare(`SELECT id, category FROM transactions WHERE owner_id = ? ORDER BY id`).all(ADMIN_ID) as Json[];
    const r = await api('POST', '/api/txn-rules/apply');
    assert.equal(r.status, 200, r.raw);
    assert.deepEqual(r.body, { dry_run: false, scanned: 2, matched: 0, applied: 0, samples: [] });
    assert.deepEqual(db.prepare(`SELECT id, category FROM transactions WHERE owner_id = ? ORDER BY id`).all(ADMIN_ID), snapshot);
    assert.equal(hitOf(R_STAR['id']), 2, 't1 + t4 两条命中星巴克规则');
    assert.equal(hitOf(R_DIDI_NOTE['id']), 2);
  });

  await check('B 自己 apply：只处理 B 的 1 条（星巴克 → B的咖啡），不碰 A 的交易与规则计数', async () => {
    const r = await api('POST', '/api/txn-rules/apply?dry_run=false', undefined, SECOND);
    assert.equal(r.status, 200, r.raw);
    assert.equal(r.body['scanned'], 2);
    assert.equal(r.body['matched'], 1);
    assert.equal(r.body['applied'], 1);
    assert.equal(catOf(T.b1), 'B的咖啡');
    assert.equal(catOf(T.b2), null);
    assert.equal(hitOf(B_RULE!['id']), 1);
    assert.equal(hitOf(R_STAR['id']), 2);
    assert.equal(catOf(T.t1), '餐饮·咖啡');
  });

  // =========================================================================
  section('7. 新交易自动分类：PUT /api/transactions、/sync、CSV 导入');
  // =========================================================================
  const txnRow = (id: string): Json => db.prepare('SELECT * FROM transactions WHERE id = ?').get(id) as Json;

  await check('PUT /api/transactions 新交易未填分类 → 自动补为命中规则分类并 hit_count+1（201）', async () => {
    const beforeStar = hitOf(R_STAR['id']);
    const r = await api('PUT', '/api/transactions', {
      id: 'auto-new-1', amount: 18.5, type: 'expense', occurred_at: '2026-12-02T08:00:00.000Z', counterparty: '星巴克', note: '拿铁',
    });
    assert.equal(r.status, 201, r.raw);
    const row = txnRow('auto-new-1');
    assert.equal(row['category'], '餐饮·咖啡');
    assert.equal(row['owner_id'], ADMIN_ID);
    assert.equal(row['source'], 'manual');
    assert.equal(hitOf(R_STAR['id']), beforeStar + 1);

    const r2 = await api('PUT', '/api/transactions', {
      id: 'auto-new-2', amount: 6, type: 'expense', occurred_at: '2026-12-02T08:01:00.000Z', counterparty: '地铁', category: '',
    });
    assert.equal(r2.status, 201, r2.raw);
    assert.equal(txnRow('auto-new-2')['category'], '交通·地铁');
    assert.equal(hitOf(R_METRO['id']), 2);
  });

  await check('PUT 显式分类不覆盖；非 payment 不套用；禁用规则不生效', async () => {
    const before = hitOf(R_STAR['id']);
    const r1 = await api('PUT', '/api/transactions', {
      id: 'auto-new-3', amount: 20, type: 'expense', occurred_at: '2026-12-02T08:02:00.000Z', counterparty: '星巴克', category: '我的自选',
    });
    assert.equal(r1.status, 201, r1.raw);
    assert.equal(txnRow('auto-new-3')['category'], '我的自选');
    assert.equal(hitOf(R_STAR['id']), before, '显式分类不得计入规则命中');

    // v2.0：transfer 也属于可自动分类场景（规则优先于解析器猜测），空分类时按规则命中
    const r2 = await api('PUT', '/api/transactions', {
      id: 'auto-new-4', amount: 20, type: 'expense', occurred_at: '2026-12-02T08:03:00.000Z', counterparty: '星巴克', kind: 'transfer',
    });
    assert.equal(r2.status, 201, r2.raw);
    assert.equal(txnRow('auto-new-4')['category'], '餐饮·咖啡');
    assert.equal(txnRow('auto-new-4')['category_source'], 'rule');
    assert.equal(hitOf(R_STAR['id']), before + 1, 'transfer 空分类命中规则');

    const beforeOff = hitOf(R_DIDI_OFF['id']);
    const r3 = await api('PUT', '/api/transactions', {
      id: 'auto-new-5', amount: 9, type: 'expense', occurred_at: '2026-12-02T08:04:00.000Z', counterparty: '滴滴', note: null,
    });
    assert.equal(r3.status, 201, r3.raw);
    assert.equal(txnRow('auto-new-5')['category'], null, '仅 counterparty 命中禁用规则 + note 规则不匹配 → 不分类');
    assert.equal(hitOf(R_DIDI_OFF['id']), beforeOff, '禁用规则不记命中');
  });

  await check('PUT 更新未分类交易：备注改为命中词后自动补分类；更新已分类交易不覆盖', async () => {
    const r1 = await api('PUT', '/api/transactions', {
      id: 'auto-new-5', amount: 9, type: 'expense', occurred_at: '2026-12-02T08:04:00.000Z', note: '去滴滴打车',
    });
    assert.ok(r1.status === 200 || r1.status === 201, r1.raw);
    assert.equal(txnRow('auto-new-5')['category'], '交通·打车');
    assert.equal(hitOf(R_DIDI_NOTE['id']), 3);
    const r2 = await api('PUT', '/api/transactions', {
      id: 'auto-new-3', amount: 21, type: 'expense', occurred_at: '2026-12-02T08:02:00.000Z', note: '星巴克 新备注',
    });
    assert.ok(r2.status === 200 || r2.status === 201, r2.raw);
    assert.equal(txnRow('auto-new-3')['category'], '我的自选', '已分类交易更新后仍不得覆盖');
  });

  await check('POST /api/transactions/sync：未填分类的合法行自动分类；显式分类保持；结果 ok:true', async () => {
    const beforeNote = hitOf(R_DIDI_NOTE['id']);
    const r = await api('POST', '/api/transactions/sync', {
      rows: [
        { id: 'sync-rule-1', amount: 12, type: 'expense', occurred_at: '2026-12-02T09:00:00.000Z', note: '滴滴行程' },
        { id: 'sync-rule-2', amount: 13, type: 'expense', occurred_at: '2026-12-02T09:01:00.000Z', note: '滴滴行程', category: '手动分类' },
        { id: 'sync-rule-3', amount: 14, type: 'expense', occurred_at: '2026-12-02T09:02:00.000Z', counterparty: 'Starbucks' },
      ],
    });
    assert.equal(r.status, 200, r.raw);
    const results = r.body['results'] as Json[];
    assert.equal(results.length, 3);
    for (const item of results) assert.equal(item['ok'], true, r.raw);
    assert.equal(txnRow('sync-rule-1')['category'], '交通·打车');
    assert.equal(txnRow('sync-rule-2')['category'], '手动分类');
    assert.equal(txnRow('sync-rule-3')['category'], '餐饮·咖啡');
    assert.equal(hitOf(R_DIDI_NOTE['id']), beforeNote + 1);
    assert.equal(hitOf(R_LATIN['id']), 2);
  });

  await check('PUT 校验失败的交易不写库、不增加命中计数', async () => {
    const before = hitOf(R_STAR['id']);
    const r = await api('PUT', '/api/transactions', { id: 'auto-bad-1', amount: -5, type: 'expense', occurred_at: '2026-12-02T09:10:00.000Z', counterparty: '星巴克' });
    assert.ok(r.status === 400, r.raw);
    assert.equal(db.prepare('SELECT id FROM transactions WHERE id = ?').get('auto-bad-1'), undefined);
    assert.equal(hitOf(R_STAR['id']), before);
  });

  await check('CSV 导入：入账后自动分类（星巴克→餐饮·咖啡；地铁→交通·地铁；不命中保持空），skip 与 payment_events 行为不变', async () => {
    const csv = [
      '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注',
      '2026-12-21 09:00:00,商户消费,星巴克咖啡,拿铁,支出,32.00,零钱,支付成功,4200000101,SH101,',
      '2026-12-21 09:05:00,商户消费,地铁公司,地铁票,支出,4.00,零钱,支付成功,4200000102,SH102,',
      '2026-12-21 09:10:00,商户消费,楼下小店,矿泉水,支出,3.00,零钱,支付成功,4200000103,SH103,',
      '2026-12-21 09:15:00,转账,张三,转账,支出,50.00,零钱,已收钱,4200000104,,',
    ].join('\n');
    const beforeStar = hitOf(R_STAR['id']);
    const beforeMetro = hitOf(R_METRO['id']);
    const r = await api('POST', '/api/transactions/import', { csv });
    assert.equal(r.status, 200, r.raw);
    assert.deepEqual(r.body['errors'], []);
    assert.equal(r.body['imported'], 3, r.raw);
    assert.equal(r.body['skipped'], 0);
    assert.deepEqual(r.body['payment_events'], { created: 1, skipped: 0 });
    const imported = db.prepare(`SELECT * FROM transactions WHERE source = 'import' ORDER BY occurred_at ASC`).all() as Json[];
    assert.equal(imported.length, 3);
    const star = imported.find((x) => x['dedup_hash']?.includes('4200000101'))!;
    const metro = imported.find((x) => x['dedup_hash']?.includes('4200000102'))!;
    const none = imported.find((x) => x['dedup_hash']?.includes('4200000103'))!;
    assert.equal(star['category'], '餐饮·咖啡', JSON.stringify(star));
    assert.equal(metro['category'], '交通·地铁', JSON.stringify(metro));
    assert.equal(none['category'], null, JSON.stringify(none));
    assert.equal(hitOf(R_STAR['id']), beforeStar + 1);
    assert.equal(hitOf(R_METRO['id']), beforeMetro + 1);
    const again = await api('POST', '/api/transactions/import', { csv });
    assert.equal(again.status, 200, again.raw);
    assert.equal(again.body['imported'], 0);
    assert.equal(again.body['skipped'], 3, '重复导入仍按去重跳过');
    assert.equal(hitOf(R_STAR['id']), beforeStar + 1, '跳过的行不得再次自动分类');
  });

  await check('B（非管理员）新交易自动分类使用 B 自己的规则，A 规则命中数不受影响', async () => {
    const beforeStarA = hitOf(R_STAR['id']);
    const beforeB = hitOf(B_RULE!['id']);
    const r = await api('PUT', '/api/transactions', {
      id: 'auto-b-1', amount: 30, type: 'expense', occurred_at: '2026-12-02T10:00:00.000Z', counterparty: '星巴克', note: '拿铁',
    }, SECOND);
    assert.equal(r.status, 201, r.raw);
    const row = txnRow('auto-b-1');
    assert.equal(row['owner_id'], B_ID);
    assert.equal(row['category'], 'B的咖啡');
    assert.equal(hitOf(B_RULE!['id']), beforeB + 1);
    assert.equal(hitOf(R_STAR['id']), beforeStarA);
  });

  // =========================================================================
  section('小结');
  // =========================================================================
  console.log(`\n===== check-txn-rules: ${passed} passed, ${failures.length} failed =====`);
  if (failures.length > 0) {
    for (const f of failures) console.error(`  FAILED  ${f}`);
  }
} finally {
  try {
    await app.close();
  } catch {
    /* ignore */
  }
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  try {
    rmSync(tmpDir, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}
process.exit(failures.length > 0 ? 1 : 0);
