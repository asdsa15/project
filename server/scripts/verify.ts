/**
 * 端到端验证：不依赖 .env 文件，直接用 app.inject 跑完整流程。
 * 用法：npx tsx scripts/verify.ts
 *
 * 覆盖 Phase 1 验收条目：
 *  1. /healthz 可用
 *  2. 无 Key / 错误 Key 返回 401
 *  3. 两个成员各自只见自己的私有数据（睡眠、待办、目标、收集箱、周报）
 *  4. 共享数据（账单、足迹、订阅）双方可见
 *  5. 越权写他人私有数据返回 403
 *  6. 增量同步：游标推进、软删除能被同步到
 *  7. 幂等 upsert：同 UUID 重复提交不产生重复行
 *  8. 唯一约束去重：同一 source_key 的自动待办只生成一条
 */
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-verify-'));
process.env['DB_PATH'] = join(tmp, 'verify.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-verification-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '10000';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, migrateChangeSeq } = await import('../src/db/index.js');

type Check = { name: string; ok: boolean; detail?: string };
const checks: Check[] = [];

function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  // 即时输出：便于在原生崩溃发生时定位已完成的进度
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

// --- AI 对话 v2：短追问判定 / 检索词 / 日期锚点纯函数回归 ---
const { resolveContextMode, buildSearchQuery, getBeijingDateInfo } = await import('../src/lib/ai-context.js');
expect('AI 短追问 v2：成都明天天气 → 羽毛球赛程 判为 fresh', resolveContextMode('羽毛球赛程', 'auto', true) === 'fresh');
expect('AI 短追问 v2：普通短问题「95号汽油」判为 fresh', resolveContextMode('95号汽油', 'auto', true) === 'fresh');
expect('AI 短追问 v2：92号汽油 →「那95呢」判为 followup', resolveContextMode('那95呢', 'auto', true) === 'followup');
expect('AI 短追问 v2：显式 fresh 即使含指代词也不继承', resolveContextMode('那95呢', 'fresh', true) === 'fresh');
expect('AI 短追问 v2：显式 followup 强制继承（普通短问题也可追问）', resolveContextMode('羽毛球赛程', 'followup', true) === 'followup');
expect('AI 短追问 v2：auto 且没有上一轮时一律 fresh', resolveContextMode('那95呢', 'auto', false) === 'fresh');
expect(
  'AI 短追问 v2：含指代词但超过 20 字判为 fresh',
  resolveContextMode('那能不能再详细说说昨天成都天气到底怎么样以及今天会不会下雨呢', 'auto', true) === 'fresh',
);
expect('AI 短追问 v2：fresh 检索词保持原文、不拼接旧条件', buildSearchQuery('羽毛球赛程', 'fresh', '成都明天天气') === '羽毛球赛程');
const followupQuery = buildSearchQuery('那95呢', 'followup', '92号汽油');
expect(
  'AI 短追问 v2：followup 检索词拼接上一轮问题',
  followupQuery.includes('92号汽油') && followupQuery.includes('95'),
  followupQuery,
);
const dateAnchor = getBeijingDateInfo(Date.UTC(2026, 11, 19, 16, 0, 0)); // 北京时间 2026-12-20 00:00 星期日
expect(
  'AI 日期锚点：按北京时间 UTC+8 计算日期与星期',
  dateAnchor.date === '2026-12-20' && dateAnchor.weekday === '星期日' && dateAnchor.text === '今天是 2026-12-20 星期日（北京时间 UTC+8）',
  JSON.stringify(dateAnchor),
);

bootstrapAdmin();
const app = await buildApp();

const ADMIN = 'admin-key-for-verification-0123456789abcdef';

// --- 创建第二成员 ---
const created = await app.inject({
  method: 'POST',
  url: '/api/members',
  headers: { 'x-api-key': ADMIN },
  payload: { name: '家人A' },
});
expect('admin 可创建成员', created.statusCode === 201, `status=${created.statusCode}`);
const memberA = created.json() as { id: string; api_key: string };
const KEY_A = memberA.api_key;

// --- 1. healthz ---
const hz = await app.inject({ method: 'GET', url: '/healthz' });
expect('/healthz 免鉴权可访问', hz.statusCode === 200 && hz.json().status === 'ok', `status=${hz.statusCode}`);

// --- 2. 401 ---
const noKey = await app.inject({ method: 'GET', url: '/api/todos' });
expect('无 Key 返回 401', noKey.statusCode === 401, `status=${noKey.statusCode}`);
const badKey = await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': 'bogus' } });
expect('错误 Key 返回 401', badKey.statusCode === 401, `status=${badKey.statusCode}`);

// --- 身份 ---
const meAdmin = (await app.inject({ method: 'GET', url: '/api/me', headers: { 'x-api-key': ADMIN } })).json();
const meA = (await app.inject({ method: 'GET', url: '/api/me', headers: { 'x-api-key': KEY_A } })).json();
const ADMIN_ID = meAdmin.member.id as string;
const A_ID = meA.member.id as string;
expect('两个成员身份不同', ADMIN_ID !== A_ID);

// --- 3. 私有数据隔离：待办 ---
const todoAdmin = randomUUID();
const todoA = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': ADMIN },
  payload: { id: todoAdmin, title: '我的待办', source_type: 'manual', due_date: '2026-12-20' },
});
await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': KEY_A },
  payload: { id: todoA, title: '家人的待办', source_type: 'manual' },
});

const adminTodos = (await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': ADMIN } })).json();
const aTodos = (await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': KEY_A } })).json();

const adminTodoIds = adminTodos.rows.map((r: { id: string }) => r.id);
const aTodoIds = aTodos.rows.map((r: { id: string }) => r.id);
expect('本人只见自己的待办', adminTodoIds.includes(todoAdmin) && !adminTodoIds.includes(todoA), JSON.stringify(adminTodoIds));
expect('家人只见自己的待办', aTodoIds.includes(todoA) && !aTodoIds.includes(todoAdmin), JSON.stringify(aTodoIds));

// --- 3b. 私有数据隔离：睡眠 ---
await app.inject({
  method: 'PUT', url: '/api/metrics',
  headers: { 'x-api-key': ADMIN },
  payload: { id: `${ADMIN_ID}|2026-12-18`, owner_id: ADMIN_ID, metric_date: '2026-12-18', sleep_duration_min: 420, screen_time_min: 300 },
});
await app.inject({
  method: 'PUT', url: '/api/metrics',
  headers: { 'x-api-key': KEY_A },
  payload: { id: `${A_ID}|2026-12-18`, owner_id: A_ID, metric_date: '2026-12-18', sleep_duration_min: 480, screen_time_min: 200 },
});
const adminMetrics = (await app.inject({ method: 'GET', url: '/api/metrics', headers: { 'x-api-key': ADMIN } })).json();
const aMetrics = (await app.inject({ method: 'GET', url: '/api/metrics', headers: { 'x-api-key': KEY_A } })).json();
expect('睡眠数据互不可见（本人）', adminMetrics.rows.length === 1 && adminMetrics.rows[0].sleep_duration_min === 420, JSON.stringify(adminMetrics.rows));
expect('睡眠数据互不可见（家人）', aMetrics.rows.length === 1 && aMetrics.rows[0].sleep_duration_min === 480, JSON.stringify(aMetrics.rows));

// --- 4. 私人账单隔离 + 管理员专属家庭账单整合 + 共享足迹/留言板 ---
const txId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/transactions',
  headers: { 'x-api-key': KEY_A },
  payload: { id: txId, amount: 128.5, type: 'expense', category: '餐饮', occurred_at: '2026-12-18T12:00:00.000Z' },
});
const adminTx = (await app.inject({ method: 'GET', url: '/api/transactions', headers: { 'x-api-key': ADMIN } })).json();
expect('私人账单隔离：默认列表看不到他人账单', !adminTx.rows.some((r: { id: string }) => r.id === txId), JSON.stringify(adminTx.rows));
const aTx = (await app.inject({ method: 'GET', url: '/api/transactions', headers: { 'x-api-key': KEY_A } })).json();
expect('私人账单本人可见且留痕正确', aTx.rows.find((r: { id: string }) => r.id === txId)?.owner_id === A_ID);

const familyTxMember = await app.inject({ method: 'GET', url: '/api/admin/family-transactions', headers: { 'x-api-key': KEY_A } });
expect('普通成员不能查看管理员家庭整合账单（403）', familyTxMember.statusCode === 403, `status=${familyTxMember.statusCode}`);
// v1.7（方案 §4.1 L127）：家庭账单只读「本人主动共享」的公共费用。默认私有的新交易（上面 txId 未带 is_shared）不得出现，也不得带出 note。
const familyTxPrivate = await app.inject({ method: 'GET', url: '/api/admin/family-transactions', headers: { 'x-api-key': ADMIN } });
const privateFamilyBody = familyTxPrivate.json();
expect(
  '家庭账单默认只读共享：默认私有的新交易不出现在管理员家庭账单',
  familyTxPrivate.statusCode === 200 &&
    privateFamilyBody.shared_only === true &&
    !privateFamilyBody.rows.some((r: { id: string }) => r.id === txId) &&
    privateFamilyBody.excluded_private_count >= 1,
  `status=${familyTxPrivate.statusCode} body=${JSON.stringify(privateFamilyBody).slice(0, 300)}`,
);
// 本人（仅 owner）通过专用接口显式开启共享
const familyTxShare = await app.inject({
  method: 'PATCH', url: `/api/transactions/${txId}/sharing`,
  headers: { 'x-api-key': KEY_A },
  payload: { shared: true },
});
expect(
  '账单本人可显式开启共享（is_shared=1）',
  familyTxShare.statusCode === 200 && familyTxShare.json().is_shared === 1,
  `status=${familyTxShare.statusCode} body=${JSON.stringify(familyTxShare.json())}`,
);
const familyTxAdmin = await app.inject({ method: 'GET', url: '/api/admin/family-transactions', headers: { 'x-api-key': ADMIN } });
const familyTxAdminBody = familyTxAdmin.json();
expect(
  '管理员只读共享账单可汇总本人主动共享的公共费用（rows 不含 note）',
  familyTxAdmin.statusCode === 200 &&
    familyTxAdminBody.total_expense >= 128.5 &&
    familyTxAdminBody.rows.some((r: { id: string }) => r.id === txId && !('note' in r)),
  `status=${familyTxAdmin.statusCode} body=${JSON.stringify(familyTxAdminBody).slice(0, 300)}`,
);

// 家庭留言板：互相沟通共享可见 + 图片上传与流式读取
const tinyPngB64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const uploadRes = await app.inject({
  method: 'POST', url: '/api/uploads',
  headers: { 'x-api-key': KEY_A },
  payload: { image_base64: tinyPngB64, mime: 'image/png' },
});
const uploadedUrl = uploadRes.json().url as string;
// P0 对象级授权：尚未被任何业务对象引用的图片只允许上传者本人读取（管理员也按不存在处理），故这里用上传者 KEY_A 读取。
const readImg = await app.inject({ method: 'GET', url: uploadedUrl, headers: { 'x-api-key': KEY_A } });
const readImgByAdmin = await app.inject({ method: 'GET', url: uploadedUrl, headers: { 'x-api-key': ADMIN } });
expect('图片上传到独立目录并可鉴权读取', uploadRes.statusCode === 201 && readImg.statusCode === 200, `up=${uploadRes.statusCode} get=${readImg.statusCode}`);
expect('未被引用的图片对非上传者不可读（P0 对象级授权）', readImgByAdmin.statusCode === 404, `admin_get=${readImgByAdmin.statusCode}`);

const msgId = randomUUID();
const postMsg = await app.inject({
  method: 'PUT', url: '/api/messages',
  headers: { 'x-api-key': KEY_A },
  payload: { id: msgId, content: '晚上记得买牛奶！', image_url: uploadedUrl },
});
const adminMsgs = (await app.inject({ method: 'GET', url: '/api/messages', headers: { 'x-api-key': ADMIN } })).json();
expect(
  '家庭留言板双方可见、带附图且自动填充发信人姓名',
  postMsg.statusCode === 201 && adminMsgs.rows.some((r: { id: string; author_name: string; image_url: string }) => r.id === msgId && r.author_name === '家人A' && r.image_url === uploadedUrl),
  JSON.stringify(adminMsgs.rows),
);

const tripId = randomUUID();
const tripPhotos = ['https://example.com/trip-1.jpg', 'https://example.com/trip-2.jpg'];
const tripPut = await app.inject({
  method: 'PUT', url: '/api/trips',
  headers: { 'x-api-key': ADMIN },
  payload: { id: tripId, city_name: '成都', province: '四川', start_date: '2026-12-10', photo_urls_json: JSON.stringify(tripPhotos) },
});
const aTrips = (await app.inject({ method: 'GET', url: '/api/trips', headers: { 'x-api-key': KEY_A } })).json();
expect('共享足迹家人可见', aTrips.rows.some((r: { id: string }) => r.id === tripId));
const tripPhotoRow = getDb().prepare(`SELECT photo_urls_json, city_name FROM trips WHERE id = ?`).get(tripId) as
  | { photo_urls_json?: string | null; city_name?: string | null }
  | undefined;
const aTripRow = aTrips.rows.find((r: { id: string }) => r.id === tripId) as { photo_urls_json?: string | null } | undefined;
expect(
  '足迹旅行照片 photo_urls_json：resources 白名单放行、原样落库并可随 /api/trips 读回',
  tripPut.statusCode < 300 &&
    tripPhotoRow?.city_name === '成都' &&
    tripPhotoRow?.photo_urls_json === JSON.stringify(tripPhotos) &&
    aTripRow?.photo_urls_json === JSON.stringify(tripPhotos),
  `status=${tripPut.statusCode} row=${JSON.stringify(tripPhotoRow)} api=${JSON.stringify(aTripRow)}`,
);

// --- 5. 越权写 ---
const crossWrite = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': KEY_A },
  payload: { id: randomUUID(), title: '偷偷写别人', owner_id: ADMIN_ID, source_type: 'manual' },
});
expect('越权写他人私有数据返回 403', crossWrite.statusCode === 403, `status=${crossWrite.statusCode}`);

const crossRead = await app.inject({
  method: 'GET', url: `/api/todos/${todoAdmin}`,
  headers: { 'x-api-key': KEY_A },
});
expect('越权读他人记录返回 404', crossRead.statusCode === 404, `status=${crossRead.statusCode}`);

const crossDelete = await app.inject({
  method: 'DELETE', url: `/api/todos/${todoAdmin}`,
  headers: { 'x-api-key': KEY_A },
});
expect('越权删除他人记录返回 404', crossDelete.statusCode === 404, `status=${crossDelete.statusCode}`);

// 越权覆盖他人已有私有记录（按 UUID 劫持防护）
const hijackTodo = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': KEY_A },
  payload: { id: todoAdmin, title: '被劫持的待办', source_type: 'manual' },
});
expect('普通成员不能用他人 UUID 覆盖他人私有待办（403）', hijackTodo.statusCode === 403, `status=${hijackTodo.statusCode}`);

const adminGoalId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/goals',
  headers: { 'x-api-key': ADMIN },
  payload: { id: adminGoalId, title: '本人私有目标', goal_type: 'milestone', target_value: 10 },
});
const hijackGoal = await app.inject({
  method: 'PUT', url: '/api/goals',
  headers: { 'x-api-key': KEY_A },
  payload: { id: adminGoalId, title: '被劫持的目标', goal_type: 'milestone', target_value: 99 },
});
const adminGoalAfter = (await app.inject({ method: 'GET', url: `/api/goals/${adminGoalId}`, headers: { 'x-api-key': ADMIN } })).json();
expect(
  '普通成员不能用他人 UUID 覆盖他人私有目标（403 且原数据不变）',
  hijackGoal.statusCode === 403 && adminGoalAfter.row?.owner_id === ADMIN_ID && adminGoalAfter.row?.title === '本人私有目标',
  `status=${hijackGoal.statusCode} row=${JSON.stringify(adminGoalAfter.row)}`,
);

// 自动记账待确认队列：仅记录人可确认
const pendingTxId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/transactions',
  headers: { 'x-api-key': KEY_A },
  payload: {
    id: pendingTxId, amount: 35, type: 'expense', source: 'auto_notification',
    confirm_status: 'pending', occurred_at: '2026-12-19T08:00:00.000Z',
  },
});
const otherConfirm = await app.inject({
  method: 'PUT', url: '/api/transactions',
  headers: { 'x-api-key': ADMIN },
  payload: { id: pendingTxId, confirm_status: 'confirmed' },
});
expect('非记录人不能确认他人的自动记账（403）', otherConfirm.statusCode === 403, `status=${otherConfirm.statusCode}`);
const ownerConfirm = await app.inject({
  method: 'PUT', url: '/api/transactions',
  headers: { 'x-api-key': KEY_A },
  payload: { id: pendingTxId, confirm_status: 'confirmed' },
});
expect('记录人本人可确认自动记账（200）', ownerConfirm.statusCode === 200, `status=${ownerConfirm.statusCode}`);

// 校验一致性：transactions 必填 occurred_at、assets 可选 useful_life_months、metrics 校验 source 枚举
const missingOccurredAt = await app.inject({
  method: 'PUT', url: '/api/transactions',
  headers: { 'x-api-key': ADMIN },
  payload: { id: randomUUID(), amount: 10, type: 'expense' },
});
expect('账单缺少 occurred_at 返回 400', missingOccurredAt.statusCode === 400, `status=${missingOccurredAt.statusCode}`);

const assetNoLife = await app.inject({
  method: 'PUT', url: '/api/assets',
  headers: { 'x-api-key': ADMIN },
  payload: { id: randomUUID(), name: '自行车', purchase_price: 2000, purchase_date: '2026-01-01' },
});
expect('大件折旧不传 useful_life_months 可正常创建（201）', assetNoLife.statusCode === 201, `status=${assetNoLife.statusCode}`);

const badMetricSource = await app.inject({
  method: 'PUT', url: '/api/metrics',
  headers: { 'x-api-key': ADMIN },
  payload: { id: `${ADMIN_ID}|2026-12-19`, owner_id: ADMIN_ID, metric_date: '2026-12-19', source: 'invalid' },
});
expect('daily_metrics 非法 source 枚举返回 400', badMetricSource.statusCode === 400, `status=${badMetricSource.statusCode}`);

// 共享事件待办：member 角色不可显式创建无主待办（防绕过隔离）
const sharedTodoByMember = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': KEY_A },
  payload: { id: randomUUID(), title: '普通成员创建共享待办', owner_id: null, source_type: 'manual' },
});
expect('普通成员不能显式创建无主待办（防绕过隔离）', sharedTodoByMember.statusCode === 403, `status=${sharedTodoByMember.statusCode}`);

// 不带 owner_id 的普通待办应自动归创建者本人
const implicitId = randomUUID();
const implicitTodo = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': KEY_A },
  payload: { id: implicitId, title: '不带 owner_id 的待办', source_type: 'manual' },
});
const implicitRow = (await app.inject({ method: 'GET', url: `/api/todos/${implicitId}`, headers: { 'x-api-key': KEY_A } })).json();
expect('不带 owner_id 的待办自动归本人私有', implicitTodo.statusCode === 201 && implicitRow.row.owner_id === A_ID, `status=${implicitTodo.statusCode} owner=${implicitRow.row?.owner_id}`);

// 自动规则待办（source_type=auto_*）允许无主，全家可见
const autoTodoId = randomUUID();
const autoTodo = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': ADMIN },
  payload: { id: autoTodoId, title: '下班顺路加油', source_type: 'auto_oil', source_key: 'oil-2026-12-19' },
});
expect('自动规则可创建共享待办', autoTodo.statusCode === 201, `status=${autoTodo.statusCode}`);
const aSeesShared = (await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': KEY_A } })).json();
expect('共享事件待办对全家可见', aSeesShared.rows.some((r: { id: string }) => r.id === autoTodoId));

// 家人勾选共享待办后，仍保持全家共享（owner_id 为 null，不被劫持为私有）
const checkShared = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': KEY_A },
  payload: { id: autoTodoId, is_completed: 1 },
});
const sharedAfter = (await app.inject({ method: 'GET', url: `/api/todos/${autoTodoId}`, headers: { 'x-api-key': ADMIN } })).json();
expect(
  '家人勾选共享待办后仍保持全家共享',
  checkShared.statusCode === 200 && sharedAfter.row?.owner_id === null && sharedAfter.row?.is_completed === 1,
  `status=${checkShared.statusCode} row=${JSON.stringify(sharedAfter.row)}`,
);

// --- 8. source_key 去重 ---
const dupAuto = await app.inject({
  method: 'PUT', url: '/api/todos',
  headers: { 'x-api-key': ADMIN },
  payload: { id: randomUUID(), title: '下班顺路加油', source_type: 'auto_oil', source_key: 'oil-2026-12-19' },
});
expect('同一 source_key 自动待办被唯一约束拦截', dupAuto.statusCode === 409, `status=${dupAuto.statusCode}`);

// --- 7. 幂等 upsert ---
const idemId = randomUUID();
const first = await app.inject({
  method: 'PUT', url: '/api/goals',
  headers: { 'x-api-key': ADMIN },
  payload: { id: idemId, title: '年度读书 24 本', goal_type: 'milestone', target_value: 24 },
});
const second = await app.inject({
  method: 'PUT', url: '/api/goals',
  headers: { 'x-api-key': ADMIN },
  payload: { id: idemId, title: '年度读书 24 本', goal_type: 'milestone', target_value: 24 },
});
const goals = (await app.inject({ method: 'GET', url: '/api/goals', headers: { 'x-api-key': ADMIN } })).json();
const sameCount = goals.rows.filter((r: { id: string }) => r.id === idemId).length;
expect('同 UUID 重复提交不产生重复行', first.statusCode === 201 && second.statusCode === 200 && sameCount === 1, `first=${first.statusCode} second=${second.statusCode} count=${sameCount}`);

// --- 6. 增量同步 + 软删除 ---
const syncStart = new Date(Date.now() + 1500).toISOString();
await new Promise((r) => setTimeout(r, 1600));

const delRes = await app.inject({
  method: 'DELETE', url: `/api/goals/${idemId}`,
  headers: { 'x-api-key': ADMIN },
});
expect('软删除成功', delRes.statusCode === 200, `status=${delRes.statusCode}`);

const afterDel = (await app.inject({ method: 'GET', url: '/api/goals', headers: { 'x-api-key': ADMIN } })).json();
expect('软删除后默认列表不含该行', !afterDel.rows.some((r: { id: string }) => r.id === idemId));

const syncRes = (await app.inject({
  method: 'GET', url: `/api/goals?since=${encodeURIComponent(syncStart)}&includeDeleted=1`,
  headers: { 'x-api-key': ADMIN },
})).json();
const deletedRow = syncRes.rows.find((r: { id: string }) => r.id === idemId);
expect('增量同步能拿到软删除行', !!deletedRow && deletedRow.deleted_at !== null, JSON.stringify(deletedRow));
expect('增量同步返回游标', typeof syncRes.cursor === 'string' && syncRes.cursor.length > 0, `cursor=${syncRes.cursor}`);

// --- 批量同步接口 ---
const batchIds = [randomUUID(), randomUUID()];
const batch = await app.inject({
  method: 'POST', url: '/api/inbox/sync',
  headers: { 'x-api-key': KEY_A },
  payload: {
    rows: batchIds.map((id, i) => ({ id, content: `收集箱内容 ${i}`, source: 'manual', kind: 'text' })),
  },
});
const batchJson = batch.json();
expect('批量同步接口可用', batch.statusCode === 200 && batchJson.applied === 2, `status=${batch.statusCode} applied=${batchJson.applied}`);
const aInbox = (await app.inject({ method: 'GET', url: '/api/inbox', headers: { 'x-api-key': KEY_A } })).json();
const adminInbox = (await app.inject({ method: 'GET', url: '/api/inbox', headers: { 'x-api-key': ADMIN } })).json();
expect('收集箱私有：家人可见自己的 2 条', aInbox.rows.length === 2, `count=${aInbox.rows.length}`);
expect('收集箱私有：本人看不到家人的', adminInbox.rows.length === 0, `count=${adminInbox.rows.length}`);

// --- 服务器只读资源 ---
const briefWrite = await app.inject({
  method: 'PUT', url: '/api/briefings',
  headers: { 'x-api-key': ADMIN },
  payload: { id: randomUUID(), brief_date: '2026-12-19' },
});
expect('简报为服务器只读资源', briefWrite.statusCode === 404 || briefWrite.statusCode === 405, `status=${briefWrite.statusCode}`);

// --- 每日简报生成（降级 + 油价上调自动共享待办 + 今日接口 + 全员可刷新） ---
const badGenBrief = await app.inject({
  method: 'POST', url: '/api/briefings/generate',
  headers: { 'x-api-key': KEY_A },
  payload: { date: 'not-a-date' },
});
expect('普通成员可访问简报生成接口（非法日期返回 400 而非 403）', badGenBrief.statusCode === 400, `status=${badGenBrief.statusCode}`);

const { generateDailyBriefing } = await import('../src/lib/briefing.js');
const dbVerify = getDb();
const sharedId = randomUUID();
const nowIso = new Date().toISOString();
const insLegacyShared = dbVerify.prepare(
  `INSERT INTO daily_briefings
     (id, owner_id, brief_date, oil_price_json, ai_deals_json, news_summary_json, topic_focus_json, weather_tip, status, created_at, updated_at, deleted_at)
   VALUES (?, NULL, ?, ?, '[]', ?, '[]', ?, 'ok', ?, ?, NULL)`,
);
insLegacyShared.run(
  sharedId,
  '2026-12-20',
  JSON.stringify({ summary: '历史共享油价快照', is_rising: false }),
  JSON.stringify([{ title: '历史共享热点', summary: '老版本全局共享简报', tag: '历史', url: 'https://example.com/legacy' }]),
  '历史共享简报',
  nowIso,
  nowIso,
);
let nullDupOk = true;
try {
  // 同一日期再插一条 owner_id IS NULL 的旧共享行：SQLite 唯一索引里 NULL 互不冲突
  insLegacyShared.run(
    randomUUID(),
    '2026-12-20',
    JSON.stringify({ summary: '另一条历史共享油价快照', is_rising: false }),
    '[]',
    '较早的旧共享简报',
    '2020-01-01T00:00:00.000Z',
    '2020-01-01T00:00:00.000Z',
  );
} catch {
  nullDupOk = false;
}
expect('唯一键 (owner_id, brief_date) 允许 owner_id IS NULL 的历史共享行同日并存', nullDupOk);

// 成员尚无自己的任何简报时，/today 回退到 owner_id IS NULL 的历史共享行（取日期最新、同日 updated_at 最新）
const legacyForA = await app.inject({ method: 'GET', url: '/api/briefings/today', headers: { 'x-api-key': KEY_A } });
const legacyForAJson = legacyForA.json();
expect(
  '成员无自己简报时 /api/briefings/today 回退到历史共享行并标记 is_shared',
  legacyForA.statusCode === 200 &&
    legacyForAJson.is_shared === true &&
    legacyForAJson.briefing?.id === sharedId &&
    legacyForAJson.briefing?.owner_id === null &&
    legacyForAJson.briefing?.weather_tip === '历史共享简报',
  `status=${legacyForA.statusCode} body=${JSON.stringify(legacyForAJson)}`,
);

const mockBriefRes = await generateDailyBriefing({
  ownerId: A_ID, // 简报刊按成员隔离：给成员 A 生成，下面用 KEY_A 读取
  date: '2026-12-20',
  province: '北京',
  force: true,
  skipLlm: true,
  sourcesOverride: {
    weather: { city: 'Beijing', tempC: '5', feelsLikeC: '2', desc: '晴', humidity: '30', rainChance: '0%' },
    oil: {
      province: '北京',
      rawText:
        '北京92#汽油 8.02元/升 北京95#汽油 8.54元/升 北京98#汽油 10.04元/升 北京0#柴油 7.74元/升 下次油价12月24日24时调整 目前预计上调120元/吨(0.09元/升-0.10元/升)，大家相互转告。以上北京油价仅供参考',
      source: 'mock://beijing-oil',
    },
    news: [{ title: '测试新闻一条', link: 'https://example.com/1', source: 'mock' }],
    aiDeals: [{ title: '日日新 6.9 Flash 免费试用', link: 'https://example.com/2', source: 'mock' }],
    errors: { 'feed:test': 'timeout' },
  },
});
const forecastOilTodoCountA = (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM todos WHERE owner_id = ? AND source_type = 'auto_oil'`,
).get(A_ID) as { c: number }).c;
expect(
  '部分抓取源失败时简报降级为 partial；仅「预计上调」文字不确认上涨、不自动建油价待办',
  mockBriefRes.row.status === 'partial' && mockBriefRes.autoOilTodoCreated === false && forecastOilTodoCountA === 0,
  `status=${mockBriefRes.row.status} autoOil=${mockBriefRes.autoOilTodoCreated} oilTodos=${forecastOilTodoCountA}`,
);

const mockOil = JSON.parse(mockBriefRes.row.oil_price_json ?? '{}') as {
  summary?: string; is_rising?: boolean | null; region?: string; price_type?: string | null;
  effective_at?: string | null; source?: string | null; unit?: string; status?: string | null;
  items?: Array<{ label: string; price: number | null }>;
};
expect(
  '油价结构化：items 按原文解析出 92/95/98 号汽油与 0 号柴油（两位小数、元/升），summary 无 #',
  mockOil.unit === '元/升' &&
    Array.isArray(mockOil.items) &&
    mockOil.items.length === 4 &&
    mockOil.items[0]?.label === '92号汽油' && mockOil.items[0]?.price === 8.02 &&
    mockOil.items[1]?.label === '95号汽油' && mockOil.items[1]?.price === 8.54 &&
    mockOil.items[2]?.label === '98号汽油' && mockOil.items[2]?.price === 10.04 &&
    mockOil.items[3]?.label === '0号柴油' && mockOil.items[3]?.price === 7.74 &&
    typeof mockOil.summary === 'string' && mockOil.summary.length > 0 && !mockOil.summary.includes('#'),
  JSON.stringify(mockOil),
);
expect(
  '油价结构化：地区/价格类型/生效时间/来源/阶段齐全（预计上调→status=forecast、is_rising=null 不确认）',
  mockOil.region === '北京' &&
    mockOil.price_type === '参考价' &&
    mockOil.effective_at === '12月24日24时' &&
    mockOil.source === 'mock://beijing-oil' &&
    mockOil.status === 'forecast' &&
    mockOil.is_rising === null,
  JSON.stringify(mockOil),
);

const todayBrief = await app.inject({
  method: 'GET', url: '/api/briefings/today',
  headers: { 'x-api-key': KEY_A },
});
const todayBriefJson = todayBrief.json();
expect(
  '成员生成后 /api/briefings/today 返回自己的简报（不再落到历史共享行）',
  todayBrief.statusCode === 200 &&
    todayBriefJson.is_shared === false &&
    todayBriefJson.briefing?.id === mockBriefRes.row.id &&
    todayBriefJson.briefing?.owner_id === A_ID &&
    todayBriefJson.briefing?.brief_date === '2026-12-20',
  `status=${todayBrief.statusCode} body=${JSON.stringify(todayBriefJson)}`,
);
// 天气元数据：生成响应带 weather_meta，且 srv-sync 已加的 weather_meta_json 列落库后经 /today 返回（mock 天气无 source → 如实标 unknown）
const mockWeatherMetaRow = dbVerify.prepare(
  `SELECT weather_meta_json FROM daily_briefings WHERE id = ?`,
).get(mockBriefRes.row.id) as { weather_meta_json?: string | null } | undefined;
const storedWeatherMeta = JSON.parse(mockWeatherMetaRow?.weather_meta_json ?? 'null') as {
  source?: string; fetched_at?: string; data_kind?: string;
} | null;
expect(
  '天气元数据保存生成时刻/来源：weather_meta_json 落库且 /today 的 weather_meta 与之一致',
  storedWeatherMeta !== null &&
    storedWeatherMeta.source === 'unknown' &&
    storedWeatherMeta.data_kind === 'unknown' &&
    typeof storedWeatherMeta.fetched_at === 'string' &&
    !Number.isNaN(Date.parse(storedWeatherMeta.fetched_at)) &&
    todayBriefJson.briefing?.weather_meta?.source === storedWeatherMeta.source &&
    todayBriefJson.briefing?.weather_meta?.fetched_at === storedWeatherMeta.fetched_at,
  `stored=${JSON.stringify(storedWeatherMeta)} api=${JSON.stringify(todayBriefJson.briefing?.weather_meta)}`,
);
const legacyForAdmin = await app.inject({ method: 'GET', url: '/api/briefings/today', headers: { 'x-api-key': ADMIN } });
expect(
  '成员 A 生成简报不影响管理员：管理员尚无自己的今日简报时仍回退历史共享行',
  legacyForAdmin.statusCode === 200 && legacyForAdmin.json().is_shared === true && legacyForAdmin.json().briefing?.id === sharedId,
  `body=${JSON.stringify(legacyForAdmin.json())}`,
);

// --- v4 回归：自定义主题独立检索 + 同一天两成员简报互不覆盖（成都/四川 vs 重庆）---
const topicQueries: Array<{ query: string; limit?: number }> = [];
const aIsoRes = await generateDailyBriefing({
  ownerId: A_ID,
  date: '2026-12-20',
  province: '四川',
  city: '成都',
  customTopics: ['某高校图书馆 寒假开放时间', '成都 周边徒步'],
  force: true,
  skipLlm: true,
  searchFn: async (query, limit) => {
    topicQueries.push({ query, limit });
    if (query.includes('图书馆')) {
      return [
        {
          title: '某高校图书馆寒假开放时间通知',
          url: 'https://example.edu/library/holiday',
          source: '学校官网',
          snippet: '寒假期间每日 9:00-17:00 开放',
        },
      ];
    }
    return [];
  },
  sourcesOverride: {
    weather: { city: 'Chengdu', tempC: '9', feelsLikeC: '7', desc: '多云', humidity: '70', rainChance: '10%' },
    oil: {
      province: '四川',
      rawText:
        '四川92#汽油 8.11元/升 四川95#汽油 8.67元/升 四川98#汽油 9.89元/升 四川0#柴油 7.73元/升 下次油价12月24日24时调整 目前预计下调330元/吨(0.25元/升-0.30元/升)，大家相互转告。以上四川油价仅供参考',
      source: 'mock://sichuan-oil',
      isNational: false,
    },
    news: [{ title: '综合热点甲', link: 'https://example.com/news-a', source: 'mock' }],
    aiDeals: [],
    errors: {},
  },
});
const aIsoOil = JSON.parse(aIsoRes.row.oil_price_json ?? '{}') as {
  region?: string; price_type?: string | null; is_rising?: boolean;
  items?: Array<{ label: string; price: number | null }>;
};
const aIsoTopics = JSON.parse(aIsoRes.row.topic_focus_json ?? '[]') as Array<{
  topic: string; items: Array<{ title: string; url: string; source: string; snippet?: string }>;
}>;
expect(
  '自定义主题独立检索：保留词内空格，逐主题原样调用 webSearch(topic, 5)',
  topicQueries.length === 2 &&
    topicQueries[0]?.query === '某高校图书馆 寒假开放时间' &&
    topicQueries[0]?.limit === 5 &&
    topicQueries[1]?.query === '成都 周边徒步' &&
    topicQueries[1]?.limit === 5,
  JSON.stringify(topicQueries),
);
expect(
  '自定义主题真实检索结果保留在 topic_focus（含空的主题），与综合热点并列',
  aIsoRes.row.status === 'ok' &&
    aIsoRes.autoOilTodoCreated === false &&
    aIsoTopics.length === 2 &&
    aIsoTopics[0]?.topic === '某高校图书馆 寒假开放时间' &&
    aIsoTopics[0]?.items?.length === 1 &&
    aIsoTopics[0]?.items[0]?.title === '某高校图书馆寒假开放时间通知' &&
    aIsoTopics[0]?.items[0]?.url === 'https://example.edu/library/holiday' &&
    aIsoTopics[0]?.items[0]?.source === '学校官网' &&
    typeof aIsoTopics[0]?.items[0]?.snippet === 'string' &&
    aIsoTopics[1]?.topic === '成都 周边徒步' &&
    aIsoTopics[1]?.items?.length === 0 &&
    (aIsoRes.row.news_summary_json ?? '').includes('综合热点甲'),
  `status=${aIsoRes.row.status} topics=${JSON.stringify(aIsoTopics)} errors=${JSON.stringify(aIsoRes.errors)}`,
);
expect(
  '成员 A 的成都/四川油价快照正确（92 号 8.11、下调、参考价、地区=四川 成都）',
  aIsoRes.row.owner_id === A_ID &&
    aIsoRes.row.city === '成都' &&
    aIsoRes.row.province === '四川' &&
    aIsoOil.region === '四川 成都' &&
    aIsoOil.price_type === '参考价' &&
    aIsoOil.is_rising === false &&
    aIsoOil.items?.[0]?.price === 8.11 &&
    aIsoOil.items?.[1]?.price === 8.67 &&
    aIsoOil.items?.[2]?.price === 9.89 &&
    aIsoOil.items?.[3]?.price === 7.73,
  JSON.stringify(aIsoOil),
);

// 已公告上涨用例：生效时刻动态取「当前东八区日期 + 3 天」的 24 时（即 +4 天 00:00 +08:00），保证相对真实时钟在未来
const oilAnnounceBatch = '2026年第99批';
const cnTodayForOil = new Date(Date.now() + 8 * 3600 * 1000);
const oilFutureDay = new Date(Date.UTC(cnTodayForOil.getUTCFullYear(), cnTodayForOil.getUTCMonth(), cnTodayForOil.getUTCDate() + 3));
const oilFutureNext = new Date(Date.UTC(cnTodayForOil.getUTCFullYear(), cnTodayForOil.getUTCMonth(), cnTodayForOil.getUTCDate() + 4));
const oilAnnounceEffectiveText = `${oilFutureDay.getUTCFullYear()}年${oilFutureDay.getUTCMonth() + 1}月${oilFutureDay.getUTCDate()}日24时`;
const oilAnnounceEffectiveIso = `${oilFutureNext.getUTCFullYear()}-${String(oilFutureNext.getUTCMonth() + 1).padStart(2, '0')}-${String(oilFutureNext.getUTCDate()).padStart(2, '0')}T00:00:00+08:00`;
const oilAnnounceRaw =
  `重庆已公告 ${oilAnnounceBatch} 自${oilAnnounceEffectiveText}起 ` +
  '92号汽油最高零售价8.05元/升 95号汽油最高零售价8.51元/升 98号汽油最高零售价9.59元/升 0号柴油最高零售价7.64元/升 ' +
  '调整后92号汽油每升上调0.10元 以上为最高零售价';

const adminIsoRes = await generateDailyBriefing({
  ownerId: ADMIN_ID,
  date: '2026-12-20',
  province: '重庆',
  city: '重庆',
  force: true,
  skipLlm: true,
  sourcesOverride: {
    weather: { city: 'Chongqing', tempC: '11', feelsLikeC: '10', desc: '阴', humidity: '80', rainChance: '20%' },
    oil: {
      province: '重庆',
      rawText: oilAnnounceRaw,
      source: 'mock://chongqing-oil',
      isNational: false,
    },
    news: [{ title: '综合热点乙', link: 'https://example.com/news-b', source: 'mock' }],
    aiDeals: [],
    errors: {},
  },
});
const aAfterIso = await app.inject({ method: 'GET', url: '/api/briefings/today', headers: { 'x-api-key': KEY_A } });
const adminAfterIso = await app.inject({ method: 'GET', url: '/api/briefings/today', headers: { 'x-api-key': ADMIN } });
const aAfterIsoJson = aAfterIso.json();
const adminAfterIsoJson = adminAfterIso.json();
expect(
  '简报按成员隔离：同一天 A（四川成都 8.11 + 图书馆主题）与管理员（重庆 8.05）各自读取、互不覆盖',
  aAfterIso.statusCode === 200 &&
    adminAfterIso.statusCode === 200 &&
    typeof aAfterIsoJson.briefing?.id === 'string' &&
    typeof adminAfterIsoJson.briefing?.id === 'string' &&
    aAfterIsoJson.briefing.id !== adminAfterIsoJson.briefing.id &&
    aAfterIsoJson.briefing.owner_id === A_ID &&
    adminAfterIsoJson.briefing.owner_id === ADMIN_ID &&
    aAfterIsoJson.is_shared === false &&
    adminAfterIsoJson.is_shared === false &&
    aAfterIsoJson.briefing.oil_price?.items?.[0]?.price === 8.11 &&
    aAfterIsoJson.briefing.oil_price?.region === '四川 成都' &&
    aAfterIsoJson.briefing.topic_focus?.[0]?.topic === '某高校图书馆 寒假开放时间' &&
    aAfterIsoJson.briefing.topic_focus?.[0]?.items?.[0]?.title === '某高校图书馆寒假开放时间通知' &&
    adminAfterIsoJson.briefing.oil_price?.items?.[0]?.price === 8.05 &&
    adminAfterIsoJson.briefing.oil_price?.region === '重庆' &&
    Array.isArray(adminAfterIsoJson.briefing.topic_focus) &&
    adminAfterIsoJson.briefing.topic_focus.length === 0,
  `A=${JSON.stringify(aAfterIsoJson.briefing?.oil_price)} topics=${JSON.stringify(aAfterIsoJson.briefing?.topic_focus)} admin=${JSON.stringify(adminAfterIsoJson.briefing?.oil_price)}`,
);
const isoOwnCount = (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM daily_briefings WHERE brief_date = '2026-12-20' AND owner_id IS NOT NULL`,
).get() as { c: number }).c;
const isoARowCount = (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM daily_briefings WHERE brief_date = '2026-12-20' AND owner_id = ?`,
).get(A_ID) as { c: number }).c;
const isoAdminRowCount = (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM daily_briefings WHERE brief_date = '2026-12-20' AND owner_id = ?`,
).get(ADMIN_ID) as { c: number }).c;
const isoTotalCount = (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM daily_briefings WHERE brief_date = '2026-12-20'`,
).get() as { c: number }).c;
expect(
  '唯一键为 (owner_id, brief_date)：同日两成员各 1 行，历史共享 2 行仍保留（ON CONFLICT 不再按 brief_date 覆盖）',
  isoOwnCount === 2 && isoARowCount === 1 && isoAdminRowCount === 1 && isoTotalCount === 4 &&
    adminIsoRes.row.id === adminAfterIsoJson.briefing.id,
  `own=${isoOwnCount} a=${isoARowCount} admin=${isoAdminRowCount} total=${isoTotalCount}`,
);

// --- 按地区简报：daily_briefings.city/province/district 快照三列 + formatBriefing 透出 region_used ---
const aSnapRow = dbVerify.prepare(`SELECT city, province, district FROM daily_briefings WHERE id = ?`).get(aIsoRes.row.id) as
  | { city?: string | null; province?: string | null; district?: string | null }
  | undefined;
expect(
  '简报地区快照三列写入（成都/四川/无区县）且 /api/briefings/today 透出 region_used {city,province,district}',
  aSnapRow?.city === '成都' && aSnapRow?.province === '四川' && (aSnapRow?.district ?? '') === '' &&
    aAfterIsoJson.briefing?.region_used?.city === '成都' &&
    aAfterIsoJson.briefing?.region_used?.province === '四川' &&
    aAfterIsoJson.briefing?.region_used?.district === '' &&
    adminAfterIsoJson.briefing?.region_used?.city === '重庆' &&
    adminAfterIsoJson.briefing?.region_used?.province === '重庆' &&
    adminAfterIsoJson.briefing?.region_used?.district === '',
  `row=${JSON.stringify(aSnapRow)} region_used=${JSON.stringify(aAfterIsoJson.briefing?.region_used)} admin=${JSON.stringify(adminAfterIsoJson.briefing?.region_used)}`,
);

// 带区县的地区（简阳→四川）另生成一天：三列快照 + 油价 region 跟随当前地区标签，不再出现 Beijing
const districtGen = await generateDailyBriefing({
  ownerId: A_ID,
  date: '2026-12-19',
  city: '成都',
  province: '四川',
  district: '简阳',
  force: true,
  skipLlm: true,
  sourcesOverride: {
    weather: { city: 'Chengdu', tempC: '9', feelsLikeC: '7', desc: '多云', humidity: '70', rainChance: '10%' },
    oil: {
      province: '四川',
      rawText:
        '四川92#汽油 8.11元/升 四川95#汽油 8.67元/升 四川98#汽油 9.89元/升 四川0#柴油 7.73元/升 下次油价12月24日24时调整 目前预计下调330元/吨(0.25元/升-0.30元/升)，大家相互转告。以上四川油价仅供参考',
      source: 'mock://sichuan-oil',
      isNational: false,
    },
    news: [{ title: '区域快照测试', link: 'https://example.com/region', source: 'mock' }],
    aiDeals: [],
    errors: {},
  },
});
const districtSnapRow = dbVerify.prepare(`SELECT city, province, district FROM daily_briefings WHERE id = ?`).get(districtGen.row.id) as
  | { city?: string | null; province?: string | null; district?: string | null }
  | undefined;
const districtOil = JSON.parse(districtGen.row.oil_price_json ?? '{}') as { region?: string; summary?: string; items?: Array<{ price: number | null }> };
const districtToday = await app.inject({ method: 'GET', url: '/api/briefings/today', headers: { 'x-api-key': KEY_A } });
const districtTodayJson = districtToday.json();
expect(
  '带区县地区：快照写入 city=成都 province=四川 district=简阳；油价 region=「四川 成都 简阳」、92=8.11，不含 Beijing',
  districtSnapRow?.city === '成都' && districtSnapRow?.province === '四川' && districtSnapRow?.district === '简阳' &&
    districtOil.region === '四川 成都 简阳' &&
    districtOil.items?.[0]?.price === 8.11 &&
    !/Beijing|北京/.test(`${districtOil.region ?? ''}${districtOil.summary ?? ''}`) &&
    // 今日简报仍返回当天(2026-12-20)的快照，不被昨天的地区覆盖
    districtTodayJson.briefing?.id === aIsoRes.row.id &&
    districtTodayJson.briefing?.region_used?.city === '成都' &&
    districtTodayJson.briefing?.region_used?.province === '四川',
  `row=${JSON.stringify(districtSnapRow)} oil=${JSON.stringify(districtOil)} today=${JSON.stringify(districtTodayJson.briefing?.region_used)}`,
);

// 生成接口（POST /api/briefings/generate）响应体里的 briefing 同样带 region_used（skipLlm 由 e2e 判断；此处校验 formatBriefing 走同一路径）
const generateShape = await generateDailyBriefing({
  ownerId: A_ID,
  date: '2026-12-17',
  city: '成都',
  province: '四川',
  force: true,
  skipLlm: true,
  sourcesOverride: {
    weather: { city: 'Chengdu', tempC: '9', feelsLikeC: '7', desc: '多云', humidity: '70', rainChance: '10%' },
    oil: { province: '四川', rawText: '四川92#汽油 8.11元/升 四川95#汽油 8.67元/升 四川98#汽油 9.89元/升 四川0#柴油 7.73元/升 下次油价12月24日24时调整 目前预计下调330元/吨，大家相互转告。', source: 'mock://sichuan-oil', isNational: false },
    news: [{ title: '接口形状测试', link: 'https://example.com/shape', source: 'mock' }],
    aiDeals: [],
    errors: {},
  },
});
const shapeToday = (await app.inject({ method: 'GET', url: '/api/briefings/today', headers: { 'x-api-key': KEY_A } })).json();
expect(
  '简报返回结构含 region_used 固定三字段（生成结果对应行写入城市省，/today 的 briefing 也是对象而非字符串）',
  generateShape.row.city === '成都' && generateShape.row.province === '四川' &&
    shapeToday.briefing?.region_used !== null && typeof shapeToday.briefing?.region_used === 'object' &&
    Object.keys(shapeToday.briefing?.region_used ?? {}).sort().join(',') === 'city,district,province',
  `shape=${JSON.stringify(shapeToday.briefing?.region_used)}`,
);
const expectedOilKeyA = `oil-${A_ID}-${oilAnnounceEffectiveIso}-${oilAnnounceBatch}`;
const expectedOilKeyAdmin = `oil-${ADMIN_ID}-${oilAnnounceEffectiveIso}-${oilAnnounceBatch}`;
const countTodosByKey = (key: string): number => (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM todos WHERE source_key = ?`,
).get(key) as { c: number }).c;
const oilTodoCountA = countTodosByKey(expectedOilKeyA);
const oilTodoCountAdmin = countTodosByKey(expectedOilKeyAdmin);
const aAutoOilTodoCount = (dbVerify.prepare(
  `SELECT COUNT(*) AS c FROM todos WHERE owner_id = ? AND source_type = 'auto_oil'`,
).get(A_ID) as { c: number }).c;
const adminAutoOilTodos = dbVerify.prepare(
  `SELECT source_key, due_date FROM todos WHERE source_key = ?`,
).all(expectedOilKeyAdmin) as Array<{ source_key: string; due_date: string }>;
const adminOilSnapshot = JSON.parse(adminIsoRes.row.oil_price_json ?? '{}') as {
  status?: string | null; is_rising?: boolean | null; effective_at_iso?: string | null;
  batch?: string | null; price_type?: string | null; unit?: string;
};
expect(
  '已公告+未来生效+升价+可信升价才自动建待办：A（预计下调）不建，管理员建 1 条，source_key=oil-<ownerId>-<effectiveAtIso>-<batch> 按成员隔离',
  adminIsoRes.autoOilTodoCreated === true &&
    adminOilSnapshot.status === 'announced' &&
    adminOilSnapshot.is_rising === true &&
    adminOilSnapshot.price_type === '最高零售价' &&
    adminOilSnapshot.unit === '元/升' &&
    adminOilSnapshot.effective_at_iso === oilAnnounceEffectiveIso &&
    adminOilSnapshot.batch === oilAnnounceBatch &&
    oilTodoCountA === 0 && aAutoOilTodoCount === 0 &&
    oilTodoCountAdmin === 1 && adminAutoOilTodos.length === 1 &&
    adminAutoOilTodos[0]?.source_key === expectedOilKeyAdmin &&
    adminAutoOilTodos[0]?.due_date === oilAnnounceEffectiveIso.slice(0, 10),
  `adminCreated=${adminIsoRes.autoOilTodoCreated} a=${oilTodoCountA}/${aAutoOilTodoCount} admin=${oilTodoCountAdmin} oil=${JSON.stringify(adminOilSnapshot)} todos=${JSON.stringify(adminAutoOilTodos)}`,
);
// 同一成员、同一公告批次重复生成：唯一键拦截，不再建第二条待办
const adminIsoAgain = await generateDailyBriefing({
  ownerId: ADMIN_ID,
  date: '2026-12-20',
  province: '重庆',
  city: '重庆',
  force: true,
  skipLlm: true,
  sourcesOverride: {
    weather: { city: 'Chongqing', tempC: '11', feelsLikeC: '10', desc: '阴', humidity: '80', rainChance: '20%' },
    oil: { province: '重庆', rawText: oilAnnounceRaw, source: 'mock://chongqing-oil', isNational: false },
    news: [{ title: '综合热点乙', link: 'https://example.com/news-b', source: 'mock' }],
    aiDeals: [],
    errors: {},
  },
});
expect(
  '同一公告批次重复生成不重复建油价待办（autoOilTodoCreated=false，同键计数仍为 1，A 仍为 0）',
  adminIsoAgain.autoOilTodoCreated === false &&
    countTodosByKey(expectedOilKeyAdmin) === 1 &&
    countTodosByKey(expectedOilKeyA) === 0,
  `again=${adminIsoAgain.autoOilTodoCreated} admin=${countTodosByKey(expectedOilKeyAdmin)} a=${countTodosByKey(expectedOilKeyA)}`,
);

// 结构化油价只认真实原文：全国页/缺标号时 items 全 null，不得拿别地或全国页第一组数字代填
const { parseOilPrice } = await import('../src/lib/briefing.js');
const nationalOil = parseOilPrice(
  {
    province: '全国',
    isNational: true,
    rawText: '地区 92号汽油 95号汽油 98号汽油 0号柴油 北京 8.02 8.54 10.04 7.74 上海 8.05 8.56 10.06 7.68',
    source: 'https://www.qiyoujiage.com/',
  },
  { province: '四川', city: '成都' },
  '四川 成都',
);
expect(
  '油价结构化兜底：请求带地区但抓到全国页时 items 全为 null 且 summary 说明未获取到该地区油价',
  nationalOil.items.length === 4 &&
    nationalOil.items.every((it) => it.price === null) &&
    nationalOil.summary.includes('未获取到') &&
    nationalOil.summary.includes('四川 成都') &&
    !nationalOil.summary.includes('#'),
  JSON.stringify(nationalOil),
);
const partialOil = parseOilPrice(
  {
    province: '四川',
    rawText:
      '四川92#汽油 8.11元/升 下次油价12月24日24时调整 目前预计下调330元/吨(0.25元/升-0.30元/升) 一升92号汽油的平均密度为0.725千克',
    source: 'mock://partial-oil',
    isNational: false,
  },
  { province: '四川' },
  '四川',
);
expect(
  '油价结构化兜底：原文没有的标号 price 为 null（不把涨幅/密度/全国第一组数字当油价），且 summary 无 #',
  partialOil.items[0]?.price === 8.11 &&
    partialOil.items[1]?.price === null &&
    partialOil.items[2]?.price === null &&
    partialOil.items[3]?.price === null &&
    partialOil.is_rising === false &&
    !partialOil.summary.includes('#'),
  JSON.stringify(partialOil),
);

// --- 自动化规则引擎（临期订阅/证件自动生成共享待办 + 目标进度自动重算） ---
await app.inject({
  method: 'PUT', url: '/api/subscriptions',
  headers: { 'x-api-key': ADMIN },
  payload: { id: randomUUID(), name: '云盘会员', amount: 30, billing_cycle: 'monthly', next_billing_date: '2026-12-21', remind_days_before: 3 },
});
await app.inject({
  method: 'PUT', url: '/api/certificates',
  headers: { 'x-api-key': ADMIN },
  payload: { id: randomUUID(), name: '车险保单', cert_type: 'insurance', expiry_date: '2026-12-25', remind_days_before: 15 },
});
const sleepGoalId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/goals',
  headers: { 'x-api-key': ADMIN },
  payload: { id: sleepGoalId, title: '30天早睡达标', goal_type: 'sleep', target_value: 20 },
});
const { runAutomationRules } = await import('../src/lib/rules.js');
const rulesRes = runAutomationRules('2026-12-19');
const sleepGoalAfter = (await app.inject({ method: 'GET', url: `/api/goals/${sleepGoalId}`, headers: { 'x-api-key': ADMIN } })).json();
expect(
  '规则引擎自动生成订阅/证件共享待办并重算目标进度',
  rulesRes.subTodosCreated === 1 && rulesRes.certTodosCreated === 1 && sleepGoalAfter.row?.current_value === 1,
  `rules=${JSON.stringify(rulesRes)} goalVal=${sleepGoalAfter.row?.current_value}`,
);

// --- 个人周报私有隔离 ---
const { generateWeeklyReportForMember } = await import('../src/lib/weekly-report.js');
await generateWeeklyReportForMember({ id: ADMIN_ID, name: '我', role: 'admin' }, { skipLlm: true });
const adminReports = (await app.inject({ method: 'GET', url: '/api/reports', headers: { 'x-api-key': ADMIN } })).json();
const aReports = (await app.inject({ method: 'GET', url: '/api/reports', headers: { 'x-api-key': KEY_A } })).json();
expect(
  '个人 AI 周报仅本人可见（家人不可见）',
  adminReports.rows.length === 1 && aReports.rows.length === 0,
  `admin=${adminReports.rows.length} a=${aReports.rows.length}`,
);

// --- 暂停/恢复与重置 Key（管理员分管） ---
const pauseA = await app.inject({
  method: 'PATCH', url: `/api/members/${A_ID}`,
  headers: { 'x-api-key': ADMIN },
  payload: { is_active: false },
});
const pausedAccess = await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': KEY_A } });
expect('管理员暂停成员后该成员立即返回 401', pauseA.statusCode === 200 && pausedAccess.statusCode === 401, `pause=${pauseA.statusCode} access=${pausedAccess.statusCode}`);

const rotateA = await app.inject({
  method: 'POST', url: `/api/members/${A_ID}/rotate-key`,
  headers: { 'x-api-key': ADMIN },
});
const newKeyA = rotateA.json().api_key as string;
const oldKeyFail = await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': KEY_A } });
const newKeyOk = await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': newKeyA } });
expect(
  '重置成员 Key 后旧 Key 失效、新 Key 立即生效且保留历史数据',
  rotateA.statusCode === 200 && oldKeyFail.statusCode === 401 && newKeyOk.statusCode === 200,
  `rotate=${rotateA.statusCode} old=${oldKeyFail.statusCode} new=${newKeyOk.statusCode}`,
);

// --- v3 P0/P1 新增能力验收：课表(本人写家人读)、考试/预算/设置(私有)、导出、手动备份、AI会话 ---
const courseId = randomUUID();
const createCourse = await app.inject({
  method: 'PUT', url: '/api/courses',
  headers: { 'x-api-key': ADMIN },
  payload: {
    id: courseId, name: '高等数学', teacher: '张教授', location: '一教203',
    weekday: 1, start_period: 1, end_period: 2, start_week: 1, end_week: 16, parity: 'all',
  },
});
const familyReadCourse = await app.inject({ method: 'GET', url: '/api/courses', headers: { 'x-api-key': newKeyA } });
const familyEditCourse = await app.inject({
  method: 'PUT', url: '/api/courses',
  headers: { 'x-api-key': newKeyA },
  payload: { id: courseId, name: '恶意修改课表' },
});
const familyDelCourse = await app.inject({
  method: 'DELETE', url: `/api/courses/${courseId}`,
  headers: { 'x-api-key': newKeyA },
});
expect(
  '课表：本人可写、家人只读可见、家人修改/删除返回 403',
  createCourse.statusCode === 201 &&
    familyReadCourse.json().rows.some((r: { id: string }) => r.id === courseId) &&
    familyEditCourse.statusCode === 403 &&
    familyDelCourse.statusCode === 403,
  `create=${createCourse.statusCode} edit=${familyEditCourse.statusCode} del=${familyDelCourse.statusCode}`,
);

const examId = randomUUID();
const createExam = await app.inject({
  method: 'PUT', url: '/api/exams',
  headers: { 'x-api-key': ADMIN },
  payload: { id: examId, name: '高数期末考试', exam_date: '2027-01-10', notes: '重点复习微积分' },
});
const otherSeesExam = await app.inject({ method: 'GET', url: '/api/exams', headers: { 'x-api-key': newKeyA } });
expect(
  '考试倒计时：私有隔离（他人不可见）',
  createExam.statusCode === 201 && !otherSeesExam.json().rows.some((r: { id: string }) => r.id === examId),
  `create=${createExam.statusCode} otherCount=${otherSeesExam.json().rows.length}`,
);

const budgetId = randomUUID();
const createBudget = await app.inject({
  method: 'PUT', url: '/api/budgets',
  headers: { 'x-api-key': ADMIN },
  payload: { id: budgetId, month: '2026-12', category: '餐饮', amount: 1200 },
});
const otherSeesBudget = await app.inject({ method: 'GET', url: '/api/budgets', headers: { 'x-api-key': newKeyA } });
expect(
  '月度预算：私有隔离（他人不可见）',
  createBudget.statusCode === 201 && !otherSeesBudget.json().rows.some((r: { id: string }) => r.id === budgetId),
  `create=${createBudget.statusCode}`,
);

const saveSettings = await app.inject({
  method: 'PUT', url: '/api/member-settings',
  headers: { 'x-api-key': ADMIN },
  payload: { scene_mode: 'student', term_start_date: '2026-09-07', font_scale: 1.0, weather_city: '成都', weather_province: '四川', weather_district: '简阳' },
});
const otherSeesSettings = await app.inject({ method: 'GET', url: '/api/member-settings', headers: { 'x-api-key': newKeyA } });
expect(
  '成员个人配置（member_settings）：支持无 id 写入且严格私有隔离',
  saveSettings.statusCode === 201 && otherSeesSettings.json().rows.length === 0,
  `save=${saveSettings.statusCode} other=${otherSeesSettings.json().rows.length}`,
);
const ownSettings = await app.inject({ method: 'GET', url: '/api/member-settings', headers: { 'x-api-key': ADMIN } });
const ownSettingsRow = ownSettings.json().rows.find((r: { weather_city?: string | null }) => r.weather_city === '成都') as
  | { weather_city?: string | null; weather_province?: string | null; weather_district?: string | null }
  | undefined;
expect(
  '按地区简报所需成员设置 weather_province/weather_district：resources 白名单放行并持久化',
  ownSettingsRow?.weather_city === '成都' && ownSettingsRow?.weather_province === '四川' && ownSettingsRow?.weather_district === '简阳',
  `row=${JSON.stringify(ownSettingsRow)}`,
);

const exportJson = await app.inject({ method: 'GET', url: '/api/export?format=json', headers: { 'x-api-key': newKeyA } });
const exportCsv = await app.inject({ method: 'GET', url: '/api/export?format=csv&resource=courses', headers: { 'x-api-key': ADMIN } });
const exportBody = exportJson.json();
expect(
  '一键导出 JSON/CSV：按成员权限裁剪，不泄露他人私有考试/预算',
  exportJson.statusCode === 200 &&
    exportBody.data?.exams?.length === 0 &&
    exportBody.data?.budgets?.length === 0 &&
    exportCsv.statusCode === 200 &&
    exportCsv.body.includes('高等数学'),
  `json=${exportJson.statusCode} csv=${exportCsv.statusCode}`,
);

// --- v4 回归：导出不再只取前 2000 条静默截断（JSON/CSV 都循环分页取全）---
{
  const dbExport = getDb();
  const bulkInsert = dbExport.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, 'expense', 'verify-bulk', 'manual', 'confirmed', '导出分页回归', ?, ?, ?)`,
  );
  const bulkTs = '2026-12-19T12:00:00.000Z';
  dbExport.transaction(() => {
    for (let i = 0; i < 2005; i++) {
      bulkInsert.run(`verify-bulk-${String(i).padStart(4, '0')}`, ADMIN_ID, 1 + (i % 7), `2026-12-19T12:${String(Math.floor(i / 60) % 60).padStart(2, '0')}:${String(i % 60).padStart(2, '0')}.000Z`, bulkTs, bulkTs);
    }
  })();
  const expectedTx = (dbExport.prepare(
    `SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL AND owner_id = ?`,
  ).get(ADMIN_ID) as { c: number }).c;
  const bulkExportJson = await app.inject({ method: 'GET', url: '/api/export?format=json', headers: { 'x-api-key': ADMIN } });
  const bulkExportCsv = await app.inject({ method: 'GET', url: '/api/export?format=csv&resource=transactions', headers: { 'x-api-key': ADMIN } });
  const bulkBody = bulkExportJson.json();
  const exportedCount = Array.isArray(bulkBody.data?.transactions) ? bulkBody.data.transactions.length : -1;
  expect(
    'JSON 导出循环分页取全超过 2000 条的资源（transactions 无静默截断）',
    expectedTx > 2000 && bulkExportJson.statusCode === 200 && exportedCount === expectedTx,
    `status=${bulkExportJson.statusCode} exported=${exportedCount} expected=${expectedTx}`,
  );
  expect(
    'CSV 导出循环分页取全超过 2000 条的资源（首尾记录都在）',
    bulkExportCsv.statusCode === 200 &&
      bulkExportCsv.body.includes('verify-bulk-0000') &&
      bulkExportCsv.body.includes('verify-bulk-2004'),
    `status=${bulkExportCsv.statusCode} length=${bulkExportCsv.body.length}`,
  );
}

const adminBackup = await app.inject({ method: 'POST', url: '/api/admin/backup', headers: { 'x-api-key': ADMIN } });
const memberBackup = await app.inject({ method: 'POST', url: '/api/admin/backup', headers: { 'x-api-key': newKeyA } });
expect(
  '管理员可手动触发在线快照备份，普通成员 403',
  adminBackup.statusCode === 200 && adminBackup.json().ok === true && memberBackup.statusCode === 403,
  `admin=${adminBackup.statusCode} member=${memberBackup.statusCode}`,
);

const aiConvs = await app.inject({ method: 'GET', url: '/api/ai/conversations', headers: { 'x-api-key': ADMIN } });
expect(
  'AI 对话会话列表与 5 小时 500 万配额接口正常',
  aiConvs.statusCode === 200 &&
    aiConvs.json().quota?.window_hours === 5 &&
    aiConvs.json().quota?.window_limit === 5_000_000,
  `status=${aiConvs.statusCode} quota=${JSON.stringify(aiConvs.json().quota)}`,
);

// --- v3 P2 家庭协作与扩展功能验收 ---
const famMembers = await app.inject({ method: 'GET', url: '/api/family/members', headers: { 'x-api-key': newKeyA } });
expect(
  '普通成员可读取家庭成员基础名录（用于 @ 提及，不泄露 Key）',
  famMembers.statusCode === 200 &&
    famMembers.json().members.length === 2 &&
    !famMembers.body.includes('api_key_hash'),
  `status=${famMembers.statusCode}`,
);

const wishId = randomUUID();
const createWish = await app.inject({
  method: 'PUT', url: '/api/wishlist',
  headers: { 'x-api-key': ADMIN },
  payload: { id: wishId, title: '机械键盘', current_price: 299, target_price: 259, status: 'watching' },
});
const otherWish = await app.inject({ method: 'GET', url: '/api/wishlist', headers: { 'x-api-key': newKeyA } });
expect(
  '心愿单：私有隔离（他人不可见）',
  createWish.statusCode === 201 && !otherWish.json().rows.some((r: { id: string }) => r.id === wishId),
);

const gradeId = randomUUID();
const createGrade = await app.inject({
  method: 'PUT', url: '/api/grades',
  headers: { 'x-api-key': ADMIN },
  payload: { id: gradeId, course_name: '高等数学', score: 93, credit: 5, semester: '2026秋' },
});
const otherGrade = await app.inject({ method: 'GET', url: '/api/grades', headers: { 'x-api-key': newKeyA } });
expect(
  '成绩/GPA：严格仅自己可见',
  createGrade.statusCode === 201 && !otherGrade.json().rows.some((r: { id: string }) => r.id === gradeId),
);

const shopId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/shopping',
  headers: { 'x-api-key': ADMIN },
  payload: { id: shopId, title: '纯牛奶', qty: '2箱', added_by: '我' },
});
const aSeesShop = await app.inject({ method: 'GET', url: '/api/shopping', headers: { 'x-api-key': newKeyA } });
const choreId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/chores',
  headers: { 'x-api-key': ADMIN },
  payload: { id: choreId, title: '拖地', rotation_json: '["我","家人A"]', week_anchor: '2026-12-14' },
});
const aSeesChore = await app.inject({ method: 'GET', url: '/api/chores', headers: { 'x-api-key': newKeyA } });
expect(
  '共享购物清单与家务轮值全家可见',
  aSeesShop.json().rows.some((r: { id: string }) => r.id === shopId) &&
    aSeesChore.json().rows.some((r: { id: string }) => r.id === choreId),
);

const medId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/medications',
  headers: { 'x-api-key': ADMIN },
  payload: { id: medId, person_name: '爷爷', med_name: '降压药', dosage: '1片', schedule_time: '08:00, 20:00' },
});
const aSeesMed = await app.inject({ method: 'GET', url: '/api/medications', headers: { 'x-api-key': newKeyA } });
const pkgId = randomUUID();
await app.inject({
  method: 'PUT', url: '/api/packages',
  headers: { 'x-api-key': ADMIN },
  payload: { id: pkgId, title: '机械键盘', carrier: '顺丰', tracking_no: 'SF123456789' },
});
const aSeesPkg = await app.inject({ method: 'GET', url: '/api/packages', headers: { 'x-api-key': newKeyA } });
const verRes = await app.inject({ method: 'GET', url: '/api/app/version' });
expect(
  '用药提醒共享、包裹记录私有隔离、版本检查免鉴权可用',
  aSeesMed.json().rows.some((r: { id: string }) => r.id === medId) &&
    !aSeesPkg.json().rows.some((r: { id: string }) => r.id === pkgId) &&
    verRes.statusCode === 200 &&
    typeof verRes.json().version === 'string',
);

// --- 吊销 Key ---
const revoke = await app.inject({
  method: 'DELETE', url: `/api/members/${A_ID}`,
  headers: { 'x-api-key': ADMIN },
});
expect('admin 可吊销成员 Key', revoke.statusCode === 200, `status=${revoke.statusCode}`);
const afterRevoke = await app.inject({ method: 'GET', url: '/api/todos', headers: { 'x-api-key': KEY_A } });
expect('吊销后该 Key 立即失效（401）', afterRevoke.statusCode === 401, `status=${afterRevoke.statusCode}`);

const selfRevoke = await app.inject({
  method: 'DELETE', url: `/api/members/${ADMIN_ID}`,
  headers: { 'x-api-key': ADMIN },
});
expect('不能吊销自己的 Key', selfRevoke.statusCode === 400, `status=${selfRevoke.statusCode}`);

// --- 备份 ---
const { backupDb } = await import('../src/db/backup.js');
const backupPath = backupDb(join(tmp, 'backups'));
const Database = (await import('better-sqlite3')).default;
const bdb = new Database(backupPath, { readonly: true });
const bcount = (bdb.prepare('SELECT COUNT(*) AS c FROM members').get() as { c: number }).c;
bdb.close();
expect('VACUUM INTO 备份可读且数据完整', bcount === 2, `members in backup=${bcount}`);

// --- 增量同步 keyset 协议（change_seq）：2111 条翻页中新增/软删/改排序字段，逐条对账 ---
{
  const db = getDb();
  const adminId = (db.prepare(`SELECT id FROM members WHERE role = 'admin' LIMIT 1`).get() as { id: string }).id;
  const ts = '2026-02-01T00:00:00.000Z';
  const insSync = db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, 'expense', 'sync-check', 'manual', 'confirmed', ?, ?, ?, ?)`,
  );
  db.transaction(() => {
    for (let i = 0; i < 2111; i += 1) {
      insSync.run(`sync-${String(i).padStart(5, '0')}`, adminId, 500 + i / 100, `sync-${i}`, ts, ts, ts);
    }
  })();
  const getPage = async (url: string) => app.inject({ method: 'GET', url, headers: { 'x-api-key': ADMIN } });
  const kp1 = await getPage('/api/transactions?limit=1000&after_seq=0');
  const kp2 = await getPage(`/api/transactions?limit=1000&cursor=${encodeURIComponent(kp1.json().next_cursor)}`);
  const k1 = kp1.json();
  const k2 = kp2.json();
  expect(
    'keyset 分页：after_seq=0 首页 1000 条、cursor 推进第 2 页 1000 条，均 has_more',
    kp1.statusCode === 200 && kp2.statusCode === 200 && k1.rows.length === 1000 && k2.rows.length === 1000 && k1.has_more === true && k2.has_more === true && k1.rows[0].change_seq < k1.rows[999].change_seq,
  );
  const deletedId = 'sync-01500';
  const updatedId = 'sync-01800';
  const addedId = 'sync-new-0001';
  const delR = await app.inject({ method: 'DELETE', url: `/api/transactions/${deletedId}`, headers: { 'x-api-key': ADMIN } });
  const updR = await app.inject({
    method: 'PUT', url: '/api/transactions', headers: { 'x-api-key': ADMIN },
    payload: { id: updatedId, amount: 432.1, type: 'expense', occurred_at: '2027-02-01T00:00:00.000Z', note: 'sync-updated' },
  });
  const addR = await app.inject({
    method: 'PUT', url: '/api/transactions', headers: { 'x-api-key': ADMIN },
    payload: { id: addedId, amount: 987.65, type: 'expense', occurred_at: '2025-02-01T00:00:00.000Z', note: 'sync-added' },
  });
  expect('翻页期间软删/改排序字段/新增均成功', delR.statusCode === 200 && updR.statusCode === 200 && addR.statusCode === 201);
  const cursorAfter2 = k2.next_cursor as string;
  const retry1 = await getPage(`/api/transactions?limit=1000&cursor=${encodeURIComponent(cursorAfter2)}`);
  const retry2 = await getPage(`/api/transactions?limit=1000&cursor=${encodeURIComponent(cursorAfter2)}`);
  expect('断网重试同一 cursor：两次响应完全一致', retry1.statusCode === 200 && retry1.body === retry2.body);
  const seenIds = new Set<string>([...k1.rows, ...k2.rows].map((r: { id: string }) => r.id));
  const allSyncRows: Array<Record<string, unknown>> = [...k1.rows, ...k2.rows];
  let pageBody = retry1.json();
  let dup = false;
  for (;;) {
    for (const row of pageBody.rows as Array<Record<string, unknown>>) {
      if (seenIds.has(String(row.id))) dup = true;
      seenIds.add(String(row.id));
      allSyncRows.push(row);
    }
    if (!pageBody.has_more || !pageBody.next_cursor) break;
    const next = await getPage(`/api/transactions?limit=1000&cursor=${encodeURIComponent(pageBody.next_cursor)}`);
    if (next.statusCode !== 200) { pageBody = { rows: [], has_more: false, next_cursor: null }; break; }
    pageBody = next.json();
  }
  const dbTx = new Map<string, Record<string, unknown>>();
  // 仅当前成员可见的行（private 资源：owner_id 必须是本人；其他成员的私有账单不参与比对）
  for (const r of db.prepare('SELECT id, amount, change_seq, updated_at, deleted_at, occurred_at FROM transactions WHERE owner_id = ?').all(adminId) as Array<Record<string, unknown>>) {
    dbTx.set(String(r.id), r);
  }
  const missingIds = [...dbTx.keys()].filter((id) => !seenIds.has(id));
  let rowMismatch = 0;
  for (const row of allSyncRows) {
    const d = dbTx.get(String(row.id));
    if (!d || row.amount !== d.amount || row.change_seq !== d.change_seq || row.updated_at !== d.updated_at || (row.deleted_at ?? null) !== (d.deleted_at ?? null)) rowMismatch += 1;
  }
  const delRow = allSyncRows.find((r) => r.id === deletedId);
  const updRow = allSyncRows.find((r) => r.id === updatedId);
  expect(
    'keyset 读完后按 ID 不重不漏，并逐条对齐金额/版本/软删标记',
    !dup && missingIds.length === 0 && allSyncRows.length === seenIds.size && seenIds.size === dbTx.size && rowMismatch === 0 && typeof delRow?.deleted_at === 'string',
    `rows=${allSyncRows.length} unique=${seenIds.size} db=${dbTx.size} missing=${missingIds.length} mismatch=${rowMismatch} dup=${dup}`,
  );
  expect(
    '翻页期间改排序字段的未读行只出现一次且为最新版本（amount=432.1）',
    updRow?.amount === 432.1 && updRow?.occurred_at === '2027-02-01T00:00:00.000Z' && allSyncRows.filter((r) => r.id === updatedId).length === 1,
  );
  const endK = await getPage(`/api/transactions?limit=10&cursor=${encodeURIComponent(k2.next_cursor as string)}`);
  const legacyK = await getPage('/api/transactions?limit=10&offset=0');
  expect(
    '旧协议结构保持（cursor 为 updated_at、next_offset 存在、无 next_cursor）；非法 cursor 返回 400',
    typeof legacyK.json().cursor === 'string' && !Number.isNaN(Date.parse(legacyK.json().cursor)) && legacyK.json().next_offset === 10 && !('next_cursor' in legacyK.json()) &&
      (await getPage('/api/transactions?cursor=bad')).statusCode === 400 && endK.statusCode === 200,
  );
  const counterBefore = (db.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value;
  const seqBefore = (db.prepare(`SELECT change_seq FROM transactions WHERE id = 'sync-01800'`).get() as { change_seq: number }).change_seq;
  migrateChangeSeq(db);
  migrateChangeSeq(db);
  const counterAfter = (db.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value;
  const seqAfter = (db.prepare(`SELECT change_seq FROM transactions WHERE id = 'sync-01800'`).get() as { change_seq: number }).change_seq;
  expect('迁移连续执行两次幂等：计数器与已有行 change_seq 不变', counterBefore === counterAfter && seqBefore === seqAfter, `counter ${counterBefore}->${counterAfter} seq ${seqBefore}->${seqAfter}`);
  const csvK = await app.inject({ method: 'GET', url: '/api/export?format=csv&resource=transactions', headers: { 'x-api-key': ADMIN } });
  const jsonK = await app.inject({ method: 'GET', url: '/api/export?format=json', headers: { 'x-api-key': ADMIN } });
  const expRows = (jsonK.json().data.transactions as Array<{ id: string }>);
  expect(
    '导出 keyset：JSON/CSV 导出在 >2000 条（含并发新增/软删）下完整且排除软删行',
    jsonK.statusCode === 200 && expRows.length === dbTx.size - 1 && expRows.some((r) => r.id === addedId) && !expRows.some((r) => r.id === deletedId) &&
      csvK.statusCode === 200 && csvK.body.includes(addedId) && !csvK.body.includes(`${deletedId},`),
    `json=${expRows.length} db=${dbTx.size}`,
  );
}

// --- 汇总 ---
await app.close();

const failed = checks.filter((c) => !c.ok);
console.log('');
for (const c of checks) {
  console.log(`${c.ok ? '  PASS' : '  FAIL'}  ${c.name}${c.detail && !c.ok ? `   → ${c.detail}` : ''}`);
}
console.log('');
console.log(`总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);

// 不调用 process.exit / closeDb：better-sqlite3 的原生语句终结器在 isolate
// 释放阶段与 process.exit 竞态会导致 Assertion failed: (env) != nullptr。
// 用 exitCode 让 Node 自然退出。
process.exitCode = failed.length === 0 ? 0 : 1;
