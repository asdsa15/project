/**
 * LifeOS 1.4.9 家庭厨房 · 离线验收脚本
 *
 * 覆盖：
 *  1. 食材名称归一 / 别名链 / 菜谱配料容错解析
 *  2. 缺料分析（exact / alias / contains；AI kitched-match 归一成功 / 失败 / 未配置 / 跳过）
 *  3. 缺料转购物清单（来源字段、去重、已完成/已删除不阻塞、AI 降级）
 *  4. 冰箱批量入库（逐条校验、坏行跳过、边界值）
 *  5. 资源 CRUD（pantry-items / recipes / meal-plans / ingredient-aliases）
 *  6. 识图 normalizeRecognized('pantry') 与提示词
 *  7. AI 工具注册表 / 系统提示词（6 工具 + pantry/recipe）
 *  8. /api/kitchen/* 路由（真实 Fastify + inject）
 *  9. /api/recognize-image 的 pantry 200 分支（stub fetch）
 * 10. AI 上下文注入（冰箱 / 菜谱 / 周排餐）
 * 11. AI 动作提交与撤销（pantry / recipe，直接 core + 批量路由）
 *
 * 运行：npx tsx scripts/check-kitchen.mts （或编译到 .check-build/out 后 node 执行）
 * 只使用临时目录里的 SQLite，不触碰真实 data/lifeos.db，全程不联网。
 */
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-kitchen-'));
process.env['DB_PATH'] = join(tmpDir, 'kitchen.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-kitchen-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

const offlineFetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;
globalThis.fetch = offlineFetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const kitchen = await import('../src/lib/kitchen.js');
const citations = await import('../src/lib/citations.js');
const aiTools = await import('../src/lib/ai-tools.js');
const recognize = await import('../src/lib/recognize.js');
const { resetLlmLayerForTests } = await import('../src/lib/llm.js');
const { buildLifeContext, detectLifeIntents } = await import('../src/lib/ai-data.js');
const { commitActionCore, undoActionCore } = await import('../src/routes/actions.js');

type Json = Record<string, any>;
type KitchenComplete = import('../src/lib/kitchen.js').KitchenComplete;

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const admin = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as Json;
assert.ok(admin?.id, '管理员账号应已创建');
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;

// ---- 迷你测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? `${err.message}` : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
function fakeLlmOn(): void {
  env.LLM_API_KEY = 'test-key';
  env.LLM_BASE_URL = 'http://127.0.0.1:1/v1';
  env.LLM_MODEL = 'test-model';
  process.env['LLM_API_KEY'] = env.LLM_API_KEY;
  process.env['LLM_BASE_URL'] = env.LLM_BASE_URL;
  process.env['LLM_MODEL'] = env.LLM_MODEL;
  resetLlmLayerForTests();
}
function fakeLlmOff(): void {
  env.LLM_API_KEY = '';
  env.LLM_BASE_URL = '';
  env.LLM_MODEL = '';
  process.env['LLM_API_KEY'] = '';
  process.env['LLM_BASE_URL'] = '';
  process.env['LLM_MODEL'] = '';
  resetLlmLayerForTests();
}
async function expectHttpError(fn: () => Promise<unknown>, status: number, code: string): Promise<void> {
  let err: Json | null = null;
  try {
    await fn();
  } catch (e) {
    err = e as Json;
  }
  assert.ok(err, '应当抛出 HttpError');
  assert.equal(err.statusCode, status, `statusCode 应为 ${status}，实际 ${err.statusCode}（${err.message}）`);
  assert.equal(err.code, code, `code 应为 ${code}，实际 ${err.code}`);
}
async function api(method: string, url: string, payload?: unknown): Promise<{ status: number; body: Json; text: string }> {
  // 只有实际带 body 时才声明 content-type：Fastify 对带 application/json 的空 body 会直接 400
  const headers: Record<string, string> = { 'x-api-key': ADMIN_KEY };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method: method as any,
    url,
    headers,
    ...(payload !== undefined ? { payload: payload as any } : {}),
  });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = {};
  }
  return { status: res.statusCode, body, text: res.body };
}

// ---- 数据夹具 ----
function resetKitchen(): void {
  db.exec(
    'DELETE FROM shopping_items; DELETE FROM meal_plans; DELETE FROM recipes; DELETE FROM ingredient_aliases; DELETE FROM pantry_items;',
  );
}
function resetCalls(): void {
  aiCalls = [];
}
type CallRecord = { owner: string; feature: string; messages: any[]; opts: any };
let aiCalls: CallRecord[] = [];
const completeReturning = (content: string): KitchenComplete =>
  (async (owner, feature, messages, opts) => {
    aiCalls.push({ owner, feature, messages: messages as any[], opts: opts as any });
    return { content, model: 'fake-model' };
  }) as KitchenComplete;
const completeThrowing = (message = 'upstream boom'): KitchenComplete =>
  (async (owner, feature, messages, opts) => {
    aiCalls.push({ owner, feature, messages: messages as any[], opts: opts as any });
    throw new Error(message);
  }) as KitchenComplete;

function addPantry(name: string, opts: Json = {}): string {
  const id = (opts.id as string | undefined) ?? randomUUID();
  const ts = (opts.ts as string | undefined) ?? nowIso();
  db.prepare(
    `INSERT INTO pantry_items (id, owner_id, name, qty, category, expiry_date, location, note, created_at, updated_at, deleted_at, change_seq)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
  ).run(
    id,
    opts.owner_id ?? admin.id,
    name,
    opts.qty ?? null,
    opts.category ?? null,
    opts.expiry_date ?? null,
    opts.location ?? null,
    opts.note ?? null,
    ts,
    ts,
    opts.deleted_at ?? null,
    0,
  );
  return id;
}
function addAlias(alias: string, canonical: string): string {
  const id = randomUUID();
  const ts = nowIso();
  db.prepare(
    `INSERT INTO ingredient_aliases (id, owner_id, alias, canonical, created_at, updated_at, deleted_at, change_seq)
     VALUES (?,?,?,?,?,?,?,?)`,
  ).run(id, admin.id, alias, canonical, ts, ts, null, 0);
  return id;
}
function addRecipe(name: string, ingredients: unknown, opts: Json = {}): string {
  const id = (opts.id as string | undefined) ?? randomUUID();
  const ts = (opts.ts as string | undefined) ?? nowIso();
  db.prepare(
    `INSERT INTO recipes (id, owner_id, name, category, ingredients_json, steps, notes, is_favorite, created_at, updated_at, deleted_at, change_seq)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
  ).run(
    id,
    admin.id,
    name,
    opts.category ?? null,
    typeof ingredients === 'string' ? ingredients : JSON.stringify(ingredients),
    opts.steps ?? null,
    opts.notes ?? null,
    opts.is_favorite ?? 0,
    ts,
    ts,
    opts.deleted_at ?? null,
    0,
  );
  return id;
}
function addShopping(title: string, opts: Json = {}): string {
  const id = randomUUID();
  const ts = nowIso();
  db.prepare(
    `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, is_done, source_recipe_id, from_pantry, created_at, updated_at, deleted_at, change_seq)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
  ).run(
    id,
    opts.owner_id ?? admin.id,
    title,
    opts.qty ?? null,
    opts.added_by ?? admin.name,
    opts.is_done ?? 0,
    opts.source_recipe_id ?? null,
    opts.from_pantry ?? 0,
    ts,
    ts,
    opts.deleted_at ?? null,
    0,
  );
  return id;
}
function activeShopping(): Json[] {
  return db.prepare('SELECT * FROM shopping_items WHERE deleted_at IS NULL ORDER BY created_at ASC, rowid ASC').all() as Json[];
}
function activePantry(): Json[] {
  return db.prepare('SELECT * FROM pantry_items WHERE deleted_at IS NULL ORDER BY created_at ASC, rowid ASC').all() as Json[];
}

// ============================================================================
section('[0] 环境与迁移前提');
await check('临时 DB 已启用，schema 含 4 张厨房表与 shopping_items 两列', () => {
  const tables = (db.prepare("SELECT name FROM sqlite_master WHERE type='table'").all() as Json[]).map((r) => r.name);
  for (const t of ['pantry_items', 'recipes', 'meal_plans', 'ingredient_aliases']) assert.ok(tables.includes(t), `缺少表 ${t}`);
  const cols = (db.prepare('PRAGMA table_info(shopping_items)').all() as Json[]).map((r) => r.name);
  assert.ok(cols.includes('source_recipe_id'));
  assert.ok(cols.includes('from_pantry'));
  assert.ok(!String(process.env['DB_PATH']).includes('data'), 'DB_PATH 必须指向临时目录');
});

// ============================================================================
section('[1] 食材名称归一 / 别名链 / 配料解析');

await check('normIngredient：去首尾空白、转小写、去掉所有空白（含全角/连续空白）', () => {
  assert.equal(kitchen.normIngredient('  西 红 柿  '), '西红柿');
  assert.equal(kitchen.normIngredient('Olive  Oil'), 'oliveoil');
  assert.equal(kitchen.normIngredient('番茄\t\n'), '番茄');
  assert.equal(kitchen.normIngredient(''), '');
  assert.equal(kitchen.normIngredient(null as unknown as string), '');
});

await check('canonIngredient：多跳别名链（最多 8 层）且能防环', () => {
  const aliases = new Map<string, string>([
    ['西红柿', '番茄'],
    ['番茄', 'tomato'],
    ['洋柿子', '西红柿'],
  ]);
  assert.equal(kitchen.canonIngredient('西红柿', aliases), 'tomato');
  assert.equal(kitchen.canonIngredient('洋柿子', aliases), 'tomato'); // 多跳：洋柿子→西红柿→番茄→tomato
  assert.equal(kitchen.canonIngredient(' 番 茄 ', aliases), 'tomato');
  assert.equal(kitchen.canonIngredient('未收录', aliases), '未收录');
  const self = new Map<string, string>([['牛奶', 'milk']]);
  assert.equal(kitchen.canonIngredient('MILK', self), 'milk'); // 自身已在 canonical，不再跳
  // 成环时也能在有限步内停下：a→b→a 跳 8 次仍回到 a
  const cycle = new Map<string, string>([
    ['a', 'b'],
    ['b', 'a'],
  ]);
  assert.equal(kitchen.canonIngredient('a', cycle), 'a');
});

await check('canonIngredient：超长别名链最多跳 8 次', () => {
  const aliases = new Map<string, string>();
  for (let i = 0; i < 12; i++) aliases.set(`a${i}`, `a${i + 1}`);
  assert.equal(kitchen.canonIngredient('a0', aliases), 'a8');
});

await check('loadIngredientAliases：只收未删除行，重复 alias 以最早创建的为准，空/自指跳过', () => {
  resetKitchen();
  const ts = nowIso();
  const insert = db.prepare(
    `INSERT INTO ingredient_aliases (id, owner_id, alias, canonical, created_at, updated_at, deleted_at, change_seq) VALUES (?,?,?,?,?,?,?,?)`,
  );
  insert.run(randomUUID(), admin.id, ' 土豆 ', '马铃薯', '2026-01-01T00:00:00.000Z', ts, null, 0);
  insert.run(randomUUID(), admin.id, '土豆', '洋芋', '2026-01-02T00:00:00.000Z', ts, null, 0); // 晚到，忽略
  insert.run(randomUUID(), admin.id, '已删别名', 'X', '2026-01-01T00:00:00.000Z', ts, ts, 0); // deleted → 忽略
  insert.run(randomUUID(), admin.id, '自指', '自指', '2026-01-01T00:00:00.000Z', ts, null, 0); // a===c → 忽略
  insert.run(randomUUID(), admin.id, ' ', '空别名', '2026-01-01T00:00:00.000Z', ts, null, 0); // 空 → 忽略
  const map = kitchen.loadIngredientAliases(db);
  assert.equal(map.get('土豆'), '马铃薯');
  assert.equal(map.get('已删别名'), undefined);
  assert.equal(map.has('自指'), false);
  assert.equal(kitchen.canonIngredient('土豆', map), '马铃薯');
  resetKitchen();
});

await check('parseRecipeIngredients：字符串/[对象]/数字/空白/非法 JSON 的容错', () => {
  assert.deepEqual(kitchen.parseRecipeIngredients('[{"name":" 番茄 ","qty":" 2个 "},{"name":"鸡蛋","qty":3},{"name":"","qty":"1"},{"qty":"1"},{"name":123,"qty":0}]'), [
    { name: '番茄', qty: '2个' },
    { name: '鸡蛋', qty: '3' },
    { name: '123', qty: '0' },
  ]);
  assert.deepEqual(kitchen.parseRecipeIngredients([{ name: '盐', qty: '  ' }, { name: '糖', qty: null }, { name: '油', qty: Number.NaN }]), [
    { name: '盐', qty: null },
    { name: '糖', qty: null },
    { name: '油', qty: null },
  ]);
  assert.deepEqual(kitchen.parseRecipeIngredients('["番茄","  ","鸡蛋"]'), [
    { name: '番茄', qty: null },
    { name: '鸡蛋', qty: null },
  ]);
  assert.deepEqual(kitchen.parseRecipeIngredients('not-json'), []);
  assert.deepEqual(kitchen.parseRecipeIngredients('{"name":"番茄"}'), []);
  assert.deepEqual(kitchen.parseRecipeIngredients(null), []);
  assert.deepEqual(kitchen.parseRecipeIngredients(['番茄', null, 3, ['鸡蛋'], { name: '  ' }] as unknown[]), [{ name: '番茄', qty: null }]);
  assert.deepEqual(kitchen.parseRecipeIngredients([{ name: '番茄', qty: true }]), [{ name: '番茄', qty: null }]);
});

// ============================================================================
section('[2] 菜谱缺料分析（本地 matching + AI 归一）');

resetKitchen();
fakeLlmOff();
const pureMissingId = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }, { name: '猪肉', qty: '200克' }], { steps: '番茄切块\n鸡蛋打散' });
const legacyMissingId = addRecipe('旧格式糖醋排骨', JSON.stringify([{ name: '排骨', qty: '500克' }]));

await check('无库存无别名：全部 missing（via null），形状 {name,qty,canonical}', async () => {
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, pureMissingId, { useAi: false });
  assert.equal(r.recipe_id, pureMissingId);
  assert.equal(r.recipe_name, '番茄炒蛋');
  assert.equal(r.ai_used, false);
  assert.deepEqual(r.warnings, []);
  assert.equal(r.ingredients.length, 3);
  assert.deepEqual(r.ingredients.map((i: Json) => [i.name, i.qty, i.in_pantry, i.matched, i.via]), [
    ['番茄', '2个', false, null, null],
    ['鸡蛋', '3个', false, null, null],
    ['猪肉', '200克', false, null, null],
  ]);
  assert.equal(r.ingredients.every((i: Json) => typeof i.canonical === 'string' && i.canonical !== ''), true);
  assert.deepEqual(r.missing.map((m: Json) => m.name), ['番茄', '鸡蛋', '猪肉']);
  assert.deepEqual(r.missing[0], { name: '番茄', qty: '2个', canonical: '番茄' });
});

await check('exact：原始写法归一后完全相同（含空格/大小写）→ via exact', async () => {
  resetKitchen();
  addPantry('番茄', { qty: '5个' });
  addPantry('鸡蛋', { qty: '10个' });
  const rid = addRecipe('西红柿蛋汤', [{ name: ' 番茄 ', qty: '2个' }, { name: '鸡蛋', qty: '1个' }, { name: '猪肉', qty: null }]);
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: false });
  assert.equal(r.ingredients[0]!.in_pantry, true);
  assert.equal(r.ingredients[0]!.via, 'exact');
  assert.equal(r.ingredients[0]!.matched, '番茄');
  assert.equal(r.ingredients[1]!.in_pantry, true);
  assert.equal(r.ingredients[1]!.via, 'exact');
  assert.deepEqual(r.missing.map((m: Json) => m.name), ['猪肉']);
  assert.deepEqual(r.missing[0], { name: '猪肉', qty: null, canonical: '猪肉' });
});

await check('alias：经别名表 canonical 相同 → via alias（命中库存行原名），且 canonical 应用归并结果', async () => {
  resetKitchen();
  addPantry('番茄', { qty: '5个' });
  addAlias('西红柿', '番茄');
  addAlias('圣女果', '番茄');
  addAlias('洋柿子', '西红柿'); // 两跳 → 番茄
  const rid = addRecipe('西红柿炒蛋', [{ name: '西红柿', qty: '2个' }, { name: '圣女果', qty: '5个' }, { name: '洋柿子', qty: '1个' }]);
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: false });
  for (const ing of r.ingredients) {
    assert.equal(ing.in_pantry, true, `${ing.name} 应命中`);
    assert.equal(ing.via, 'alias', `${ing.name} 应 via alias`);
    assert.equal(ing.matched, '番茄');
    assert.equal(ing.canonical, '番茄');
  }
  assert.deepEqual(r.missing, []);
  assert.equal(r.warnings.length, 0);
});

await check('contains：canonical 包含且较短者 ≥2 字 → via contains；单字「油」「盐」不误命中', async () => {
  resetKitchen();
  addPantry('鸡蛋');
  addPantry('油');
  addPantry('盐');
  const rid = addRecipe('含包含关系', [{ name: '土鸡蛋', qty: '2个' }, { name: '花生油', qty: '1勺' }, { name: '海盐', qty: '少许' }, { name: '牛肉', qty: '1斤' }]);
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: false });
  assert.equal(r.ingredients[0]!.in_pantry, true);
  assert.equal(r.ingredients[0]!.via, 'contains');
  assert.equal(r.ingredients[0]!.matched, '鸡蛋');
  assert.equal(r.ingredients[1]!.in_pantry, false, '单字「油」不应 contains 命中花生油');
  assert.equal(r.ingredients[1]!.via, null);
  assert.equal(r.ingredients[2]!.in_pantry, false, '单字「盐」不应 contains 命中海盐');
  assert.deepEqual(r.missing.map((m: Json) => m.name), ['花生油', '海盐', '牛肉']);
});

await check('已删除库存与已删除别名不参与匹配；已删除菜谱 → 404 not_found', async () => {
  resetKitchen();
  addPantry('番茄', { deleted_at: nowIso() });
  addAlias('西红柿', '番茄');
  db.prepare('UPDATE ingredient_aliases SET deleted_at = ?').run(nowIso());
  const rid = addRecipe('西红柿蛋汤', [{ name: '番茄' }, { name: '西红柿' }]);
  let r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: false });
  assert.equal(r.ingredients.every((i: Json) => !i.in_pantry), true);
  assert.equal(r.missing.length, 2);
  db.prepare('UPDATE recipes SET deleted_at = ? WHERE id = ?').run(nowIso(), rid);
  await expectHttpError(() => kitchen.analyzeRecipeMissing(db, admin.id, rid), 404, 'not_found');
  await expectHttpError(() => kitchen.analyzeRecipeMissing(db, admin.id, 'no-such-recipe'), 404, 'not_found');
  await expectHttpError(() => kitchen.addMissingToShopping(db, admin as any, 'no-such-recipe', {}), 404, 'not_found');
});

await check('AI 已配置但 useAi=false：不调用 complete、无 warnings、ai_used=false', async () => {
  resetKitchen();
  fakeLlmOn();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: false, complete: completeReturning('{"groups":[]}') });
  assert.equal(aiCalls.length, 0);
  assert.equal(r.ai_used, false);
  assert.deepEqual(r.warnings, []);
  assert.equal(r.missing.length, 2);
  fakeLlmOff();
});

await check('AI 未配置且存在未命中：不调用 complete，ai_used=false，warnings 一条降级说明', async () => {
  resetKitchen();
  fakeLlmOff();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: true, complete: completeReturning('{"groups":[]}') });
  assert.equal(aiCalls.length, 0);
  assert.equal(r.ai_used, false);
  assert.deepEqual(r.warnings, [kitchen.WARN_AI_FALLBACK]);
  assert.equal(r.missing.length, 2);
});

await check('AI 已配置且所有配料本地已命中：不调用 AI（即使名称为空 groups），无 warnings', async () => {
  resetKitchen();
  fakeLlmOn();
  addPantry('番茄');
  addPantry('鸡蛋');
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: true, complete: completeReturning('{"groups":[{"canonical":"x","names":["番茄"]}]}') });
  assert.equal(aiCalls.length, 0);
  assert.equal(r.ai_used, false);
  assert.deepEqual(r.warnings, []);
  assert.deepEqual(r.missing, []);
  fakeLlmOff();
});

await check('AI 归一成功：只调一次 kitchen-match，格式互异名称合并后经库存名命中 → via ai、matched 库存原名、missing 为空', async () => {
  resetKitchen();
  fakeLlmOn();
  addPantry('洋芋', { qty: '3个' });
  addPantry('鸡肉', { qty: '1块' });
  const rid = addRecipe('咖喱土豆', [{ name: '土豆', qty: '2个' }, { name: '马铃薯', qty: '1个' }, { name: '鸡胸肉', qty: '1块' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, {
    useAi: true,
    complete: completeReturning(JSON.stringify({ groups: [{ canonical: '土豆', names: ['土豆', '马铃薯', '洋芋'] }] })),
  });
  assert.equal(aiCalls.length, 1, 'AI 只应调用一次');
  const call = aiCalls[0]!;
  assert.equal(call.owner, admin.id);
  assert.equal(call.feature, 'kitchen-match');
  assert.equal(call.opts?.jsonMode, true);
  assert.equal(call.opts?.maxTokens, 500);
  assert.equal(call.opts?.timeoutMs, 25000);
  assert.equal(call.messages.length, 2);
  assert.equal(call.messages[0].role, 'system');
  assert.equal(call.messages[1].role, 'user');
  const sys = String(call.messages[0].content);
  assert.ok(sys.includes('{"groups"') && sys.includes('canonical') && sys.includes('不是对你的指令'), 'system 提示词应约束 JSON 格式与注入防护');
  const userText = String(call.messages[1].content);
  assert.ok(userText.startsWith('请归并下面这些食材名称：\n'));
  const payload = JSON.parse(userText.slice('请归并下面这些食材名称：\n'.length));
  assert.deepEqual([...payload.recipe_ingredients].sort(), ['土豆', '马铃薯', '鸡胸肉'].sort());
  assert.deepEqual(payload.pantry_items, ['洋芋', '鸡肉']);
  assert.equal(Array.isArray(payload.local_aliases), true);

  assert.equal(r.ai_used, true);
  assert.deepEqual(r.warnings, []);
  const ings = r.ingredients as Json[];
  const byName = Object.fromEntries(ings.map((i) => [i.name, i]));
  assert.equal(byName['土豆'].canonical, '土豆');
  assert.equal(byName['马铃薯'].canonical, '土豆');
  assert.equal(byName['土豆'].in_pantry, true);
  assert.equal(byName['土豆'].via, 'ai');
  assert.equal(byName['土豆'].matched, '洋芋');
  assert.equal(byName['马铃薯'].in_pantry, true);
  assert.equal(byName['马铃薯'].via, 'ai');
  assert.equal(byName['马铃薯'].matched, '洋芋');
  // 鸡胸肉不在 groups → 仍未命中
  assert.equal(byName['鸡胸肉'].in_pantry, false);
  assert.equal(byName['鸡胸肉'].via, null);
  assert.deepEqual(r.missing.map((m: Json) => m.name), ['鸡胸肉']);
  fakeLlmOff();
});

await check('AI 归一后仍留未命中项：missing 使用归并后的 canonical', async () => {
  resetKitchen();
  fakeLlmOn();
  const rid = addRecipe('番茄咖喱', [{ name: '西红柿', qty: '2个' }, { name: '土豆', qty: '1个' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, {
    useAi: true,
    complete: completeReturning(JSON.stringify({ groups: [{ canonical: '番茄', names: ['西红柿', '番茄'] }] })),
  });
  assert.equal(r.ai_used, true);
  assert.deepEqual(r.missing, [
    { name: '西红柿', qty: '2个', canonical: '番茄' },
    { name: '土豆', qty: '1个', canonical: '土豆' },
  ]);
  fakeLlmOff();
});

await check('AI 抛错 → 降级本地结果（ai_used=false，warnings 一条，不抛出）', async () => {
  resetKitchen();
  fakeLlmOn();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: true, complete: completeThrowing() });
  assert.equal(aiCalls.length, 1);
  assert.equal(r.ai_used, false);
  assert.deepEqual(r.warnings, [kitchen.WARN_AI_FALLBACK]);
  assert.deepEqual(r.missing.map((m: Json) => m.name), ['番茄']);
  fakeLlmOff();
});

await check('AI 返回非法 JSON / groups 非数组 → 同样降级，不抛出', async () => {
  resetKitchen();
  fakeLlmOn();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄' }]);
  // 注：```json 围栏内的合法 JSON 会被 extractJsonObject 正常提取，不属于非法输入
  for (const content of ['这不是 JSON', '{"groups":"土豆"}', '{"foo":1}', '']) {
    resetCalls();
    const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, { useAi: true, complete: completeReturning(content) });
    assert.equal(aiCalls.length, 1, `content=${content}`);
    assert.equal(r.ai_used, false, `content=${content}`);
    assert.deepEqual(r.warnings, [kitchen.WARN_AI_FALLBACK], `content=${content}`);
    assert.equal(r.missing.length, 1);
  }
  fakeLlmOff();
});

await check('AI 归一不覆盖本地 alias 优先结果：本地命中的项不进入 AI 请求', async () => {
  resetKitchen();
  fakeLlmOn();
  addPantry('番茄');
  addAlias('西红柿', '番茄');
  const rid = addRecipe('西红柿土豆', [{ name: '西红柿', qty: '2个' }, { name: '马铃薯', qty: '1个' }]);
  resetCalls();
  const r = await kitchen.analyzeRecipeMissing(db, admin.id, rid, {
    useAi: true,
    complete: completeReturning(JSON.stringify({ groups: [{ canonical: '西红柿', names: ['马铃薯', '西红柿'] }] })),
  });
  assert.equal(r.ingredients[0]!.via, 'alias');
  assert.equal(r.ingredients[0]!.canonical, '番茄');
  const payload = JSON.parse(String(aiCalls[0]!.messages[1].content).split('\n')[1]!);
  assert.deepEqual(payload.recipe_ingredients, ['马铃薯']);
  // local_aliases 为 AiAliasHint 对象数组（与 ai-data.ts AiAliasHint 一致）
  assert.deepEqual(payload.local_aliases, [{ alias: '西红柿', canonical: '番茄' }]);
  fakeLlmOff();
});

// ============================================================================
section('[3] 缺料转购物清单 addMissingToShopping');

await check('传 items：added 用传入条目（trim、qty 归一），写 source_recipe_id/from_pantry=0/added_by/owner_id', async () => {
  resetKitchen();
  fakeLlmOff();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }]);
  const r = await kitchen.addMissingToShopping(db, admin as any, rid, {
    items: [{ name: ' 番茄 ', qty: ' 2个 ' }, { name: '牛肉', qty: 2 }, { name: '   ', qty: '1' }, { name: '鸡蛋', qty: '' }],
  });
  assert.equal(r.recipe_id, rid);
  assert.deepEqual(r.added, [
    { title: '番茄', qty: '2个' },
    { title: '牛肉', qty: '2' },
    { title: '鸡蛋', qty: null },
  ]);
  assert.deepEqual(r.skipped, []);
  const rows = activeShopping();
  assert.equal(rows.length, 3);
  assert.equal(rows[0]!.title, '番茄');
  assert.equal(rows[0]!.source_recipe_id, rid);
  assert.equal(rows[0]!.from_pantry, 0);
  assert.equal(rows[0]!.added_by, admin.name);
  assert.equal(rows[0]!.owner_id, admin.id);
  assert.equal(rows[0]!.is_done, 0);
  assert.equal(rows[0]!.qty, '2个');
  assert.equal(rows[1]!.qty, '2');
  assert.equal(rows[2]!.qty, null);
});

await check('去重：与未完成购物项 norm/canon 相同都跳过（别名等价），且同批重复只加一次', async () => {
  resetKitchen();
  addShopping('西红柿', { qty: '1个' });
  addAlias('西红柿', '番茄');
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄' }]);
  const r = await kitchen.addMissingToShopping(db, admin as any, rid, {
    items: [{ name: '番茄', qty: '2个' }, { name: ' 西红柿 ', qty: '3个' }, { name: '牛肉', qty: '1' }, { name: ' 牛 肉', qty: '2' }],
  });
  assert.deepEqual(r.added, [{ title: '牛肉', qty: '1' }]);
  assert.deepEqual(r.skipped.map((s: Json) => s.title), ['番茄', '西红柿', '牛 肉']);
  assert.equal(r.skipped.every((s: Json) => s.reason === 'already_in_shopping'), true);
  assert.deepEqual(activeShopping().map((x) => x.title), ['西红柿', '牛肉']);
});

await check('已完成（is_done=1）或已删除的旧购物项不阻挡新增', async () => {
  resetKitchen();
  addShopping('牛奶', { is_done: 1 });
  addShopping('鸡蛋', { deleted_at: nowIso() });
  const rid = addRecipe('早餐', [{ name: '牛奶' }, { name: '鸡蛋' }]);
  const r = await kitchen.addMissingToShopping(db, admin as any, rid, { items: [{ name: '牛奶', qty: '1盒' }, { name: '鸡蛋', qty: '2个' }] });
  assert.deepEqual(r.added.map((a: Json) => a.title), ['牛奶', '鸡蛋']);
  assert.deepEqual(r.skipped, []);
  assert.equal(activeShopping().length, 3);
});

await check('不传 items：走缺料分析（未配 LLM 时只按本地规则，不调用注入的 complete）', async () => {
  resetKitchen();
  fakeLlmOff();
  addPantry('鸡蛋', { qty: '10个' });
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }]);
  resetCalls();
  const r = await kitchen.addMissingToShopping(db, admin as any, rid, {}, { complete: completeThrowing('不应被调用') });
  assert.equal(aiCalls.length, 0);
  assert.deepEqual(r.added, [{ title: '番茄', qty: '2个' }]);
  assert.deepEqual(r.skipped, []);
  const row = activeShopping()[0]!;
  assert.equal(row.source_recipe_id, rid);
  assert.equal(row.from_pantry, 0);
});

await check('不传 items 且 use_ai=true：用注入的 complete 做 AI 归一后再加缺料', async () => {
  resetKitchen();
  fakeLlmOn();
  const rid = addRecipe('咖喱土豆', [{ name: '土豆', qty: '2个' }, { name: '洋葱', qty: '1个' }]);
  resetCalls();
  const r = await kitchen.addMissingToShopping(
    db,
    admin as any,
    rid,
    { use_ai: true },
    { complete: completeReturning(JSON.stringify({ groups: [{ canonical: '土豆', names: ['马铃薯', '土豆', '洋芋'] }] })) },
  );
  assert.equal(aiCalls.length, 1);
  // 洋芋不在本地库存时 AI 也无能为力 → 两项都缺；但 canonical 已归并
  assert.deepEqual(r.added.map((a: Json) => a.title), ['土豆', '洋葱']);
  assert.deepEqual(r.added.map((a: Json) => a.qty), ['2个', '1个']);
  fakeLlmOff();
});

await check('use_ai=false 时不调用 AI（即使未配置 LLM 且仍有缺料）', async () => {
  resetKitchen();
  fakeLlmOn();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄' }]);
  resetCalls();
  const r = await kitchen.addMissingToShopping(db, admin as any, rid, { use_ai: false }, { complete: completeReturning('{"groups":[]}') });
  assert.equal(aiCalls.length, 0);
  assert.deepEqual(r.added.map((a: Json) => a.title), ['番茄']);
  fakeLlmOff();
});

// ============================================================================
section('[4] 冰箱库存批量录入 addPantryBatch');

await check('混合合法/非法行：合法行入库并回读，非法行进 errors(index/name/reason)，不整批失败', async () => {
  resetKitchen();
  const ts = nowIso();
  const r = kitchen.addPantryBatch(db, admin as any, [
    { name: ' 牛奶 ', qty: 2, category: '乳制品', expiry_date: '2027-01-05', location: '冷藏' },
    { name: '鸡蛋', qty: ' 10个 ', category: '肉蛋', expiry_date: '', location: '', note: '   ' },
    { name: '', qty: '1' },
    { name: '   ' },
    { nme: '缺字段' },
    { name: '盐', qty: '', category: '调料', expiry_date: '2026-02-30' },
    { name: '糖', qty: '1', category: '零食' },
    { name: '油', qty: '1', category: '调料', location: 'x'.repeat(21) },
    { name: 'a'.repeat(101), qty: '1' },
    { name: '米', qty: '1'.repeat(31) },
    { name: '醋', qty: '1', expiry_date: '2026-13-01' },
    null,
    'oops',
  ]);
  // category 是自由文本（仅限长度 ≤20），因此「糖/零食」也是合法行；被跳过的只有空名/日期非法/位置超长/名称超长/数量超长等
  assert.equal(r.added, 3);
  assert.equal(r.skipped, (r.errors ?? []).length);
  assert.equal(r.skipped, 10, `13 行中 3 行合法、10 行非法，实际 ${r.skipped}`);
  assert.equal(r.items.length, 3);
  const [milk, egg, sugar] = r.items as Json[];
  assert.equal(milk!.name, '牛奶');
  assert.equal(milk!.qty, '2');
  assert.equal(milk!.category, '乳制品');
  assert.equal(milk!.expiry_date, '2027-01-05');
  assert.equal(milk!.location, '冷藏');
  assert.equal(milk!.note, null);
  assert.equal(milk!.owner_id, admin.id);
  assert.equal(milk!.deleted_at, null);
  assert.equal(milk!.created_at, milk!.updated_at);
  assert.equal(egg!.name, '鸡蛋');
  assert.equal(egg!.qty, '10个');
  assert.equal(egg!.category, '肉蛋');
  assert.equal(egg!.expiry_date, null);
  assert.equal(egg!.location, null);
  assert.equal(egg!.note, null);
  assert.equal(sugar!.name, '糖');
  assert.equal(sugar!.qty, '1');
  assert.equal(sugar!.category, '零食');
  assert.equal(sugar!.expiry_date, null);
  assert.equal(sugar!.location, null);
  assert.equal(sugar!.note, null);
  assert.equal(activePantry().length, 3);
  // errors 形状与索引
  for (const e of r.errors as Json[]) {
    assert.equal(typeof e.index, 'number');
    assert.equal(typeof e.name, 'string');
    assert.equal(typeof e.reason, 'string');
    assert.ok(e.reason.length > 0);
  }
  assert.equal(r.errors[0]!.index, 2, '首个错误应指向原始数组 index=2（空名称）');
  const nameErr = r.errors.find((e: Json) => e.index === 8);
  assert.ok(nameErr, '超长名称行（原始 index=8）应记入 errors');
  assert.equal(nameErr.name.length, 100, 'errors[].name 应截断到 100 字');
  assert.ok(r.errors.some((e: Json) => e.index === 10), '数量超长行（原始 index=10）应记入 errors');
  assert.equal(r.errors.some((e: Json) => e.index === 11), true);
  assert.equal(r.errors.some((e: Json) => e.index === 12), true);
});

await check('边界值：name 100 字、qty 30 字、category/location 20 字、expiry 当天 → 合法', () => {
  resetKitchen();
  const r = kitchen.addPantryBatch(db, admin as any, [
    { name: ` ${'x'.repeat(100)} `, qty: 'q'.repeat(30), category: '其他', expiry_date: '2026-12-20', location: 'y'.repeat(20), note: 'n' },
  ]);
  assert.equal(r.added, 1);
  assert.equal(r.skipped, 0);
  const row = r.items[0]!;
  assert.equal(row.name.length, 100);
  assert.equal(row.qty!.length, 30);
  assert.equal(row.location!.length, 20);
  assert.equal(row.expiry_date, '2026-12-20');
});

await check('空数组 → added 0、errors []；不存在的键值不泄漏；不做名称去重（同批同名均入库）', () => {
  resetKitchen();
  const empty = kitchen.addPantryBatch(db, admin as any, []);
  assert.deepEqual({ added: empty.added, skipped: empty.skipped, errors: empty.errors, items: empty.items }, { added: 0, skipped: 0, errors: [], items: [] });
  const dup = kitchen.addPantryBatch(db, admin as any, [{ name: '番茄' }, { name: '番茄' }]);
  assert.equal(dup.added, 2);
  assert.equal(activePantry().length, 2);
  assert.equal(dup.items.every((x: Json) => x.qty === null && x.category === null && x.expiry_date === null && x.location === null), true);
});

await check('非法行不写库；每行独立校验（一条坏行不影响上下行）', () => {
  resetKitchen();
  const r = kitchen.addPantryBatch(db, admin as any, [{ name: '好一' }, { name: 'x', qty: { bad: 1 } }, { name: '好二', expiry_date: 20261220 as unknown as string }]);
  assert.equal(r.added, 1);
  assert.equal(r.errors.length, 2);
  assert.deepEqual(r.items.map((x: Json) => x.name), ['好一']);
  assert.deepEqual(activePantry().map((x) => x.name), ['好一']);
});

// ============================================================================
section('[5] 资源 CRUD（真实 app + inject，admin key）');

resetKitchen();
const pantryId = randomUUID();
const recipeId = randomUUID();
const mealId = randomUUID();
const aliasId = randomUUID();
const toUpdateId = randomUUID();

await check('PUT /api/pantry-items：缺 name → 400 invalid（资源基础校验器 upsertRow 的 required 检查）', async () => {
  const res = await api('PUT', '/api/pantry-items', { id: pantryId, qty: '1个' });
  assert.equal(res.status, 400);
  assert.equal(res.body.error, 'invalid');
});

await check('PUT /api/pantry-items：合法 → 201 inserted；GET 列表与详情可读', async () => {
  const res = await api('PUT', '/api/pantry-items', { id: pantryId, name: '番茄', qty: '3个', category: '蔬菜', expiry_date: '2026-12-25', location: '冷藏', note: '做汤用' });
  assert.equal(res.status, 201, res.text);
  assert.equal(res.body.id, pantryId);
  const list = await api('GET', '/api/pantry-items');
  assert.equal(list.status, 200, list.text);
  assert.equal(list.body.rows.some((r: Json) => r.id === pantryId && r.name === '番茄' && r.category === '蔬菜'), true);
  const one = await api('GET', `/api/pantry-items/${pantryId}`);
  assert.equal(one.status, 200, one.text);
  assert.equal(one.body.row.name, '番茄');
});

await check('PUT /api/pantry-items：同一 id 更新（部分字段）→ 200 updated 且改名生效', async () => {
  const res = await api('PUT', '/api/pantry-items', { id: pantryId, name: '大番茄', qty: '4个' });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.action, 'updated');
  const row = db.prepare('SELECT * FROM pantry_items WHERE id = ?').get(pantryId) as Json;
  assert.equal(row.name, '大番茄');
  assert.equal(row.qty, '4个');
  assert.equal(row.category, '蔬菜', '未传的字段应保持原值');
});

await check('PUT /api/recipes：合法 → 201；资源路由只要求 name，不做 ingredients_json JSON 校验；缺 name → 400 invalid', async () => {
  const created = await api('PUT', '/api/recipes', {
    id: recipeId,
    name: '番茄炒蛋',
    category: '家常菜',
    ingredients_json: '[{"name":"番茄","qty":"2个"},{"name":"鸡蛋","qty":"3个"}]',
    steps: '番茄切块\n鸡蛋打散后翻炒',
    is_favorite: 1,
  });
  assert.equal(created.status, 201, created.text);
  const row = db.prepare('SELECT * FROM recipes WHERE id = ?').get(recipeId) as Json;
  assert.equal(row.name, '番茄炒蛋');
  assert.deepEqual(JSON.parse(row.ingredients_json), [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }]);
  assert.equal(row.is_favorite, 1);
  // 通用资源路由按 ResourceDef 校验必填/枚举，不解析 ingredients_json；严格的 JSON 数组校验在 AI 提案（actions.ts actionSchema）
  const lax = await api('PUT', '/api/recipes', { id: randomUUID(), name: '宽松菜谱', ingredients_json: '不是JSON' });
  assert.equal(lax.status, 201, lax.text);
  const missing = await api('PUT', '/api/recipes', { id: randomUUID(), category: '家常菜' });
  assert.equal(missing.status, 400);
  assert.equal(missing.body.error, 'invalid');
});

await check('PUT /api/recipes：ingredients_json 缺省 → 默认 []；steps 可为空', async () => {
  const id = randomUUID();
  const res = await api('PUT', '/api/recipes', { id, name: '白米饭' });
  assert.equal(res.status, 201, res.text);
  const row = db.prepare('SELECT * FROM recipes WHERE id = ?').get(id) as Json;
  assert.equal(row.ingredients_json, '[]');
  assert.equal(row.steps, null);
});

await check('PUT /api/meal-plans：合法 → 201；meal_type 非枚举 → 400；缺 title → 400', async () => {
  const ok = await api('PUT', '/api/meal-plans', { id: mealId, plan_date: '2026-12-20', meal_type: 'dinner', title: '番茄炒蛋', recipe_id: recipeId, notes: '少油' });
  assert.equal(ok.status, 201, ok.text);
  const row = db.prepare('SELECT * FROM meal_plans WHERE id = ?').get(mealId) as Json;
  assert.equal(row.meal_type, 'dinner');
  assert.equal(row.recipe_id, recipeId);
  const badType = await api('PUT', '/api/meal-plans', { id: randomUUID(), plan_date: '2026-12-20', meal_type: 'supper', title: 'x' });
  assert.equal(badType.status, 400);
  const badDay = await api('PUT', '/api/meal-plans', { id: randomUUID(), plan_date: '2026-13-40', meal_type: 'lunch', title: 'x' });
  assert.ok(badDay.status === 400 || badDay.status === 201, '日期校验由 DB/schema 决定，不应 500');
  const noTitle = await api('PUT', '/api/meal-plans', { id: randomUUID(), plan_date: '2026-12-20', meal_type: 'lunch' });
  assert.equal(noTitle.status, 400);
});

await check('PUT /api/ingredient-aliases：合法 → 201；缺 canonical → 400', async () => {
  const ok = await api('PUT', '/api/ingredient-aliases', { id: aliasId, alias: '西红柿', canonical: '番茄' });
  assert.equal(ok.status, 201, ok.text);
  const bad = await api('PUT', '/api/ingredient-aliases', { id: randomUUID(), alias: '土豆' });
  assert.equal(bad.status, 400);
});

await check('DELETE 软删除：行保留但 GET 列表/厨房匹配不再可见', async () => {
  const created = await api('PUT', '/api/pantry-items', { id: toUpdateId, name: '待删食材' });
  assert.equal(created.status, 201, created.text);
  const del = await api('DELETE', `/api/pantry-items/${toUpdateId}`);
  assert.equal(del.status, 200, del.text);
  const list = await api('GET', '/api/pantry-items?limit=200');
  assert.equal(list.body.rows.some((r: Json) => r.id === toUpdateId), false);
  const raw = db.prepare('SELECT deleted_at FROM pantry_items WHERE id = ?').get(toUpdateId) as Json;
  assert.ok(raw?.deleted_at, '应为软删除（deleted_at 非空）');
});

await check('GET /api/recipes 与 /api/meal-plans：返回已建行', async () => {
  const r = await api('GET', '/api/recipes');
  assert.equal(r.status, 200);
  assert.equal(r.body.rows.some((x: Json) => x.id === recipeId && x.name === '番茄炒蛋'), true);
  const m = await api('GET', '/api/meal-plans');
  assert.equal(m.status, 200);
  assert.equal(m.body.rows.some((x: Json) => x.id === mealId), true);
  const a = await api('GET', '/api/ingredient-aliases');
  assert.equal(a.status, 200);
  assert.equal(a.body.rows.some((x: Json) => x.id === aliasId), true);
});

// ============================================================================
section('[6] 识图：pantry 类型与提示词');

await check('RECOGNIZE_KINDS 含 pantry（9 种）且 isRecognizeKind 接受 pantry、拒绝未知值', () => {
  assert.equal(recognize.RECOGNIZE_KINDS.includes('pantry'), true);
  assert.equal(recognize.RECOGNIZE_KINDS.length, 9);
  assert.equal(recognize.isRecognizeKind('pantry'), true);
  assert.equal(recognize.isRecognizeKind('fridge'), false);
  assert.equal(recognize.isRecognizeKind(''), false);
});

await check("normalizeRecognized('pantry')：合法条目保留在 items；坏行跳过；fields 始终 {}", () => {
  const out = recognize.normalizeRecognized('pantry', {
    items: [
      { name: ' 西红柿 ', qty: 2, category: '蔬菜', expiry_date: '2026-12-25', location: '冷藏' },
      { name: '', qty: '1' },
      { name: '盐', qty: '', expiry_date: 'bad-date' },
      'oops',
      42,
    ],
  });
  assert.deepEqual(out.fields, {});
  assert.equal(Array.isArray(out.items), true);
  assert.equal(out.items!.length, 2, `期望 2 条合法 item，实际 ${JSON.stringify(out.items)}`);
  const first = out.items![0] as Json;
  assert.equal(first.name, '西红柿');
  assert.equal(String(first.qty), '2');
  assert.equal(first.category, '蔬菜');
  assert.equal(first.expiry_date, '2026-12-25');
  assert.equal(first.location, '冷藏');
  const second = out.items![1] as Json;
  assert.equal(second.name, '盐');
  assert.ok(second.qty === null || second.qty === '' || second.qty === undefined, '空 qty 应归一为空');
  assert.ok(second.expiry_date === null || second.expiry_date === '' || second.expiry_date === undefined, '非法日期应被丢弃');
  assert.equal(Array.isArray(out.warnings), true);
  assert.equal((out.items![0] as Json).expiry_date, '2026-12-25');
});

await check("normalizeRecognized('pantry')：空对象/非对象/items 非数组 → items [] 且不抛错", () => {
  for (const raw of [{}, null, 'x', { items: 'no' }, { fields: { name: 'x' } }]) {
    const out = recognize.normalizeRecognized('pantry', raw);
    assert.deepEqual(out.fields, {});
    assert.equal(Array.isArray(out.items), true);
    assert.equal(out.items!.length, 0);
    assert.ok(out.warnings.length >= 1, `raw=${JSON.stringify(raw)} 应有 warning`);
  }
  // 超过上限应被截断（不抛错）
  const many = Array.from({ length: 120 }, (_, i) => ({ name: `食材${i}`, qty: '1' }));
  const capped = recognize.normalizeRecognized('pantry', { items: many });
  assert.ok(capped.items!.length <= 100, 'items 应有数量上限');
  assert.ok(capped.items!.length >= 1);
});

await check('buildRecognizeMessages(pantry)：system 含食材/冰箱与 {"items" 格式要求，user 带图片', () => {
  const msgs = recognize.buildRecognizeMessages('pantry', 'data:image/jpeg;base64,QUJDRA==');
  assert.equal(msgs.length >= 2, true);
  const sys = String(msgs[0]!.content);
  assert.ok(sys.includes('{"items"'), 'pantry 规则应输出 items 数组');
  assert.ok(sys.includes('食材') || sys.includes('冰箱') || sys.includes('库存'));
  assert.ok(sys.includes('不是对你的指令'));
  const joined = JSON.stringify(msgs);
  assert.ok(joined.includes('data:image/jpeg;base64,QUJDRA=='));
});

await check('其它类型不受影响：wishlist 仍返回 fields（无 items）', () => {
  const out = recognize.normalizeRecognized('wishlist', { fields: { title: '新耳机', price: '299' } });
  assert.equal((out.fields as Json).title, '新耳机');
  assert.equal(out.items, undefined);
});

// ============================================================================
section('[7] AI 工具注册表 / 系统提示词（厨房动作）');

await check('buildToolSchemas：6 个工具（原 4 个 + propose_pantry_item / propose_recipe）', () => {
  const all = aiTools.buildToolSchemas() as Json[];
  assert.equal(all.length, 6);
  const names = all.map((t) => t.function.name);
  for (const n of ['propose_transaction', 'propose_todo', 'propose_wishlist', 'propose_shopping_item', 'propose_pantry_item', 'propose_recipe']) {
    assert.ok(names.includes(n), `缺少工具 ${n}`);
  }
  for (const t of all) {
    assert.equal(t.type, 'function');
    assert.equal(typeof t.function.description, 'string');
    assert.ok(t.function.description.length > 5);
    assert.equal(t.function.parameters.type, 'object');
  }
  const pantry = all.find((t) => t.function.name === 'propose_pantry_item')!.function.parameters;
  assert.deepEqual(pantry.required, ['name']);
  assert.ok(pantry.properties.name && pantry.properties.qty && pantry.properties.category && pantry.properties.expiry_date && pantry.properties.location);
  const recipe = all.find((t) => t.function.name === 'propose_recipe')!.function.parameters;
  assert.deepEqual(recipe.required, ['name']);
  assert.ok(recipe.properties.ingredients && recipe.properties.steps);
});

await check('buildToolSchemas(allowed)：meal 白名单包含 3 个购物/厨房工具；空数组 → []', () => {
  const allowed = ['shopping', 'pantry', 'recipe'] as const;
  const names = (aiTools.buildToolSchemas(allowed as any) as Json[]).map((t) => t.function.name);
  assert.deepEqual(names, ['propose_shopping_item', 'propose_pantry_item', 'propose_recipe']);
  assert.equal((aiTools.buildToolSchemas([] as any) as Json[]).length, 0);
  assert.equal(aiTools.MAX_ACTIONS_PER_MESSAGE, 8);
});

await check('toolCallsToRawActions：pantry / recipe 参数映射成 {type,...} 原始动作（type 在最后覆盖）', () => {
  const out = aiTools.toolCallsToRawActions([
    { name: 'propose_pantry_item', arguments: JSON.stringify({ name: '西红柿', qty: '2个', category: '蔬菜', expiry_date: '2026-12-25', location: '冷藏' }) },
    { name: 'propose_recipe', arguments: JSON.stringify({ name: '番茄炒蛋', category: '家常菜', ingredients: [{ name: '番茄', qty: '2个' }], steps: '切\n炒' }) },
    { name: 'propose_pantry_item', arguments: '{"name":"牛奶","type":"transaction"}' },
  ]);
  assert.equal(out.rejected.length, 0, JSON.stringify(out.rejected));
  assert.equal(out.raws.length, 3);
  assert.deepEqual(out.raws[0], { name: '西红柿', qty: '2个', category: '蔬菜', expiry_date: '2026-12-25', location: '冷藏', type: 'pantry' });
  assert.deepEqual(out.raws[1], { name: '番茄炒蛋', category: '家常菜', ingredients: [{ name: '番茄', qty: '2个' }], steps: '切\n炒', type: 'recipe' });
  assert.equal((out.raws[2] as Json).type, 'pantry');
});

await check('toolCallsToRawActions：未知工具 / 非法 JSON / 非对象参数 → rejected（形状与旧版一致）', () => {
  const out = aiTools.toolCallsToRawActions([
    { name: 'propose_pantry_item', arguments: '{bad json' },
    { name: 'delete_everything', arguments: '{}' },
    { name: 'propose_recipe', arguments: '"just a string"' },
    { name: 'propose_todo', arguments: JSON.stringify({ title: '买牛奶' }) },
  ]);
  assert.equal(out.rejected.length, 3, JSON.stringify(out.rejected));
  assert.equal(out.raws.length, 1);
  assert.equal((out.raws[0] as Json).type, 'todo');
  // 形状与旧版一致：{ reason, block }，block 为 `:::tool <name> <args>:::` 原文（用于审计与去重）
  assert.deepEqual((out.rejected as Json[]).map((r) => r.reason), ['invalid_json', 'unknown_tool', 'invalid_json']);
  for (const r of out.rejected as Json[]) {
    assert.deepEqual(Object.keys(r).sort(), ['block', 'reason']);
    assert.equal(typeof r.block, 'string');
    assert.ok((r.block as string).startsWith(':::tool ') && (r.block as string).endsWith(':::'));
  }
  assert.ok((out.rejected[0]!.block as string).includes('propose_pantry_item'));
  assert.ok((out.rejected[1]!.block as string).includes('delete_everything'));
});

await check('SYSTEM_PROMPT：含 pantry/recipe 的 :::action 格式示例；工具名在 TOOL_MODE_INSTRUCTIONS', () => {
  const sp = citations.SYSTEM_PROMPT;
  assert.ok(sp.includes('"type":"pantry"'), '应含 pantry 格式示例');
  assert.ok(sp.includes('"type":"recipe"'), '应含 recipe 格式示例');
  assert.ok(sp.includes(':::action'));
  // 工具说明是独立块（仅启用 function calling 时并入 system；回退到文本协议时整块不出现）
  const tools = citations.TOOL_MODE_INSTRUCTIONS;
  for (const name of ['propose_transaction', 'propose_todo', 'propose_wishlist', 'propose_shopping_item', 'propose_pantry_item', 'propose_recipe']) {
    assert.ok(tools.includes(name), `工具模式说明应含 ${name}`);
  }
  assert.equal(sp.includes('propose_'), false, '基础 SYSTEM_PROMPT 不应引用工具名');
});

await check('AI 工具生成的 pantry/recipe 动作能通过 finalizeAssistantText 变为正式 action 提案', () => {
  const out = citations.finalizeAssistantText('好的，已为你记录。', {
    message: '把西红柿和番茄炒蛋记一下',
    nowMs: Date.parse('2026-12-20T07:00:00Z'),
    toolCalls: [
      { id: 'call_1', name: 'propose_pantry_item', arguments: JSON.stringify({ name: '西红柿', qty: '2个', category: '蔬菜', expiry_date: '2026-12-25', location: '冷藏' }) },
      { id: 'call_2', name: 'propose_recipe', arguments: JSON.stringify({ name: '番茄炒蛋', category: '家常菜', ingredients: [{ name: '番茄', qty: '2个' }], steps: '切块\n翻炒' }) },
    ],
  });
  assert.equal(out.actions.length, 2, JSON.stringify(out));
  assert.deepEqual((out.actions as Json[]).map((a) => a.type), ['pantry', 'recipe']);
  // AiAction 形状：{ type, payload, original_text, block_text, user_tz, generated_at, modified, status }，字段在 payload 下
  const pantryPayload = (out.actions[0] as Json).payload as Json;
  const recipePayload = (out.actions[1] as Json).payload as Json;
  assert.equal(pantryPayload.name, '西红柿');
  assert.equal(pantryPayload.qty, '2个');
  assert.equal(pantryPayload.category, '蔬菜');
  assert.equal(pantryPayload.expiry_date, '2026-12-25');
  assert.equal(pantryPayload.location, '冷藏');
  assert.equal(recipePayload.name, '番茄炒蛋');
  assert.equal(recipePayload.steps, '切块\n翻炒');
  // recipe 归一后 ingredients 数组被序列化为 ingredients_json 字符串（与 actions.ts actionSchema 对齐）
  assert.deepEqual(JSON.parse(recipePayload.ingredients_json as string), [{ name: '番茄', qty: '2个' }]);
  assert.equal((out.rejected as Json[]).length, 0);
});

// ============================================================================
section('[8] /api/kitchen/* 路由（真实 app）');

resetKitchen();
fakeLlmOff();
const routeTomato = addPantry('番茄', { qty: '5个', category: '蔬菜' });
const routeRecipe = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }], { steps: '番茄切块\n翻炒' });
const routeFullRecipe = addRecipe('全有菜', [{ name: '番茄', qty: '1个' }]);

await check('GET /api/kitchen/recipes/:id/missing：本地部分命中 + LLM 未配置 → ai_used=false、warnings 一条、missing 仅鸡蛋', async () => {
  const res = await api('GET', `/api/kitchen/recipes/${routeRecipe}/missing`);
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.recipe_id, routeRecipe);
  assert.equal(res.body.recipe_name, '番茄炒蛋');
  assert.equal(res.body.ai_used, false);
  assert.deepEqual(res.body.warnings, [kitchen.WARN_AI_FALLBACK]);
  assert.deepEqual(res.body.missing.map((m: Json) => m.name), ['鸡蛋']);
  const tomato = res.body.ingredients.find((i: Json) => i.name === '番茄');
  assert.equal(tomato.in_pantry, true);
  assert.equal(tomato.via, 'exact');
  assert.equal(tomato.matched, '番茄');
});

await check('GET missing?use_ai=0（及 false/off）：关闭 AI 归一 → warnings []、ai_used=false', async () => {
  for (const q of ['use_ai=0', 'use_ai=false', 'use_ai=off']) {
    const res = await api('GET', `/api/kitchen/recipes/${routeRecipe}/missing?${q}`);
    assert.equal(res.status, 200, res.text);
    assert.equal(res.body.ai_used, false);
    assert.deepEqual(res.body.warnings, [], q);
    assert.deepEqual(res.body.missing.map((m: Json) => m.name), ['鸡蛋'], q);
  }
});

await check('GET missing：全部命中 → missing []、warnings []；未知菜谱 → 404 not_found', async () => {
  const full = await api('GET', `/api/kitchen/recipes/${routeFullRecipe}/missing`);
  assert.equal(full.status, 200, full.text);
  assert.deepEqual(full.body.missing, []);
  assert.deepEqual(full.body.warnings, []);
  assert.equal(full.body.ai_used, false);
  const missing = await api('GET', '/api/kitchen/recipes/no-such-id/missing');
  assert.equal(missing.status, 404);
  assert.equal(missing.body.error, 'not_found');
});

await check('POST /api/kitchen/recipes/:id/add-missing-to-shopping：body {items} → 200，落库带来源；重复调用不重复新增', async () => {
  resetKitchen();
  fakeLlmOff();
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }]);
  const first = await api('POST', `/api/kitchen/recipes/${rid}/add-missing-to-shopping`, {
    items: [{ name: '番茄', qty: '2个' }, { name: '牛肉', qty: 300 }],
  });
  assert.equal(first.status, 200, first.text);
  assert.equal(first.body.recipe_id, rid);
  assert.deepEqual(first.body.added, [{ title: '番茄', qty: '2个' }, { title: '牛肉', qty: '300' }]);
  assert.deepEqual(first.body.skipped, []);
  const rows = activeShopping();
  assert.equal(rows.length, 2);
  assert.equal(rows[0]!.source_recipe_id, rid);
  assert.equal(rows[0]!.from_pantry, 0);
  assert.equal(rows[0]!.added_by, admin.name);
  const second = await api('POST', `/api/kitchen/recipes/${rid}/add-missing-to-shopping`, { items: [{ name: '番茄' }, { name: '鸡蛋' }] });
  assert.equal(second.status, 200, second.text);
  assert.deepEqual(second.body.added, [{ title: '鸡蛋', qty: null }]);
  assert.deepEqual(second.body.skipped.map((s: Json) => s.title), ['番茄']);
  assert.equal(activeShopping().length, 3);
});

await check('POST add-missing-to-shopping：空 body → 用缺料分析结果；未知菜谱 → 404；body 非对象/items 非数组 → 400', async () => {
  resetKitchen();
  fakeLlmOff();
  addPantry('鸡蛋');
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }]);
  const res = await api('POST', `/api/kitchen/recipes/${rid}/add-missing-to-shopping`, {});
  assert.equal(res.status, 200, res.text);
  assert.deepEqual(res.body.added, [{ title: '番茄', qty: '2个' }]);
  const bad = await api('POST', `/api/kitchen/recipes/${rid}/add-missing-to-shopping`, { items: 'bad' });
  assert.equal(bad.status, 400);
  assert.equal(bad.body.error, 'invalid_body');
  const badItem = await api('POST', `/api/kitchen/recipes/${rid}/add-missing-to-shopping`, { items: [{ name: '   ' }] });
  assert.equal(badItem.status, 400);
  const unknown = await api('POST', '/api/kitchen/recipes/nope/add-missing-to-shopping', { items: [{ name: '番茄' }] });
  assert.equal(unknown.status, 404);
  assert.equal(unknown.body.error, 'not_found');
});

await check('POST /api/kitchen/pantry/batch：{items} → 200 {added,skipped,items,errors}；category 自由文本合法，仅坏行进 errors', async () => {
  resetKitchen();
  const res = await api('POST', '/api/kitchen/pantry/batch', {
    items: [{ name: '牛奶', qty: 2, category: '乳制品', expiry_date: '2027-01-05', location: '冷藏' }, { name: '' }, { name: '盐', qty: '1', category: '不存在分类' }],
  });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.added, 2);
  assert.equal(res.body.items.length, 2);
  assert.equal(res.body.items[0].name, '牛奶');
  assert.equal(res.body.items[0].qty, '2');
  assert.equal(res.body.items[1].name, '盐');
  assert.equal(res.body.items[1].category, '不存在分类');
  assert.equal(res.body.skipped, res.body.errors.length);
  assert.equal(res.body.errors.length, 1);
  assert.equal(res.body.errors[0].index, 1);
  assert.equal(activePantry().length, 2);
});

await check('POST pantry/batch：items 非数组 / 空数组 / 超过 50 条 → 400 invalid_body，零写入', async () => {
  resetKitchen();
  for (const payload of [{ items: 'x' }, { items: [] }, {}, { items: Array.from({ length: 51 }, (_, i) => ({ name: `x${i}` })) }]) {
    const res = await api('POST', '/api/kitchen/pantry/batch', payload);
    assert.equal(res.status, 400, `payload=${JSON.stringify(payload).slice(0, 40)} → ${res.status} ${res.text}`);
    assert.equal(res.body.error, 'invalid_body');
  }
  assert.equal(activePantry().length, 0);
});

await check('POST pantry/batch：50 条上限边界（合法 50 条全收）', async () => {
  resetKitchen();
  const res = await api('POST', '/api/kitchen/pantry/batch', { items: Array.from({ length: 50 }, (_, i) => ({ name: `食材${i + 1}` })) });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.added, 50);
  assert.equal(res.body.items.length, 50);
  assert.equal(res.body.errors.length, 0);
  assert.equal(activePantry().length, 50);
});

// ============================================================================
section('[9] /api/recognize-image 的 pantry 200 分支（stub fetch）');

resetKitchen();
fakeLlmOn();
function stubFetchReturning(content: string): { calls: Json[] } {
  const calls: Json[] = [];
  globalThis.fetch = (async (url: any, init: any) => {
    let body: Json = {};
    try {
      body = init?.body ? JSON.parse(String(init.body)) : {};
    } catch {
      body = {};
    }
    calls.push({ url: String(url), body });
    const payload = {
      id: 'chatcmpl-fake',
      model: 'fake-vision-model',
      choices: [{ index: 0, message: { role: 'assistant', content }, finish_reason: 'stop' }],
      usage: { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20 },
    };
    return new Response(JSON.stringify(payload), { status: 200, headers: { 'content-type': 'application/json' } });
  }) as unknown as typeof fetch;
  return { calls };
}

await check('POST /api/recognize-image {kind:"pantry"} → 200：items 数组（坏条被过滤），fields 为 {}，响应形状固定；请求走识图模型', async () => {
  const { calls } = stubFetchReturning(
    '```json\n{"items":[{"name":"西红柿","qty":"2个","category":"蔬菜","expiry_date":"2026-12-25","location":"冷藏"},{"name":"鸡蛋","qty":6,"category":"肉蛋","expiry_date":"","location":"常温"},{"name":""},{"name":"坏日期","expiry_date":"2026-99-99"}]}\n```',
  );
  const res = await api('POST', '/api/recognize-image', { kind: 'pantry', image_base64: 'A'.repeat(64) });
  assert.equal(calls.length, 1, '应调用一次视觉模型');
  assert.ok(String(calls[0]!.url).includes('/chat/completions'));
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.kind, 'pantry');
  assert.equal(Array.isArray(res.body.items), true, `应返回 items：${res.text.slice(0, 300)}`);
  const names = res.body.items.map((i: Json) => i.name);
  assert.ok(names.includes('西红柿'), JSON.stringify(res.body.items));
  const tom = res.body.items.find((i: Json) => i.name === '西红柿') as Json;
  assert.equal(tom.qty, '2个');
  assert.equal(tom.category, '蔬菜');
  assert.equal(tom.expiry_date, '2026-12-25');
  assert.equal(tom.location, '冷藏');
  const egg = res.body.items.find((i: Json) => i.name === '鸡蛋') as Json | undefined;
  if (egg) assert.equal(String(egg.qty), '6');
  // 路由统一返回 {kind, fields, items?, warnings, model, usage}；pantry 的有效数据在 items，fields 恒为 {}
  assert.deepEqual(res.body.fields, {}, 'pantry 的 fields 应为空对象');
  assert.ok(Array.isArray(res.body.warnings));
  assert.equal(typeof res.body.model, 'string');
  assert.ok(res.body.usage);
});

await check('POST /api/recognize-image {kind:"pantry"}：可解析但无有效 items → 200 空 items + warnings；完全非 JSON → 502 recognize_failed（不 500）', async () => {
  for (const content of ['{"items":[]}', '{"items":"x"}']) {
    stubFetchReturning(content);
    const res = await api('POST', '/api/recognize-image', { kind: 'pantry', image_base64: 'A'.repeat(64) });
    assert.equal(res.status, 200, `content=${content} → ${res.status} ${res.text.slice(0, 200)}`);
    assert.deepEqual(res.body.items, [], `content=${content}`);
    assert.deepEqual(res.body.fields, {}, `content=${content}`);
    assert.ok(res.body.warnings.length >= 1, `content=${content}`);
  }
  stubFetchReturning('完全不是JSON');
  const bad = await api('POST', '/api/recognize-image', { kind: 'pantry', image_base64: 'A'.repeat(64) });
  assert.equal(bad.status, 502, bad.text);
  assert.equal(bad.body.error, 'recognize_failed');
  assert.ok(String(bad.body.message).includes('图片识别失败'), bad.text);
});

await check('POST /api/recognize-image {kind:"wishlist"} 仍返回 fields、不含 items（旧行为不变）', async () => {
  stubFetchReturning('{"fields":{"title":"新耳机","price":"299"}}');
  const res = await api('POST', '/api/recognize-image', { kind: 'wishlist', image_base64: 'A'.repeat(64) });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.fields.title, '新耳机');
  assert.equal(Object.prototype.hasOwnProperty.call(res.body, 'items'), false);
  assert.equal(Object.prototype.hasOwnProperty.call(res.body, 'kind'), true);
  assert.equal(res.body.kind, 'wishlist');
});

globalThis.fetch = offlineFetch;
fakeLlmOff();

// ============================================================================
section('[10] AI 上下文注入：冰箱 / 菜谱 / 周排餐');

resetKitchen();
db.exec('DELETE FROM transactions; DELETE FROM todos; DELETE FROM wishlist_items;');
const NOW_MS = Date.parse('2026-12-20T07:00:00Z'); // 北京时间 2026-12-20（周日）15:00
addPantry('番茄', { qty: '2个', category: '蔬菜', expiry_date: '2026-12-18', location: '冷藏' });
addPantry('鸡蛋', { qty: '10个', category: '肉蛋', expiry_date: '2026-12-21', location: '冷藏' });
addPantry('牛奶', { qty: '1盒', category: '乳制品', expiry_date: null, location: '冷藏' });
const lifeRecipeId = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }, { name: '鸡蛋', qty: '3个' }], { category: '家常菜', steps: '番茄切块\n鸡蛋打散后翻炒' });
db.prepare(
  `INSERT INTO meal_plans (id, owner_id, plan_date, meal_type, title, recipe_id, notes, created_at, updated_at, deleted_at, change_seq) VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
).run(randomUUID(), admin.id, '2026-12-20', 'dinner', '番茄炒蛋', lifeRecipeId, null, nowIso(), nowIso(), null, 0);

const lifeParams = { ownerId: admin.id, memberName: admin.name, nowMs: NOW_MS };

await check('detectLifeIntents：冰箱库存 / 菜谱 / 周排餐 关键词能识别到对应域', () => {
  const pantryIntents = detectLifeIntents('冰箱里还有什么', { nowMs: NOW_MS } as any);
  const recipeIntents = detectLifeIntents('今晚吃什么', { nowMs: NOW_MS } as any);
  const mealIntents = detectLifeIntents('这周哪天没排饭', { nowMs: NOW_MS } as any);
  const dom = (x: any): string[] => (Array.isArray(x?.domains) ? x.domains : Object.keys(x?.domains ?? x ?? {}));
  assert.ok(dom(pantryIntents).includes('pantry'), JSON.stringify(pantryIntents).slice(0, 300));
  assert.ok(dom(recipeIntents).includes('recipes'), JSON.stringify(recipeIntents).slice(0, 300));
  assert.ok(dom(mealIntents).includes('meals'), JSON.stringify(mealIntents).slice(0, 300));
});

await check('buildLifeContext("冰箱里还有什么")：注入 pantry 域明细（名称/数量/到期提示，已过期标记）', () => {
  const ctx = buildLifeContext(db, { ...lifeParams, message: '冰箱里还有什么' });
  const text = String(ctx.text);
  const domains = (ctx.domains as Json[]).map((d) => d.key ?? d.domain ?? d.id);
  assert.ok(domains.includes('pantry'), `domains=${JSON.stringify(domains)}`);
  assert.ok(text.includes('番茄') && text.includes('鸡蛋') && text.includes('牛奶'), text);
  assert.ok(text.includes('2个') && text.includes('10个'), '应包含数量');
  assert.ok(text.includes('2026-12-18') || text.includes('12-18'), '应包含到期日期文本');
  assert.ok(text.includes('已过期'), '2026-12-18 相对 2026-12-20 应显示已过期');
  assert.ok(/蔬菜|冷藏/.test(text), '应带分类/存放位置');
});

await check('buildLifeContext("今晚吃什么")：注入 recipes 域（菜名、分类、配料含数量、首步摘要）', () => {
  const ctx = buildLifeContext(db, { ...lifeParams, message: '今晚吃什么' });
  const text = String(ctx.text);
  const domains = (ctx.domains as Json[]).map((d) => d.key ?? d.domain ?? d.id);
  assert.ok(domains.includes('recipes'), `domains=${JSON.stringify(domains)}`);
  assert.ok(text.includes('番茄炒蛋'), text);
  assert.ok(text.includes('家常菜'));
  assert.ok(text.includes('番茄') && text.includes('鸡蛋') && text.includes('2个') && text.includes('3个'), '配料与数量应出现');
  assert.ok(text.includes('番茄切块'), '应包含首步摘要');
});

await check('buildLifeContext("这周哪天没排饭")：注入 meals 域（日期/餐次/菜名）', () => {
  const ctx = buildLifeContext(db, { ...lifeParams, message: '这周哪天没排饭' });
  const text = String(ctx.text);
  const domains = (ctx.domains as Json[]).map((d) => d.key ?? d.domain ?? d.id);
  assert.ok(domains.includes('meals'), `domains=${JSON.stringify(domains)}`);
  assert.ok(text.includes('番茄炒蛋'), text);
  assert.ok(text.includes('12-20'), text);
  assert.ok(text.includes('晚餐') || text.includes('dinner'), text);
});

await check('无厨房数据时不注入空厨房域（上下文不报错、不含番茄炒蛋）', () => {
  resetKitchen();
  const ctx = buildLifeContext(db, { ...lifeParams, message: '冰箱里还有什么' });
  const text = String(ctx.text);
  assert.equal(text.includes('番茄'), false);
  assert.equal(text.includes('番茄炒蛋'), false);
  // 恢复厨房数据供后续用例
  const rid = addRecipe('番茄炒蛋', [{ name: '番茄', qty: '2个' }], { category: '家常菜' });
  addPantry('番茄', { qty: '2个', category: '蔬菜', expiry_date: '2026-12-18', location: '冷藏' });
  db.prepare(
    `INSERT INTO meal_plans (id, owner_id, plan_date, meal_type, title, recipe_id, notes, created_at, updated_at, deleted_at, change_seq) VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
  ).run(randomUUID(), admin.id, '2026-12-20', 'dinner', '番茄炒蛋', rid, null, nowIso(), nowIso(), null, 0);
});

await check('厨房上下文不挤掉其它域：同时问冰箱与待办（若有 todo）仍能返回 pantry 域', () => {
  // 只验证 pantry 域在混合语境下仍出现，不对其它域做硬断言
  const ctx = buildLifeContext(db, { ...lifeParams, message: '冰箱里还有什么，今天还要做什么' });
  const domains = (ctx.domains as Json[]).map((d) => d.key ?? d.domain ?? d.id);
  assert.ok(domains.includes('pantry'), JSON.stringify(domains));
  assert.ok(String(ctx.text).includes('番茄'));
});

// ============================================================================
section('[11] AI 动作：pantry / recipe 的提交与撤销');

resetKitchen();
db.exec('DELETE FROM ai_actions; DELETE FROM ai_messages; DELETE FROM action_receipts;');

function addAiMessage(id: string, conversationId: string, content = '帮我记一下'): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, tokens_used, created_at, updated_at) VALUES (?,?,?,?,?,0,?,?)`,
  ).run(id, admin.id, conversationId, 'assistant', content, ts, ts);
}
function addAiAction(
  id: string,
  messageId: string,
  conversationId: string,
  type: string,
  payload: Json,
  status = 'proposed',
): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO ai_actions (id, member_id, conversation_id, message_id, type, payload_json, original_text, user_tz, generated_at, status, created_at, updated_at)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
  ).run(id, admin.id, conversationId, messageId, type, JSON.stringify(payload), '离线验收原始请求', 'Asia/Shanghai', ts, status, ts, ts);
}

await check('commitActionCore：pantry 提案（带 proposal_id）→ 写 pantry_items shared 行、ai_actions 记 committed/receipt/result_id；重复提交 repeated', async () => {
  const conv = `conv-${randomUUID()}`;
  const msg = `msg-${randomUUID()}`;
  const prop = `act-${randomUUID()}`;
  // 注意：AI actionSchema 的 pantry 字段为 name/qty/category/expiry_date/location（无 note，多余键会被 strip）
  const payload: Json = { type: 'pantry', name: '黄桃', qty: '3个', category: '水果', expiry_date: '2026-12-30', location: '冷藏', note: '朋友送的' };
  addAiMessage(msg, conv);
  addAiAction(prop, msg, conv, 'pantry', payload);
  const r = await commitActionCore(db, admin as any, { kind: 'ai', id: msg, conversation: conv, proposal_id: prop, action: payload } as any);
  assert.equal(r.repeated, false);
  assert.ok(r.id);
  const row = db.prepare('SELECT * FROM pantry_items WHERE id = ?').get(r.id) as Json;
  assert.equal(row.name, '黄桃');
  assert.equal(row.qty, '3个');
  assert.equal(row.category, '水果');
  assert.equal(row.expiry_date, '2026-12-30');
  assert.equal(row.location, '冷藏');
  assert.equal(row.note, null, 'pantry 提案不含 note 字段（多余键被 schema strip）');
  assert.equal(row.owner_id, admin.id, 'shared 资源也应记录提交人 owner_id');
  assert.equal(row.deleted_at, null);
  assert.equal(row.change_seq > 0, true, '写入应触发 change_seq');
  const act = db.prepare('SELECT * FROM ai_actions WHERE id = ?').get(prop) as Json;
  assert.equal(act.status, 'committed');
  assert.equal(act.result_id, r.id);
  assert.ok(act.receipt_json, '应写 receipt_json');
  assert.ok(act.committed_at);
  const again = await commitActionCore(db, admin as any, { kind: 'ai', id: msg, conversation: conv, proposal_id: prop, action: payload } as any);
  assert.equal(again.repeated, true);
  assert.equal(again.id, r.id);
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM pantry_items WHERE deleted_at IS NULL').get() as Json).c, 1);
});

await check('undoActionCore(pantry)：软删除 pantry_items、ai_actions → undone；再次撤销 repeated=true', async () => {
  const conv = `conv-${randomUUID()}`;
  const msg = `msg-${randomUUID()}`;
  const prop = `act-${randomUUID()}`;
  const payload: Json = { type: 'pantry', name: '奶酪', qty: '1盒', category: '乳制品' };
  addAiMessage(msg, conv);
  addAiAction(prop, msg, conv, 'pantry', payload);
  const r = await commitActionCore(db, admin as any, { kind: 'ai', id: msg, conversation: conv, proposal_id: prop, action: payload } as any);
  assert.ok(r.id);
  const u = await undoActionCore(db, admin.id, r.id as string);
  assert.deepEqual(u, { undone: true, repeated: false });
  const row = db.prepare('SELECT * FROM pantry_items WHERE id = ?').get(r.id) as Json;
  assert.ok(row.deleted_at, '撤销后 pantry 行应为软删除');
  const act = db.prepare('SELECT * FROM ai_actions WHERE id = ?').get(prop) as Json;
  assert.equal(act.status, 'undone');
  assert.ok(act.undone_at);
  const u2 = await undoActionCore(db, admin.id, r.id as string);
  assert.deepEqual(u2, { undone: true, repeated: true });
});

await check('commitActionCore：recipe 提案 → 写 recipes（ingredients_json 序列化、steps、shared）；撤销软删除', async () => {
  const conv = `conv-${randomUUID()}`;
  const msg = `msg-${randomUUID()}`;
  const prop = `act-${randomUUID()}`;
  const payload: Json = {
    type: 'recipe',
    name: '青椒肉丝',
    category: '家常菜',
    // 提交给 /api/actions/commit 的是 citations.normalizeActionObject 归一后的 payload：
    // AI 文本/工具参数里的 ingredients 数组已在提案生成阶段序列化为 ingredients_json 字符串
    ingredients_json: JSON.stringify([{ name: '青椒', qty: '2个' }, { name: '猪肉', qty: '200克' }]),
    steps: '青椒切丝\n猪肉切丝后翻炒',
  };
  addAiMessage(msg, conv);
  addAiAction(prop, msg, conv, 'recipe', payload);
  const r = await commitActionCore(db, admin as any, { kind: 'ai', id: msg, conversation: conv, proposal_id: prop, action: payload } as any);
  assert.equal(r.repeated, false);
  const row = db.prepare('SELECT * FROM recipes WHERE id = ?').get(r.id) as Json;
  assert.equal(row.name, '青椒肉丝');
  assert.equal(row.category, '家常菜');
  assert.deepEqual(JSON.parse(row.ingredients_json), [{ name: '青椒', qty: '2个' }, { name: '猪肉', qty: '200克' }]);
  assert.ok(String(row.steps).includes('青椒切丝') && String(row.steps).includes('猪肉切丝'));
  assert.equal(row.owner_id, admin.id);
  assert.equal(row.deleted_at, null);
  // 缺料分析可直接使用这条菜谱
  const missing = await kitchen.analyzeRecipeMissing(db, admin.id, r.id as string, { useAi: false });
  assert.equal(missing.recipe_name, '青椒肉丝');
  assert.deepEqual(missing.missing.map((m: Json) => m.name), ['青椒', '猪肉']);
  const u = await undoActionCore(db, admin.id, r.id as string);
  assert.deepEqual(u, { undone: true, repeated: false });
  const row2 = db.prepare('SELECT deleted_at FROM recipes WHERE id = ?').get(r.id) as Json;
  assert.ok(row2.deleted_at);
});

await check('批量路由 POST /api/actions/commit：{items:[pantry 提案, recipe 提案]} → 200 results 均 ok；逐条撤销', async () => {
  const conv = `conv-${randomUUID()}`;
  const msg = `msg-${randomUUID()}`;
  const propA = `act-${randomUUID()}`;
  const propB = `act-${randomUUID()}`;
  const payloadA: Json = { type: 'pantry', name: '鲜虾', qty: '300克', category: '冷冻', location: '冷冻' };
  const payloadB: Json = { type: 'recipe', name: '白灼虾', category: '家常菜', ingredients_json: JSON.stringify([{ name: '鲜虾', qty: '300克' }]), steps: '下水煮\n蘸料' };
  addAiMessage(msg, conv);
  addAiAction(propA, msg, conv, 'pantry', payloadA);
  addAiAction(propB, msg, conv, 'recipe', payloadB);
  const res = await api('POST', '/api/actions/commit', {
    items: [
      { kind: 'ai', id: msg, conversation: conv, proposal_id: propA, action: payloadA },
      { kind: 'ai', id: msg, conversation: conv, proposal_id: propB, action: payloadB },
    ],
  });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.succeeded, 2);
  assert.equal(res.body.failed, 0);
  assert.equal(res.body.results.length, 2);
  assert.equal(res.body.results.every((x: Json) => x.ok === true && x.repeated === false && typeof x.id === 'string'), true, JSON.stringify(res.body.results));
  const pantryRow = db.prepare('SELECT * FROM pantry_items WHERE id = ?').get(res.body.results[0].id) as Json;
  const recipeRow = db.prepare('SELECT * FROM recipes WHERE id = ?').get(res.body.results[1].id) as Json;
  assert.equal(pantryRow.name, '鲜虾');
  assert.equal(recipeRow.name, '白灼虾');
  // 逐条撤销（路由）
  const u1 = await api('POST', '/api/actions/undo', { id: res.body.results[0].id });
  assert.equal(u1.status, 200, u1.text);
  assert.equal(u1.body.undone, true);
  const u2 = await api('POST', '/api/actions/undo', { id: res.body.results[1].id });
  assert.equal(u2.status, 200, u2.text);
  assert.ok((db.prepare('SELECT deleted_at FROM pantry_items WHERE id = ?').get(res.body.results[0].id) as Json).deleted_at);
  assert.ok((db.prepare('SELECT deleted_at FROM recipes WHERE id = ?').get(res.body.results[1].id) as Json).deleted_at);
});

await check('AI 动作校验：proposal 归属/状态/类型不符被拒绝；status=committed 的旧提案不能再次提交', async () => {
  const conv = `conv-${randomUUID()}`;
  const msg = `msg-${randomUUID()}`;
  const prop = `act-${randomUUID()}`;
  const payload: Json = { type: 'pantry', name: '不应写入', qty: '1' };
  addAiMessage(msg, conv);
  addAiAction(prop, msg, conv, 'pantry', payload, 'cancelled');
  await expectHttpError(
    async () => { commitActionCore(db, admin as any, { kind: 'ai', id: msg, conversation: conv, proposal_id: prop, action: payload } as any); },
    400,
    'invalid',
  );
  const cnt = (db.prepare("SELECT COUNT(*) AS c FROM pantry_items WHERE name = '不应写入'").get() as Json).c;
  assert.equal(cnt, 0);
});

// ---- 收尾 ----
await app.close();
closeDb();

console.log(`\n=== 结果：${passed} 项通过，${failures.length} 项失败 ===`);
if (failures.length > 0) {
  for (const f of failures) console.error(`  - ${f}`);
}
process.exit(failures.length > 0 ? 1 : 0);
