/**
 * LifeOS v2.0「全局一搜直达」服务端验收：npx tsx scripts/check-v18-search.mts
 *
 * 全程使用 mkdtempSync 创建的临时 SQLite，不触碰 server/data/lifeos.db，不发外网。
 * 通过 buildApp() + app.inject(X-API-Key) 走真实 HTTP 管线（鉴权钩子 / 错误包络）。
 * 若 app.ts 尚未注册 /api/search（lead 未合入 patch），脚本内临时 registerSearchRoutes(app) 兜底。
 *
 * 覆盖：
 *  1. 家庭可见记录（共享账单 / 无主待办 / family 行程 / family 票据 / 家庭消息 / 资产 / 冰箱 / 菜谱 / 购物）全家可搜；
 *  2. 成员 B 搜不到成员 A 的私有交易 / 待办 / self 行程 / self 资产文档 / 个人价格提醒；
 *  3. 可见性 family → self（或交易 is_shared 1 → 0）后 B 立即搜不到，改回后又能搜到；A 始终可见；
 *  4. sensitive_docs 永不出现；
 *  5. 空 / 缺失 / 纯空白 q → 400 { error:'invalid_query', message }；无 Key → 401；q 两侧空白被 trim；
 *  6. types 过滤生效、白名单外类型忽略、仅非法类型时不过滤；
 *  7. limit 默认 10、夹在 1..20（上限 20、0/-5 → 1、非数字 → 默认 10）；
 *  8. 结果带 entityType / entityTypeLabel / entityId / title / snippet / date / target；
 *     availableTypes 覆盖全部 FTS_ENTITY_TYPES 且 label 与 FTS_ENTITY_LABELS 一致；target 映射逐类校验。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-search-'));
process.env['DB_PATH'] = join(tmp, 'search.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-search-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { generateApiKey, hashKey } = await import('../src/auth/index.js');
const fts = await import('../src/db/fts.js');
const { registerSearchRoutes, SEARCH_TARGETS } = await import('../src/routes/search.js');

let passed = 0;
const failures: string[] = [];
function expect(name: string, cond: boolean, detail = ''): void {
  if (cond) {
    passed += 1;
    console.log(`  PASS  ${name}`);
  } else {
    failures.push(`${name}${detail ? `: ${detail}` : ''}`);
    console.error(`  FAIL  ${name}${detail ? `  << ${detail}` : ''}`);
  }
}

let app: any; // eslint-disable-line @typescript-eslint/no-explicit-any
let db: any; // eslint-disable-line @typescript-eslint/no-explicit-any

try {
  bootstrapAdmin();
  app = await buildApp();
  if (!app.hasRoute({ method: 'GET', url: '/api/search' })) {
    registerSearchRoutes(app);
    console.log('NOTE  app.ts 尚未注册 /api/search，脚本内已临时 registerSearchRoutes(app)');
  } else {
    console.log('NOTE  app.ts 已注册 /api/search，走真实接线');
  }
  db = getDb();

  const now = new Date().toISOString();
  const adminId = (db.prepare(`SELECT id FROM members WHERE role = 'admin' ORDER BY created_at LIMIT 1`).get() as { id: string }).id;
  const A = adminId;
  const keyB = generateApiKey();
  const B = 'mem-search-b';
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
  ).run(B, '小美', hashKey(keyB), now, now, now);

  const HA = { 'x-api-key': process.env['LIFEOS_ADMIN_KEY']!, 'content-type': 'application/json' };
  const HB = { 'x-api-key': keyB, 'content-type': 'application/json' };
  const J = (s: string): any => { try { return JSON.parse(s); } catch { return null; } }; // eslint-disable-line @typescript-eslint/no-explicit-any
  const get = (url: string, h: Record<string, string> = HA) => app.inject({ method: 'GET', url, headers: h });
  const search = async (q: string, h: Record<string, string> = HA, extra = '') => {
    const r = await get(`/api/search?q=${encodeURIComponent(q)}${extra}`, h);
    return { status: r.statusCode, body: J(r.body), raw: r.body };
  };

  function ins(table: string, row: Record<string, unknown>): void {
    const keys = Object.keys(row);
    db.prepare(`INSERT INTO ${table} (${keys.join(', ')}) VALUES (${keys.map(() => '?').join(', ')})`).run(
      ...keys.map((k) => row[k] as never),
    );
  }
  const ids = (items: Array<{ entityId: string }>): string[] => (items ?? []).map((i) => i.entityId);

  /* ------------------------------ seed 数据 ------------------------------ */
  // 交易：家庭共享 / A 私有 / B 私有（关键词各不相同）
  ins('transactions', { id: 'tFam', owner_id: A, amount: 128, type: 'expense', category: '餐饮', note: '家庭共享火锅聚餐', occurred_at: '2026-12-17T04:00:00.000Z', created_at: now, updated_at: now, confirm_status: 'confirmed', is_shared: 1 });
  ins('transactions', { id: 'tPrivA', owner_id: A, amount: 66, type: 'expense', category: '娱乐', note: '私房钱影院会员卡', occurred_at: '2026-12-16T04:00:00.000Z', created_at: now, updated_at: now, confirm_status: 'confirmed', is_shared: 0 });
  ins('transactions', { id: 'tPrivB', owner_id: B, amount: 25, type: 'expense', category: '餐饮', note: '小美的星巴克拿铁', occurred_at: '2026-12-16T06:00:00.000Z', created_at: now, updated_at: now, confirm_status: 'confirmed', is_shared: 0 });

  // 待办：家庭（owner NULL）/ A 私有
  ins('todos', { id: 'tdFam', owner_id: null, title: '全家周末大扫除', created_at: now, updated_at: now });
  ins('todos', { id: 'tdPrivA', owner_id: A, title: '私人待办体检预约', created_at: now, updated_at: now });
  ins('todos', { id: 'tdPrivB', owner_id: B, title: '小美的牙医复诊', created_at: now, updated_at: now });

  // 作业：家庭（owner NULL）
  ins('homework', { id: 'hwFam', owner_id: null, title: '高等数学第三章作业', description: '微分中值定理习题', due_date: '2026-12-22', created_at: now, updated_at: now });

  // 行程：A 的 family 行程 / A 的 self 行程 / B 的 self 行程
  ins('trips', { id: 'tripFam', owner_id: A, city_name: '杭州', province: '浙江', country: '中国', start_date: '2026-12-25', notes: '西湖家庭游船', visibility: 'family', created_at: now, updated_at: now });
  ins('trips', { id: 'tripSelfA', owner_id: A, city_name: '成都', province: '四川', country: '中国', start_date: '2027-01-10', notes: '私人行程 宽窄巷子秘密', visibility: 'self', created_at: now, updated_at: now });
  ins('trips', { id: 'tripSelfB', owner_id: B, city_name: '丽江', province: '云南', country: '中国', start_date: '2027-02-01', notes: '小美的丽江独行', visibility: 'self', created_at: now, updated_at: now });

  // 资产（家庭共享）
  ins('assets', { id: 'asFam', name: '戴森吸尘器', purchase_price: 2999, purchase_date: '2026-01-05', warranty_notes: '两年整机保修', created_at: now, updated_at: now });
  ins('assets', { id: 'asPriv', name: '私人笔记本', purchase_price: 12999, purchase_date: '2026-02-05', warranty_notes: '三年上门', created_at: now, updated_at: now });

  // 资产票据：family / self（A）/ self（B）
  ins('asset_documents', { id: 'docFam', asset_id: 'asFam', owner_id: A, title: '客厅电视保修卡', doc_type: 'warranty', file_url: '/media/docFam', ocr_summary: '整机三年保修', visibility: 'family', created_at: now, updated_at: now, deleted_at: null });
  ins('asset_documents', { id: 'docSelfA', asset_id: 'asPriv', owner_id: A, title: '私人笔记本发票', doc_type: 'invoice', file_url: '/media/docSelfA', ocr_summary: '开票金额12999元', visibility: 'self', created_at: now, updated_at: now, deleted_at: null });
  ins('asset_documents', { id: 'docSelfB', asset_id: 'asPriv', owner_id: B, title: '小美的相机收据', doc_type: 'invoice', file_url: '/media/docSelfB', ocr_summary: '相机镜头套装', visibility: 'self', created_at: now, updated_at: now, deleted_at: null });

  // 家庭消息 / 冰箱 / 菜谱 / 购物清单（家庭共享）
  ins('family_messages', { id: 'fm1', owner_id: A, author_name: '张三', content: '周末全家一起去爬山', created_at: now, updated_at: now });
  ins('pantry_items', { id: 'p1', owner_id: A, name: '低脂牛奶', category: '乳品', expiry_date: '2026-12-23', created_at: now, updated_at: now });
  ins('recipes', { id: 'r1', owner_id: A, name: '番茄牛腩', ingredients_json: JSON.stringify([{ name: '牛腩', qty: '500g' }, { name: '番茄', qty: '2个' }]), steps: '牛腩焯水后炖煮', created_at: now, updated_at: now });
  ins('shopping_items', { id: 's1', owner_id: A, title: '抽纸', qty: '2提', created_at: now, updated_at: now });

  // 价格提醒（私有）
  ins('price_alerts', { id: 'paA', owner_id: A, item_id: 'item-kb', title: '机械键盘降价提醒', message: '机械键盘降到目标价', price: 299, target_price: 249, dedup_key: 'dedup-kb-249', created_at: now });
  ins('price_alerts', { id: 'paB', owner_id: B, item_id: 'item-mouse', title: '小美的鼠标比价提醒', message: '静音鼠标降价', price: 99, target_price: 79, dedup_key: 'dedup-mouse-79', created_at: now });

  // 敏感证件表：不在 schema.sql 内，FTS 明确禁止索引
  db.exec(`CREATE TABLE IF NOT EXISTS sensitive_docs (id TEXT PRIMARY KEY, owner_id TEXT, title TEXT, content TEXT, created_at TEXT)`);
  ins('sensitive_docs', { id: 'sdA', owner_id: A, title: '护照号码 SECRETPASSPORT9988', content: '绝密证件 ZETA9988 护照号码 SECRETPASSPORT9988', created_at: now });

  // 批量待办（家庭共享）用于 limit 测试
  const bulk = db.prepare(`INSERT INTO todos (id, owner_id, title, created_at, updated_at) VALUES (?, NULL, ?, ?, ?)`);
  for (let i = 1; i <= 25; i += 1) bulk.run(`bulk-${String(i).padStart(2, '0')}`, `批量检索条目 编号${String(i).padStart(2, '0')}`, now, now);

  fts.migrateFtsIndex(db);

  /* ------------------------------ 0. 鉴权 / 参数 ------------------------------ */
  console.log('\n[0] 鉴权与参数校验');
  {
    const rNoKey = await get('/api/search?q=%E7%81%AB%E9%94%85%E8%81%9A%E9%A4%90', {});
    expect('无 X-API-Key → 401', rNoKey.statusCode === 401, `${rNoKey.statusCode} ${rNoKey.body}`);
    const rBadKey = await get('/api/search?q=%E7%81%AB%E9%94%85%E8%81%9A%E9%A4%90', { 'x-api-key': 'definitely-wrong-key' });
    expect('错误 X-API-Key → 401', rBadKey.statusCode === 401, `${rBadKey.statusCode}`);

    const rMissing = await get('/api/search', HA);
    const bMissing = J(rMissing.body);
    expect('缺少 q → 400 扁平包络 { error, message }', rMissing.statusCode === 400 && bMissing?.error === 'invalid_query' && typeof bMissing?.message === 'string' && bMissing.message.length > 0, `${rMissing.statusCode} ${rMissing.body}`);

    const rEmpty = await get('/api/search?q=', HA);
    const bEmpty = J(rEmpty.body);
    expect('q= 空串 → 400 invalid_query', rEmpty.statusCode === 400 && bEmpty?.error === 'invalid_query' && typeof bEmpty?.message === 'string', `${rEmpty.statusCode} ${rEmpty.body}`);

    const rBlank = await get('/api/search?q=%20%20%20', HA);
    const bBlank = J(rBlank.body);
    expect('q 纯空白 → 400 invalid_query', rBlank.statusCode === 400 && bBlank?.error === 'invalid_query' && typeof bBlank?.message === 'string', `${rBlank.statusCode} ${rBlank.body}`);
  }

  /* ------------------------------ 1. 家庭可见记录 ------------------------------ */
  console.log('\n[1] 家庭可见记录全家可搜 / 返回契约');
  {
    const a = await search('  火锅聚餐  ', HA);
    expect('q 两侧空白被 trim：query === "火锅聚餐"', a.status === 200 && a.body?.query === '火锅聚餐', JSON.stringify(a.body?.query));
    expect('成员 A 搜到家庭共享交易 tFam', a.status === 200 && ids(a.body?.items).includes('tFam'), a.raw);
    const b = await search('火锅聚餐', HB);
    expect('成员 B 也搜到家庭共享交易 tFam', b.status === 200 && ids(b.body?.items).includes('tFam'), b.raw);

    const item = a.body?.items?.find((i: any) => i.entityId === 'tFam'); // eslint-disable-line @typescript-eslint/no-explicit-any
    expect('item.entityType === "transactions"', item?.entityType === 'transactions', JSON.stringify(item));
    expect('item.entityTypeLabel === "账单"', item?.entityTypeLabel === '账单', JSON.stringify(item?.entityTypeLabel));
    expect('item.title 含 "餐饮"', typeof item?.title === 'string' && item.title.includes('餐饮'), JSON.stringify(item?.title));
    expect('item.snippet 含命中词 "火锅聚餐"', typeof item?.snippet === 'string' && item.snippet.includes('火锅聚餐'), JSON.stringify(item?.snippet));
    expect('item.snippet 长度 ≤ 140 且无换行', typeof item?.snippet === 'string' && item.snippet.length <= 140 && !/[\r\n]/.test(item.snippet), JSON.stringify(item?.snippet));
    expect('item.date === "2026-12-17"（北京时间日期）', item?.date === '2026-12-17', JSON.stringify(item?.date));
    expect('item.target === "transactions"', item?.target === 'transactions', JSON.stringify(item?.target));
    expect('item 含全部契约字段', ['entityType', 'entityTypeLabel', 'entityId', 'title', 'snippet', 'date', 'target'].every((k) => Object.prototype.hasOwnProperty.call(item ?? {}, k)), JSON.stringify(Object.keys(item ?? {})));
    expect('item 不泄露 ownerId / owner_id', item != null && !('ownerId' in item) && !('owner_id' in item) && !('ownerId' in item), JSON.stringify(Object.keys(item ?? {})));
    expect('total === items.length', a.body?.total === a.body?.items?.length, `${a.body?.total} vs ${a.body?.items?.length}`);
    expect('availableTypes 覆盖全部 FTS_ENTITY_TYPES 且 label 一致', Array.isArray(a.body?.availableTypes) && a.body.availableTypes.length === fts.FTS_ENTITY_TYPES.length && fts.FTS_ENTITY_TYPES.every((t: string) => a.body.availableTypes.some((x: any) => x.type === t && x.label === (fts.FTS_ENTITY_LABELS as Record<string, string>)[t])), JSON.stringify(a.body?.availableTypes));

    const famTodoA = await search('全家周末大扫除', HA);
    const famTodoB = await search('全家周末大扫除', HB);
    expect('无主待办 tdFam：A、B 均可搜到', ids(famTodoA.body?.items).includes('tdFam') && ids(famTodoB.body?.items).includes('tdFam'), `${famTodoA.raw} | ${famTodoB.raw}`);

    const famTripA = await search('西湖家庭游船', HA);
    const famTripB = await search('西湖家庭游船', HB);
    expect('family 行程 tripFam：A、B 均可搜到', ids(famTripA.body?.items).includes('tripFam') && ids(famTripB.body?.items).includes('tripFam'), `${famTripA.raw} | ${famTripB.raw}`);

    const famDocA = await search('客厅电视保修卡', HA);
    const famDocB = await search('客厅电视保修卡', HB);
    expect('family 资产票据 docFam：A、B 均可搜到', ids(famDocA.body?.items).includes('docFam') && ids(famDocB.body?.items).includes('docFam'), `${famDocA.raw} | ${famDocB.raw}`);

    const fmB = await search('一起去爬山', HB);
    const fmItem = fmB.body?.items?.find((i: any) => i.entityId === 'fm1'); // eslint-disable-line @typescript-eslint/no-explicit-any
    expect('家庭消息 fm1：B 可搜到，target=family_chat，label=家庭消息', fmItem?.target === 'family_chat' && fmItem?.entityTypeLabel === '家庭消息', fmB.raw);

    const assetB = await search('戴森吸尘器', HB);
    expect('资产 asFam：B 可搜到，target=assets', ids(assetB.body?.items).includes('asFam') && assetB.body.items[0]?.target === 'assets', assetB.raw);

    const hwB = await search('高等数学第三章作业', HB);
    expect('作业 hwFam：B 可搜到，target=homework', ids(hwB.body?.items).includes('hwFam') && hwB.body.items[0]?.target === 'homework', hwB.raw);

    const pantryB = await search('低脂牛奶', HB);
    expect('冰箱库存 p1：B 可搜到，target=pantry', ids(pantryB.body?.items).includes('p1') && pantryB.body.items[0]?.target === 'pantry', pantryB.raw);

    const recipeB = await search('番茄牛腩', HB);
    expect('菜谱 r1：B 可搜到，target=recipes', ids(recipeB.body?.items).includes('r1') && recipeB.body.items[0]?.target === 'recipes', recipeB.raw);

    const shopB = await search('抽纸', HB);
    expect('购物项 s1：B 可搜到，target=shopping', ids(shopB.body?.items).includes('s1') && shopB.body.items[0]?.target === 'shopping', shopB.raw);
  }

  /* ------------------------------ 2. 私有隔离 ------------------------------ */
  console.log('\n[2] 私有记录隔离（成员 B 搜不到 A 的私有数据）');
  {
    const cases: Array<{ q: string; id: string; type: string; label: string }> = [
      { q: '私房钱影院', id: 'tPrivA', type: 'transactions', label: '私有交易' },
      { q: '私人待办体检', id: 'tdPrivA', type: 'todos', label: '私有待办' },
      { q: '宽窄巷子秘密', id: 'tripSelfA', type: 'trips', label: 'self 行程' },
      { q: '私人笔记本发票', id: 'docSelfA', type: 'asset_documents', label: 'self 资产文档' },
      { q: '机械键盘降价', id: 'paA', type: 'price_alerts', label: '个人价格提醒' },
    ];
    for (const c of cases) {
      const a = await search(c.q, HA);
      expect(`A 能搜到自己的${c.label} ${c.id}（target=${c.type}）`, ids(a.body?.items).includes(c.id) && a.body.items[0]?.target === SEARCH_TARGETS[c.type as keyof typeof SEARCH_TARGETS], a.raw);
      const b = await search(c.q, HB);
      expect(`B 搜不到 A 的${c.label} ${c.id}`, b.status === 200 && b.body?.total === 0 && ids(b.body?.items).length === 0, b.raw);
    }
    // B 的私有记录反过来 A 也搜不到；B 自己能搜到
    const bOwn = await search('小美的星巴克拿铁', HB);
    const aOther = await search('小美的星巴克拿铁', HA);
    expect('B 能搜到自己的私有交易 tPrivB，A 搜不到', ids(bOwn.body?.items).includes('tPrivB') && aOther.body?.total === 0, `${bOwn.raw} | ${aOther.raw}`);
    const bTrip = await search('小美的丽江独行', HB);
    const aTrip = await search('小美的丽江独行', HA);
    expect('B 能搜到自己的 self 行程，A 搜不到', ids(bTrip.body?.items).includes('tripSelfB') && aTrip.body?.total === 0, `${bTrip.raw} | ${aTrip.raw}`);
    const bDoc = await search('小美的相机收据', HB);
    const aDoc = await search('小美的相机收据', HA);
    expect('B 能搜到自己的 self 票据，A 搜不到', ids(bDoc.body?.items).includes('docSelfB') && aDoc.body?.total === 0, `${bDoc.raw} | ${aDoc.raw}`);
    const bAlert = await search('小美的鼠标比价', HB);
    const aAlert = await search('小美的鼠标比价', HA);
    expect('B 能搜到自己的价格提醒，A 搜不到', ids(bAlert.body?.items).includes('paB') && aAlert.body?.total === 0, `${bAlert.raw} | ${aAlert.raw}`);
  }

  /* ------------------------------ 3. 可见性切换立即生效 ------------------------------ */
  console.log('\n[3] 可见性 family → self 立即生效');
  {
    // 3.1 行程 family → self
    db.prepare(`UPDATE trips SET visibility = 'self' WHERE id = 'tripFam'`).run();
    const bAfter = await search('西湖家庭游船', HB);
    const aAfter = await search('西湖家庭游船', HA);
    expect('行程改 self 后 B 立即搜不到', bAfter.status === 200 && ids(bAfter.body?.items).includes('tripFam') === false, bAfter.raw);
    expect('行程改 self 后 A（owner）仍能搜到', ids(aAfter.body?.items).includes('tripFam'), aAfter.raw);
    db.prepare(`UPDATE trips SET visibility = 'family' WHERE id = 'tripFam'`).run();
    const bBack = await search('西湖家庭游船', HB);
    expect('行程改回 family 后 B 又能搜到', ids(bBack.body?.items).includes('tripFam'), bBack.raw);

    // 3.2 交易 is_shared 1 → 0
    db.prepare(`UPDATE transactions SET is_shared = 0 WHERE id = 'tFam'`).run();
    const bTxAfter = await search('火锅聚餐', HB);
    const aTxAfter = await search('火锅聚餐', HA);
    expect('交易改为不共享后 B 立即搜不到', bTxAfter.status === 200 && ids(bTxAfter.body?.items).includes('tFam') === false, bTxAfter.raw);
    expect('交易改为不共享后 A（owner）仍能搜到', ids(aTxAfter.body?.items).includes('tFam'), aTxAfter.raw);
    db.prepare(`UPDATE transactions SET is_shared = 1 WHERE id = 'tFam'`).run();
    const bTxBack = await search('火锅聚餐', HB);
    expect('交易恢复共享后 B 又能搜到', ids(bTxBack.body?.items).includes('tFam'), bTxBack.raw);

    // 3.3 资产票据 family → self
    db.prepare(`UPDATE asset_documents SET visibility = 'self' WHERE id = 'docFam'`).run();
    const bDocAfter = await search('客厅电视保修卡', HB);
    const aDocAfter = await search('客厅电视保修卡', HA);
    expect('票据改 self 后 B 立即搜不到', bDocAfter.status === 200 && ids(bDocAfter.body?.items).includes('docFam') === false, bDocAfter.raw);
    expect('票据改 self 后 A（owner）仍能搜到', ids(aDocAfter.body?.items).includes('docFam'), aDocAfter.raw);
    db.prepare(`UPDATE asset_documents SET visibility = 'family' WHERE id = 'docFam'`).run();
    const bDocBack = await search('客厅电视保修卡', HB);
    expect('票据改回 family 后 B 又能搜到', ids(bDocBack.body?.items).includes('docFam'), bDocBack.raw);
  }

  /* ------------------------------ 4. sensitive_docs 永不出现 ------------------------------ */
  console.log('\n[4] sensitive_docs 永不出现');
  {
    const a = await search('SECRETPASSPORT9988', HA);
    expect('A 搜敏感证件关键词 → 0 条', a.status === 200 && a.body?.total === 0 && a.body?.items?.length === 0, a.raw);
    const b = await search('SECRETPASSPORT9988', HB);
    expect('B 搜敏感证件关键词 → 0 条', b.status === 200 && b.body?.total === 0 && b.body?.items?.length === 0, b.raw);
    const zA = await search('ZETA9988', HA);
    const zB = await search('ZETA9988', HB);
    expect('A/B 搜敏感证件正文关键词 → 0 条', zA.body?.total === 0 && zB.body?.total === 0, `${zA.raw} | ${zB.raw}`);
    const cnt = db.prepare(`SELECT COUNT(*) AS c FROM life_fts WHERE entity_type = 'sensitive_docs'`).get() as { c: number };
    expect('life_fts 中 sensitive_docs 行数为 0', cnt.c === 0, `c=${cnt.c}`);
    const all = await search('护照', HA);
    expect('A 搜「护照」不会带出 sensitive_docs', Array.isArray(all.body?.items) && all.body.items.every((i: any) => i.entityType !== 'sensitive_docs' && i.entityId !== 'sdA'), all.raw); // eslint-disable-line @typescript-eslint/no-explicit-any
  }

  /* ------------------------------ 5. types 过滤 ------------------------------ */
  console.log('\n[5] types 过滤');
  {
    const r = await search('全家', HA, '&types=todos,family_messages');
    const types = (r.body?.items ?? []).map((i: any) => i.entityType); // eslint-disable-line @typescript-eslint/no-explicit-any
    expect('types=todos,family_messages 仅返回这两类且都命中', r.status === 200 && types.length >= 2 && types.every((t: string) => t === 'todos' || t === 'family_messages') && types.includes('todos') && types.includes('family_messages'), r.raw);

    const onlyTx = await search('火锅聚餐', HA, '&types=transactions');
    expect('types=transactions 时命中 tFam 且只有账单', ids(onlyTx.body?.items).includes('tFam') && onlyTx.body.items.every((i: any) => i.entityType === 'transactions'), onlyTx.raw); // eslint-disable-line @typescript-eslint/no-explicit-any

    const wrongType = await search('火锅聚餐', HA, '&types=trips');
    expect('types=trips 时搜「火锅聚餐」→ 0 条（过滤生效）', wrongType.status === 200 && wrongType.body?.total === 0 && wrongType.body?.items?.length === 0, wrongType.raw);

    const withInvalid = await search('火锅聚餐', HA, '&types=trips,not_a_real_type');
    expect('types=trips,not_a_real_type：白名单外类型被忽略，仍只筛 trips → 0 条', withInvalid.status === 200 && withInvalid.body?.total === 0, withInvalid.raw);

    const onlyInvalid = await search('火锅聚餐', HA, '&types=not_a_real_type');
    expect('types 全部非法 → 忽略筛选（返回 tFam）', ids(onlyInvalid.body?.items).includes('tFam'), onlyInvalid.raw);

    const spaced = await search('火锅聚餐', HA, `&types=${encodeURIComponent(' trips , transactions ')}`);
    expect('types 带空格/多余分隔符仍正确解析', ids(spaced.body?.items).includes('tFam') && spaced.body.items.every((i: any) => i.entityType === 'transactions' || i.entityType === 'trips'), spaced.raw); // eslint-disable-line @typescript-eslint/no-explicit-any
  }

  /* ------------------------------ 6. limit ------------------------------ */
  console.log('\n[6] limit 默认 10 / 夹在 1..20');
  {
    const totalMatched = fts.searchFts(db, A, '批量检索', undefined, 50).length;
    expect('seed 自检：批量检索命中 25 条', totalMatched === 25, `matched=${totalMatched}`);

    const def = await search('批量检索', HA);
    expect('默认 limit=10 → 返回 10 条，total=10', def.status === 200 && def.body?.items?.length === 10 && def.body?.total === 10, `${def.body?.items?.length} / ${def.body?.total}`);

    const l3 = await search('批量检索', HA, '&limit=3');
    expect('limit=3 → 返回 3 条，total=3', l3.body?.items?.length === 3 && l3.body?.total === 3, `${l3.body?.items?.length} / ${l3.body?.total}`);

    const l100 = await search('批量检索', HA, '&limit=100');
    expect('limit=100 → 上限夹到 20（不是 25）', l100.status === 200 && l100.body?.items?.length === 20 && l100.body?.total === 20, `${l100.body?.items?.length} / ${l100.body?.total}`);

    const l0 = await search('批量检索', HA, '&limit=0');
    expect('limit=0 → 下限夹到 1', l0.body?.items?.length === 1, `${l0.body?.items?.length}`);

    const lNeg = await search('批量检索', HA, '&limit=-5');
    expect('limit=-5 → 下限夹到 1', lNeg.body?.items?.length === 1, `${lNeg.body?.items?.length}`);

    const lNaN = await search('批量检索', HA, '&limit=abc');
    expect('limit=abc（非数字）→ 回退默认 10', lNaN.body?.items?.length === 10, `${lNaN.body?.items?.length}`);

    const lTypes = await search('批量检索', HA, '&types=todos&limit=2');
    expect('types=todos&limit=2 → 2 条且均为 todos', lTypes.body?.items?.length === 2 && lTypes.body.items.every((i: any) => i.entityType === 'todos'), lTypes.raw); // eslint-disable-line @typescript-eslint/no-explicit-any
  }

  /* ------------------------------ 7. target 兜底 ------------------------------ */
  console.log('\n[7] target 映射完整性');
  {
    const missing = fts.FTS_ENTITY_TYPES.filter((t: string) => !(t in SEARCH_TARGETS));
    expect('FTS_ENTITY_TYPES 每一类都有 target 映射', missing.length === 0, missing.join(','));
    const expected: Array<[string, string]> = [
      ['transactions', 'transactions'], ['todos', 'todos'], ['homework', 'homework'], ['trips', 'trips'],
      ['assets', 'assets'], ['pantry_items', 'pantry'], ['recipes', 'recipes'], ['shopping_items', 'shopping'],
      ['family_messages', 'family_chat'], ['price_alerts', 'price_alerts'], ['price_records', 'price_records'], ['asset_documents', 'asset_documents'],
    ];
    expect('target 映射与契约一致', expected.every(([t, target]) => SEARCH_TARGETS[t as keyof typeof SEARCH_TARGETS] === target), JSON.stringify(SEARCH_TARGETS));

    const all = await search('家庭', HA, '&limit=20');
    expect('返回结果中所有 item 均带非空 entityType/title/target', Array.isArray(all.body?.items) && all.body.items.every((i: any) => typeof i.entityType === 'string' && i.entityType.length > 0 && typeof i.target === 'string' && i.target.length > 0 && typeof i.title === 'string' && typeof i.snippet === 'string' && typeof i.entityTypeLabel === 'string'), all.raw); // eslint-disable-line @typescript-eslint/no-explicit-any
  }
} catch (err) {
  failures.push(`脚本异常：${err instanceof Error ? (err.stack ?? err.message) : String(err)}`);
  console.error('\nSCRIPT ERROR', err);
} finally {
  try { if (app) await app.close(); } catch { /* ignore */ }
  try { closeDb(); } catch { /* ignore */ }
  try { rmSync(tmp, { recursive: true, force: true }); } catch { /* ignore */ }
}

console.log(`\n==== 全局搜索验收：${passed} 通过，${failures.length} 失败 ====`);
if (failures.length > 0) {
  for (const f of failures) console.error(`  - ${f}`);
  process.exitCode = 1;
}
