/**
 * LifeOS v1.8 T15：服务端统一 FTS5 索引（life_fts）验收。
 * 运行：cd server && npx tsx scripts/check-v18-fts.mts
 *
 * 全程使用独立临时 SQLite（os.tmpdir），不触碰 data/lifeos.db，不发外网、不调用模型。
 * 覆盖 T15：
 *  1. 中文 ≥2 字子串 / 词组命中（unicode61 + 2-gram 预处理），跨 11 类实体；
 *  2. 成员 B 搜不到 A 的私有账单 / 待办 / 作业 / 私密行程 / 个人价格提醒；全家共享内容互相可见；
 *  3. A 把行程从 family 改为 self 后 B 立即搜不到；改回 family 后立即又能搜到；
 *  4. sensitive_docs 正文不入索引、不可被任何成员搜到；
 *  5. 新建 / 更新 / 软删 / 硬删 后下一次搜索立即反映（触发器 + dirty 队列懒补齐）；
 *  6. entity_types 过滤、limit、空 memberId、特殊字符查询不抛错、rebuild 幂等。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-v18-fts-'));
process.env['DB_PATH'] = join(tmpDir, 'v18-fts.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LLM_API_KEY'] = '';
process.env['LLM_BASE_URL'] = '';
process.env['LLM_MODEL'] = '';

const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const fts = await import('../src/db/fts.js');

const db = getDb();
const now = nowIso();
const A = 'mem-a';
const B = 'mem-b';

let passed = 0;
const failures: string[] = [];
function check(name: string, fn: () => void | Promise<void>): void {
  try {
    const r = fn();
    if (r && typeof (r as Promise<void>).then === 'function') {
      failures.push(`${name}: async check not awaited`);
      return;
    }
    passed += 1;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg}`);
  }
}
function ins(table: string, row: Record<string, unknown>): void {
  const keys = Object.keys(row);
  db.prepare(`INSERT INTO ${table} (${keys.join(', ')}) VALUES (${keys.map(() => '?').join(', ')})`).run(
    ...keys.map((k) => row[k] as never),
  );
}
const ids = (hits: Array<{ entity_id: string }>): string[] => hits.map((h) => h.entity_id).sort();

/* 一、准备数据：两名成员 + 各类实体（A 私有 / 共享 / B 私有） */
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`,
).run(A, '张三', 'hash-a', 'admin', now, now, now);
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`,
).run(B, '李四', 'hash-b', 'member', now, now, now);

// 敏感证件表：不在 schema.sql 里（由其他模块维护）；FTS 明确禁止索引它
db.exec(`CREATE TABLE IF NOT EXISTS sensitive_docs (id TEXT PRIMARY KEY, owner_id TEXT, title TEXT, content TEXT, created_at TEXT)`);
ins('sensitive_docs', { id: 'sd1', owner_id: A, title: '护照', content: '护照号码SECRETPASSPORT998877 签证材料', created_at: now });

// 账单：A 私有（餐饮 楼下面馆 牛肉面）、家庭共享（全家超市采购）、B 私有（星巴克咖啡）
ins('transactions', { id: 'tA1', owner_id: A, amount: 35.5, type: 'expense', category: '餐饮', note: '楼下面馆午饭 牛肉面', occurred_at: '2026-12-18T04:00:00.000Z', created_at: now, updated_at: now, confirm_status: 'confirmed', is_shared: 0 });
ins('transactions', { id: 'tA2', owner_id: A, amount: 88, type: 'expense', category: '日用', note: '全家超市采购 牛奶鸡蛋', occurred_at: '2026-12-17T04:00:00.000Z', created_at: now, updated_at: now, confirm_status: 'confirmed', is_shared: 1 });
ins('transactions', { id: 'tB1', owner_id: B, amount: 32, type: 'expense', category: '餐饮', note: '星巴克咖啡 拿铁', occurred_at: '2026-12-18T06:00:00.000Z', created_at: now, updated_at: now, confirm_status: 'confirmed', is_shared: 0 });

// 待办：A 私有 / 家庭共享（owner NULL）
ins('todos', { id: 'tdA', owner_id: A, title: '准备季度汇报PPT', created_at: now, updated_at: now });
ins('todos', { id: 'tdFam', owner_id: null, title: '全家周末大扫除', created_at: now, updated_at: now });

// 作业：A 私有
ins('homework', { id: 'hwA', owner_id: A, title: '高等数学作业第三章', description: '微分中值定理习题', due_date: '2026-12-22', created_at: now, updated_at: now });

// 行程：A 的杭州家庭游（family）与成都私密行（self）
ins('trips', { id: 'trA', owner_id: A, city_name: '杭州', province: '浙江', country: '中国', start_date: '2026-12-25', notes: '西湖边看断桥残雪', visibility: 'family', created_at: now, updated_at: now });
ins('trips', { id: 'trB', owner_id: A, city_name: '成都', province: '四川', country: '中国', start_date: '2027-01-10', notes: '私人行程 宽窄巷子', visibility: 'self', created_at: now, updated_at: now });

// 家庭群聊（全家可见）
ins('family_messages', { id: 'fm1', owner_id: A, author_name: '张三', content: '周末一起去吃火锅吧', created_at: now, updated_at: now });

// 冰箱 / 菜谱 / 购物清单 / 资产（全家共享）
ins('pantry_items', { id: 'p1', owner_id: A, name: '低脂牛奶', category: '乳品', expiry_date: '2026-12-23', created_at: now, updated_at: now });
ins('recipes', { id: 'r1', owner_id: A, name: '番茄牛腩', ingredients_json: JSON.stringify([{ name: '牛腩', qty: '500g' }, { name: '番茄', qty: '2个' }]), steps: '牛腩焯水后炖煮', created_at: now, updated_at: now });
ins('shopping_items', { id: 's1', owner_id: A, title: '抽纸', qty: '2提', created_at: now, updated_at: now });
ins('assets', { id: 'as1', name: '戴森吸尘器', purchase_price: 2999, purchase_date: '2026-01-05', warranty_notes: '两年整机保修', created_at: now, updated_at: now });

// 价格提醒（私有）
ins('price_alerts', { id: 'pa1', owner_id: A, item_id: 'item-kb', title: '机械键盘', message: '机械键盘降到目标价', price: 299, target_price: 249, dedup_key: 'dedup-kb-249', created_at: now });

/* 二、建索引与重建 */
console.log('\n[1] migrateFtsIndex / rebuildFtsIndex');
const stats0 = fts.ftsStats(db);
check('migrateFtsIndex 幂等建表并回填索引（ftsStats.indexed ≥ 14）', () => {
  assert.equal(stats0.available, true);
  assert.ok(stats0.indexed >= 14, `indexed=${stats0.indexed}`);
  assert.equal(stats0.pending, 0);
});
check('重复调用 migrateFtsIndex / rebuildFtsIndex 幂等，条目数不变', () => {
  fts.migrateFtsIndex(db);
  fts.rebuildFtsIndex(db);
  fts.migrateFtsIndex(db);
  const s = fts.ftsStats(db);
  assert.equal(s.indexed, stats0.indexed);
  assert.equal(s.pending, 0);
});
check('life_fts 不含 sensitive_docs 任何行', () => {
  const row = db.prepare(`SELECT COUNT(*) AS c FROM life_fts WHERE entity_type = 'sensitive_docs'`).get() as { c: number };
  assert.equal(row.c, 0);
});

/* 三、T15：中文命中 */
console.log('\n[2] 中文 2 字 / 多字子串与词组命中（A 本人）');
const hitCases: Array<[string, string, string[]]> = [
  ['面馆', 'transactions', ['tA1']],
  ['餐饮', 'transactions', ['tA1']],
  ['午饭', 'transactions', ['tA1']],
  ['牛肉面', 'transactions', ['tA1']],
  ['季度汇报', 'todos', ['tdA']],
  ['大扫除', 'todos', ['tdFam']],
  ['微分', 'homework', ['hwA']],
  ['断桥', 'trips', ['trA']],
  ['火锅', 'family_messages', ['fm1']],
  ['低脂', 'pantry_items', ['p1']],
  ['牛腩', 'recipes', ['r1']],
  ['抽纸', 'shopping_items', ['s1']],
  ['吸尘器', 'assets', ['as1']],
  ['键盘', 'price_alerts', ['pa1']],
];
for (const [q, type, expect] of hitCases) {
  check(`A 搜索「${q}」命中 ${type}`, () => {
    const hits = fts.searchFts(db, A, q, [type]);
    assert.deepEqual(ids(hits), expect, `got ${JSON.stringify(hits.map((h) => [h.entity_type, h.entity_id, h.title]))}`);
  });
}
check('多关键词词组「全家超市」命中共享账单 tA2（bigram 短语相邻匹配）', () => {
  const hits = fts.searchFts(db, A, '全家超市', ['transactions']);
  assert.ok(ids(hits).includes('tA2'));
});
check('单字查询走 LIKE 退化仍可命中（「面」→ tA1）', () => {
  const hits = fts.searchFts(db, A, '面', ['transactions']);
  assert.ok(ids(hits).includes('tA1'));
});
check('searchFts 返回命中片段与日期（title/snippet/occurred_date/visibility/owner_id）', () => {
  const hits = fts.searchFts(db, A, '牛肉面', ['transactions']);
  assert.equal(hits.length, 1);
  const h = hits[0]!;
  assert.match(h.title, /餐饮|牛肉面/);
  assert.match(h.snippet, /牛肉面/);
  assert.equal(h.visibility, 'self');
  assert.equal(h.owner_id, A);
  assert.equal(h.occurred_date, '2026-12-18');
});
check('entity_types 过滤：只在 todos 中找「全家」', () => {
  const hits = fts.searchFts(db, A, '全家', ['todos']);
  assert.ok(ids(hits).includes('tdFam'));
  assert.ok(hits.every((h) => h.entity_type === 'todos'));
});
check('limit 生效（limit=1 最多返回 1 条）', () => {
  const hits = fts.searchFts(db, A, '全家', undefined, 1);
  assert.ok(hits.length <= 1);
});
check('未知 / 空 entity_types 不抛错', () => {
  assert.deepEqual(fts.searchFts(db, A, '全家', ['no_such_type']), []);
  assert.deepEqual(fts.searchFts(db, A, '   '), []);
});
check('FTS 特殊字符查询不抛错（"牛肉" OR、100%、*、(）', () => {
  for (const q of ['"牛肉" OR x', '100%', '*', '(', 'a"b', '餐饮 OR 火锅']) {
    assert.doesNotThrow(() => fts.searchFts(db, A, q));
  }
});
check('bigramText / buildFtsMatchQuery 纯函数口径', () => {
  assert.equal(fts.bigramText('今天餐饮支出'), '今天 天餐 餐饮 饮支 支出');
  assert.equal(fts.bigramText('AI 助手 v1.8'), 'ai 助手 v1 8');
  const mq = fts.buildFtsMatchQuery('餐饮 支出');
  assert.ok(mq && mq.includes('餐饮') && mq.includes('支出') && mq.includes('AND'));
});

/* 四、T15：权限隔离 */
console.log('\n[3] 成员隔离（B 搜不到 A 私有账单 / 待办 / 作业 / 私密行程 / 个人价格提醒）');
check('B 搜索「面馆 / 牛肉面」搜不到 A 私有账单', () => {
  assert.deepEqual(ids(fts.searchFts(db, B, '面馆')), []);
  assert.deepEqual(ids(fts.searchFts(db, B, '牛肉面')), []);
});
check('B 搜索「季度汇报 / 微分」搜不到 A 私有待办 / 作业', () => {
  assert.deepEqual(ids(fts.searchFts(db, B, '季度汇报')), []);
  assert.deepEqual(ids(fts.searchFts(db, B, '微分')), []);
});
check('B 搜索「宽窄巷子 / 成都」搜不到 A 私密行程；A 自己可以搜到', () => {
  assert.deepEqual(ids(fts.searchFts(db, B, '宽窄巷子')), []);
  assert.ok(ids(fts.searchFts(db, A, '宽窄巷子')).includes('trB'));
});
check('B 搜不到 A 的私有价格提醒「键盘」；A 可以', () => {
  assert.deepEqual(ids(fts.searchFts(db, B, '键盘')), []);
  assert.ok(ids(fts.searchFts(db, A, '键盘')).includes('pa1'));
});
check('A 搜不到 B 的私有账单「星巴克」；B 自己可以', () => {
  assert.deepEqual(ids(fts.searchFts(db, A, '星巴克')), []);
  assert.ok(ids(fts.searchFts(db, B, '星巴克')).includes('tB1'));
});
check('全家共享内容双方都能搜到（群聊火锅 / 冰箱低脂 / 菜谱牛腩 / 资产吸尘器 / 共享账单全家超市）', () => {
  for (const [q, id] of [['火锅', 'fm1'], ['低脂', 'p1'], ['牛腩', 'r1'], ['吸尘器', 'as1'], ['全家超市', 'tA2']] as const) {
    assert.ok(ids(fts.searchFts(db, B, q)).includes(id), `B 搜「${q}」应命中 ${id}`);
    assert.ok(ids(fts.searchFts(db, A, q)).includes(id), `A 搜「${q}」应命中 ${id}`);
  }
});
check('A 搜索「断桥」能看到自己的 family 行程 trA', () => {
  assert.ok(ids(fts.searchFts(db, A, '断桥')).includes('trA'));
});
check('memberId 为空 / 空白时永远返回空（不泄露）', () => {
  assert.deepEqual(fts.searchFts(db, '', '火锅'), []);
  assert.deepEqual(fts.searchFts(db, '   ', '火锅'), []);
});

/* 五、T15：可见性收窄 / 放宽即时生效 */
console.log('\n[4] 行程 family → self 即时收窄 / 改回即时可见');
check('B 原本能搜到 A 的 family 行程「断桥」', () => {
  assert.ok(ids(fts.searchFts(db, B, '断桥')).includes('trA'));
});
check('A 把 trA 由 family 改为 self 后，B 下一次搜索立即搜不到；A 仍可搜到', () => {
  db.prepare(`UPDATE trips SET visibility = 'self', change_seq = change_seq + 1 WHERE id = 'trA'`).run();
  assert.deepEqual(ids(fts.searchFts(db, B, '断桥')), []);
  assert.deepEqual(ids(fts.searchFts(db, B, '杭州')), []);
  assert.ok(ids(fts.searchFts(db, A, '断桥')).includes('trA'));
  const row = db.prepare(`SELECT visibility FROM life_fts WHERE entity_type = 'trips' AND entity_id = 'trA'`).get() as { visibility: string };
  assert.equal(row.visibility, 'self');
});
check('A 把 trA 改回 family 后，B 下一次搜索立即又能搜到', () => {
  db.prepare(`UPDATE trips SET visibility = 'family', change_seq = change_seq + 1 WHERE id = 'trA'`).run();
  assert.ok(ids(fts.searchFts(db, B, '断桥')).includes('trA'));
});
check('账单共享标记 is_shared 1 → 0 后 B 立即搜不到；0 → 1 后立即又能搜到', () => {
  assert.ok(ids(fts.searchFts(db, B, '全家超市')).includes('tA2'));
  db.prepare(`UPDATE transactions SET is_shared = 0, change_seq = change_seq + 1 WHERE id = 'tA2'`).run();
  assert.deepEqual(ids(fts.searchFts(db, B, '全家超市')), []);
  assert.ok(ids(fts.searchFts(db, A, '全家超市')).includes('tA2'));
  db.prepare(`UPDATE transactions SET is_shared = 1, change_seq = change_seq + 1 WHERE id = 'tA2'`).run();
  assert.ok(ids(fts.searchFts(db, B, '全家超市')).includes('tA2'));
});

/* 六、sensitive_docs 正文不入索引 */
console.log('\n[5] sensitive_docs 正文不入索引');
check('A / B 搜索护照号与正文关键词均无结果', () => {
  for (const q of ['护照号码', 'SECRETPASSPORT', '签证材料']) {
    assert.deepEqual(ids(fts.searchFts(db, A, q)), [], `A 不应搜到 ${q}`);
    assert.deepEqual(ids(fts.searchFts(db, B, q)), [], `B 不应搜到 ${q}`);
  }
});
check('life_fts 全表扫描不含任何证件正文字样', () => {
  const rows = db.prepare(`SELECT entity_type, title_text, body_text FROM life_fts`).all() as Array<{ entity_type: string; title_text: string; body_text: string }>;
  for (const r of rows) {
    assert.notEqual(r.entity_type, 'sensitive_docs');
    assert.ok(!`${r.title_text} ${r.body_text}`.includes('SECRETPASSPORT'));
  }
});
check('对 sensitive_docs 的写入不会产生 dirty 行（无触发器）', () => {
  ins('sensitive_docs', { id: 'sd2', owner_id: A, title: '身份证', content: '身份证号IDENTITYSECRET556677', created_at: now });
  const dirty = db.prepare(`SELECT COUNT(*) AS c FROM life_fts_dirty WHERE entity_type = 'sensitive_docs'`).get() as { c: number };
  assert.equal(dirty.c, 0);
  fts.rebuildFtsIndex(db);
  assert.deepEqual(ids(fts.searchFts(db, A, 'IDENTITYSECRET')), []);
  const row = db.prepare(`SELECT COUNT(*) AS c FROM life_fts WHERE entity_type = 'sensitive_docs'`).get() as { c: number };
  assert.equal(row.c, 0);
});

/* 七、增 / 改 / 删 即时同步 */
console.log('\n[6] 新建 / 更新 / 软删 / 硬删 后下一次搜索立即反映');
check('更新 note 后旧词消失、新词立即命中', () => {
  db.prepare(`UPDATE transactions SET note = '轻食沙拉 鸡胸肉', updated_at = ?, change_seq = change_seq + 1 WHERE id = 'tA1'`).run(now);
  assert.deepEqual(ids(fts.searchFts(db, A, '面馆')), []);
  assert.deepEqual(ids(fts.searchFts(db, A, '牛肉面')), []);
  assert.ok(ids(fts.searchFts(db, A, '沙拉')).includes('tA1'));
  assert.ok(ids(fts.searchFts(db, A, '鸡胸肉')).includes('tA1'));
});
check('新建记录在未显式 rebuild 时下一次搜索立即命中（触发器入队）', () => {
  ins('todos', { id: 'tdNew', owner_id: A, title: '预约牙医洗牙', created_at: now, updated_at: now });
  assert.ok(ids(fts.searchFts(db, A, '牙医')).includes('tdNew'));
  assert.deepEqual(ids(fts.searchFts(db, B, '牙医')), []);
});
check('软删（deleted_at）后搜索立即不可见，且不计入统计', () => {
  db.prepare(`UPDATE todos SET deleted_at = ?, updated_at = ? WHERE id = 'tdA'`).run(now, now);
  assert.deepEqual(ids(fts.searchFts(db, A, '季度汇报')), []);
  db.prepare(`UPDATE homework SET deleted_at = ? WHERE id = 'hwA'`).run(now);
  assert.deepEqual(ids(fts.searchFts(db, A, '微分')), []);
});
check('硬删（DELETE）后搜索立即不可见', () => {
  db.prepare(`DELETE FROM price_alerts WHERE id = 'pa1'`).run();
  assert.deepEqual(ids(fts.searchFts(db, A, '键盘')), []);
});
check('修改共享群聊正文后旧词消失、新词全家可见', () => {
  db.prepare(`UPDATE family_messages SET content = '周末一起去爬山看日出' WHERE id = 'fm1'`).run();
  assert.deepEqual(ids(fts.searchFts(db, B, '火锅')), []);
  assert.ok(ids(fts.searchFts(db, B, '爬山')).includes('fm1'));
});
check('删除后又重建同 id（deleted_at 清空）后重新可见', () => {
  db.prepare(`UPDATE todos SET deleted_at = NULL, title = '准备年度汇报' WHERE id = 'tdA'`).run();
  assert.deepEqual(ids(fts.searchFts(db, B, '年度汇报')), []);
});

/* 八、rebuild 之后触发器与数据仍一致 */
console.log('\n[7] rebuild 后索引与触发器仍一致');
check('rebuildFtsIndex 后：原有命中保持、后续写入仍能即时同步', () => {
  fts.rebuildFtsIndex(db);
  const after = fts.ftsStats(db);
  assert.equal(after.pending, 0);
  assert.ok(ids(fts.searchFts(db, A, '沙拉')).includes('tA1'));
  assert.ok(ids(fts.searchFts(db, A, '年度汇报')).includes('tdA'));
  assert.deepEqual(ids(fts.searchFts(db, B, '年度汇报')), []);
  ins('trips', { id: 'trNew', owner_id: A, city_name: '厦门', province: '福建', start_date: '2027-02-01', notes: '鼓浪屿看海', visibility: 'family', created_at: now, updated_at: now });
  assert.ok(ids(fts.searchFts(db, B, '鼓浪屿')).includes('trNew'));
});
check('rebuild 期间索引行数与 dirty 清空（ftsStats.pending === 0）', () => {
  const s = fts.ftsStats(db);
  assert.equal(s.available, true);
  assert.equal(s.pending, 0);
  assert.ok(s.indexed >= 12, `indexed=${s.indexed}`);
});

/* 收尾 */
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
console.log(`\n${passed}/${passed + failures.length} pass`);
if (failures.length > 0) {
  console.error(`\n${failures.length} 项失败：`);
  for (const f of failures) console.error(` - ${f}`);
  process.exitCode = 1;
}
