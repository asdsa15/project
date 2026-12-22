/**
 * LifeOS v1.6 · 证件/保单字段级加密 + 生物识别（服务端部分）验收脚本。
 * 运行：cd server && npx tsx scripts/check-sensitive-docs.mts
 *
 * 全程使用 mkdtemp 临时 SQLite 数据库 + 127.0.0.1 随机端口真实 HTTP fetch，不联网、不读业务 .env、不启动/重置真实数据库。
 * 覆盖：AES-256-GCM 加解密往返 / 随机 IV / 错误密钥 / 篡改 / AAD 换绑失败 / scrypt 口令派生 / key id 轮换；
 *      API 列表不含明文只含脱敏与存在标记；reveal 明文并写审计（审计无明文）；owner 隔离；
 *      管理员跨成员只读脱敏与审计；到期/过期查询；输入校验；软删抹除密文；无密钥 503 行为。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomBytes } from 'node:crypto';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-sensitive-docs-'));
const dbPath = join(tmpDir, 'vault.db');
Object.assign(process.env, {
  DB_PATH: dbPath,
  LOG_LEVEL: 'error',
  LIFEOS_ADMIN_KEY: 'admin-key-for-sensitive-docs-check-0123456789',
  LIFEOS_ADMIN_NAME: '管理员',
  RATE_LIMIT_PER_MIN: '100000',
  LLM_API_KEY: '',
  LLM_BASE_URL: '',
  LLM_MODEL: '',
  LIFEOS_SECRET_KEY: '',
  AI_TOOLS_MODE: 'auto',
  // 先显式置空，确保不会从真实 .env 读到业务密钥
  LIFEOS_VAULT_KEY: '',
  LIFEOS_VAULT_KEY_ID: '',
  LIFEOS_VAULT_PREVIOUS_KEYS: '',
});

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const {
  encryptField,
  decryptField,
  VaultUnavailableError,
  VaultDecryptError,
  VAULT_ENVELOPE_VERSION,
} = await import('../src/lib/vault-crypto.js');
const { maskNumber } = await import('../src/lib/sensitive-docs.js');

const KEY1 = randomBytes(32).toString('hex');
const KEY2 = randomBytes(32).toString('hex');
const ADMIN_KEY = process.env.LIFEOS_ADMIN_KEY as string;

let passed = 0;
let failed = 0;
const failures: string[] = [];
function check(name: string, cond: boolean, detail = ''): void {
  if (cond) {
    passed++;
    console.log(`  PASS ${name}`);
  } else {
    failed++;
    failures.push(name);
    console.error(`  FAIL ${name}${detail ? ` :: ${detail}` : ''}`);
  }
}
function expectThrows(name: string, fn: () => unknown, Ctor: new (...args: never[]) => Error): void {
  let err: unknown;
  try {
    fn();
  } catch (e) {
    err = e;
  }
  check(name, err instanceof Ctor, err ? String(err) : 'no throw');
}

// ---------------------------------------------------------------------------
// 1. 纯加密单元测试
// ---------------------------------------------------------------------------
console.log('[1] vault-crypto unit');
delete process.env.LIFEOS_VAULT_KEY;
delete process.env.LIFEOS_VAULT_KEY_ID;
delete process.env.LIFEOS_VAULT_PREVIOUS_KEYS;
expectThrows('无密钥 encrypt → VaultUnavailableError', () => encryptField('secret', { recordId: 'sd_1', field: 'doc_no' }), VaultUnavailableError);
expectThrows('无密钥 decrypt → VaultUnavailableError', () => decryptField(`${VAULT_ENVELOPE_VERSION}.v1.a.b.c`, { recordId: 'sd_1', field: 'doc_no' }), VaultUnavailableError);
process.env.LIFEOS_VAULT_KEY = KEY1;
process.env.LIFEOS_VAULT_KEY_ID = 'k1';
const ctx = { recordId: 'sd_unit_1', field: 'doc_no' };
const env1 = encryptField('110101199001011234', ctx);
const env2 = encryptField('110101199001011234', ctx);
const parts = env1.split('.');
check('信封格式 version.keyId.iv.tag.ct 共 5 段', parts.length === 5 && parts[0] === VAULT_ENVELOPE_VERSION && parts[1] === 'k1', env1);
check('密文不含明文', !env1.includes('110101199001011234'));
check('IV 随机：同明文两次密文不同', env1 !== env2);
check('加解密往返一致', decryptField(env1, ctx) === '110101199001011234');
check('中文明文往返一致', decryptField(encryptField('保单备注：受益人 张三 🛡', { recordId: 'sd_unit_1', field: 'note' }), { recordId: 'sd_unit_1', field: 'note' }) === '保单备注：受益人 张三 🛡');
expectThrows('密文篡改（改最后一个字符）→ VaultDecryptError', () => {
  const last = parts[4];
  const flipped = last.slice(0, -1) + (last.endsWith('A') ? 'B' : 'A');
  decryptField([parts[0], parts[1], parts[2], parts[3], flipped].join('.'), ctx);
}, VaultDecryptError);
expectThrows('tag 篡改 → VaultDecryptError', () => {
  const tag = parts[3];
  decryptField([parts[0], parts[1], parts[2], tag.slice(0, -1) + (tag.endsWith('A') ? 'B' : 'A'), parts[4]].join('.'), ctx);
}, VaultDecryptError);
expectThrows('IV 篡改 → VaultDecryptError', () => {
  const iv = parts[2];
  decryptField([parts[0], parts[1], iv.slice(0, -1) + (iv.endsWith('A') ? 'B' : 'A'), parts[3], parts[4]].join('.'), ctx);
}, VaultDecryptError);
expectThrows('AAD 换绑到其他记录 id → VaultDecryptError', () => decryptField(env1, { recordId: 'sd_unit_2', field: 'doc_no' }), VaultDecryptError);
expectThrows('AAD 换绑到其他字段名 → VaultDecryptError', () => decryptField(env1, { recordId: 'sd_unit_1', field: 'note' }), VaultDecryptError);
expectThrows('截断密文 → VaultDecryptError', () => decryptField(env1.slice(0, 12), ctx), VaultDecryptError);
expectThrows('格式版本错误 → VaultDecryptError', () => decryptField(env1.replace(/^lsv1/, 'lsv9'), ctx), VaultDecryptError);
process.env.LIFEOS_VAULT_KEY = KEY2;
expectThrows('错误密钥解密 → VaultDecryptError', () => decryptField(env1, ctx), VaultDecryptError);
process.env.LIFEOS_VAULT_KEY = KEY1;
check('恢复正确密钥可解', decryptField(env1, ctx) === '110101199001011234');

// key 轮换：新密钥 k2 加密，旧密钥 k1 放入 PREVIOUS 仍可解旧密文
process.env.LIFEOS_VAULT_KEY = KEY2;
process.env.LIFEOS_VAULT_KEY_ID = 'k2';
process.env.LIFEOS_VAULT_PREVIOUS_KEYS = JSON.stringify({ k1: KEY1 });
const envK2 = encryptField('轮换后新数据', ctx);
check('轮换后新密文使用新 keyId', envK2.split('.')[1] === 'k2');
check('轮换后旧密文仍可用 previous key 解密', decryptField(env1, ctx) === '110101199001011234');
check('轮换后新密文可解', decryptField(envK2, ctx) === '轮换后新数据');
delete process.env.LIFEOS_VAULT_PREVIOUS_KEYS;
expectThrows('移除旧密钥后旧密文无法解密', () => decryptField(env1, ctx), VaultDecryptError);

// 口令派生（scrypt）与 base64 形式
process.env.LIFEOS_VAULT_KEY = 'correct horse battery staple';
process.env.LIFEOS_VAULT_KEY_ID = 'p1';
const envP1 = encryptField('口令派生密钥', { recordId: 'sd_p', field: 'note' });
process.env.LIFEOS_VAULT_KEY = 'scrypt:correct horse battery staple';
const envP2 = encryptField('口令派生密钥', { recordId: 'sd_p', field: 'note' });
check('口令与 scrypt: 前缀派生同一密钥可互解', decryptField(envP1, { recordId: 'sd_p', field: 'note' }) === '口令派生密钥' && decryptField(envP2, { recordId: 'sd_p', field: 'note' }) === '口令派生密钥');
process.env.LIFEOS_VAULT_KEY = 'wrong passphrase!!';
expectThrows('错误口令无法解密', () => decryptField(envP1, { recordId: 'sd_p', field: 'note' }), VaultDecryptError);
process.env.LIFEOS_VAULT_KEY = randomBytes(32).toString('base64');
delete process.env.LIFEOS_VAULT_KEY_ID;
const envB64 = encryptField('base64 密钥', { recordId: 'sd_b', field: 'doc_no' });
check('base64 32 字节密钥可用且 keyId 默认 v1', envB64.split('.')[1] === 'v1' && decryptField(envB64, { recordId: 'sd_b', field: 'doc_no' }) === 'base64 密钥');
check('maskNumber 保留头尾并隐藏中段', maskNumber('110101199001011234') === '110******1234' && maskNumber('1234') === '****' && maskNumber('') === '');

// ---------------------------------------------------------------------------
// 2. HTTP API（真实随机端口）
// ---------------------------------------------------------------------------
bootstrapAdmin();
const app = await buildApp();
let base = '';
const req = async (method: string, path: string, opts: { key?: string; body?: unknown } = {}) => {
  const res = await fetch(`${base}${path}`, {
    method,
    headers: {
      ...(opts.key ? { 'X-API-Key': opts.key } : {}),
      ...(opts.body !== undefined ? { 'Content-Type': 'application/json' } : {}),
    },
    body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
  });
  const text = await res.text();
  let json: any = null;
  try {
    json = JSON.parse(text);
  } catch {
    json = null;
  }
  return { status: res.status, json, text, headers: res.headers };
};

try {
  base = await app.listen({ port: 0, host: '127.0.0.1' });
  console.log(`[2] HTTP API at ${base} (temp DB ${dbPath})`);

  // 成员
  const mk = async (name: string) => {
    const r = await req('POST', '/api/members', { key: ADMIN_KEY, body: { name } });
    assert.equal(r.status, 201, r.text);
    return r.json as { id: string; api_key: string; name: string };
  };
  const bob = await mk('鲍勃');
  const carol = await mk('卡萝');
  const adminList = await req('GET', '/api/members', { key: ADMIN_KEY });
  const admin = (adminList.json as any).members?.find((m: any) => m.role === 'admin') ?? (adminList.json as any).items?.find((m: any) => m.role === 'admin');
  const adminId = admin?.id ?? 'admin';
  check('管理员账号可用于 bootstrap', typeof adminId === 'string');

  // 2.1 无密钥行为
  console.log('[3] 无密钥 → 明确 503，不回退明文');
  delete process.env.LIFEOS_VAULT_KEY;
  delete process.env.LIFEOS_VAULT_KEY_ID;
  const st0 = await req('GET', '/api/sensitive-docs/status', { key: bob.api_key });
  check('无密钥 /status → available=false', st0.status === 200 && st0.json.vault.available === false && st0.json.vault.key_id === null, st0.text);
  const noKeyCreate = await req('POST', '/api/sensitive-docs', { key: bob.api_key, body: { title: '无密钥', doc_type: 'id_card', doc_no: '110101199001019999' } });
  check('无密钥 POST → 503 vault_unavailable', noKeyCreate.status === 503 && noKeyCreate.json?.error === 'vault_unavailable', noKeyCreate.text);
  check('无密钥 POST 响应/库中不含明文', !noKeyCreate.text.includes('110101199001019999') && !JSON.stringify(getDb().prepare(`SELECT * FROM sensitive_docs`).all()).includes('110101199001019999'));
  const noKeyList = await req('GET', '/api/sensitive-docs', { key: bob.api_key });
  check('无密钥 GET 列表 → 200 空列表（仅元数据）', noKeyList.status === 200 && noKeyList.json.items.length === 0 && noKeyList.json.vault.available === false, noKeyList.text);
  process.env.LIFEOS_VAULT_KEY = 'MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY='; // 32 字节 base64（测试专用）
  process.env.LIFEOS_VAULT_KEY_ID = 'k1';
  const badCfg = await req('GET', '/api/sensitive-docs/status', { key: bob.api_key });
  check('配置有效密钥后 available=true 且回显 key_id', badCfg.status === 200 && badCfg.json.vault.available === true && badCfg.json.vault.key_id === 'k1', badCfg.text);

  // 2.2 创建 + 列表脱敏
  console.log('[4] 创建 / 列表脱敏 / 明文不泄露');
  const PLAIN_ID = '110101199001011234';
  const PLAIN_POLICY = 'PICC-2026-000123456';
  const PLAIN_NOTE = '安全备注：受益人张三，密码提示仅本人知晓-ZZTOPSECRET';
  const today = new Date(Date.now() + 8 * 3600e3).toISOString().slice(0, 10);
  const addDays = (n: number) => new Date(Date.parse(`${today}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);
  const created = await req('POST', '/api/sensitive-docs', {
    key: bob.api_key,
    body: {
      title: '本人身份证',
      doc_type: 'id_card',
      doc_no: PLAIN_ID,
      policy_no: PLAIN_POLICY,
      holder: '张三',
      issuer: '北京市公安局',
      issued_at: '2020-01-01',
      expiry_date: addDays(20),
      note: PLAIN_NOTE,
      remind_days: 30,
      attachments: [
        { name: 'front.jpg', mime: 'image/jpeg', size: 123456, local_ref: 'file:///local/vault/front.jpg' },
        { name: 'back.jpg', mime: 'image/jpeg', size: 100, local_ref: 'attachments/local/back.jpg' },
      ],
      owner_id: bob.id,
    },
  });
  check('POST 创建 → 201', created.status === 201, created.text);
  const doc1 = created.json.doc;
  check('创建响应只含脱敏号', doc1.doc_no_masked === '110******1234' && doc1.has_doc_no === true && doc1.policy_no_masked === 'PIC******3456' && doc1.has_policy_no === true && doc1.has_note === true, JSON.stringify(doc1));
  check('创建响应不含任何明文字段/明文', !created.text.includes(PLAIN_ID) && !created.text.includes(PLAIN_POLICY) && !created.text.includes('ZZTOPSECRET') && !('doc_no' in doc1) && !('note' in doc1) && !('policy_no' in doc1) && !('doc_no_enc' in doc1));
  check('响应 Cache-Control: no-store', String(created.headers.get('cache-control')).includes('no-store'));

  // 直接查库：只有密文
  const row1 = getDb().prepare(`SELECT * FROM sensitive_docs WHERE id = ?`).get(doc1.id) as any;
  check('DB 行 doc_no_enc/policy_no_enc/note_enc 均为 lsv1 信封', row1.doc_no_enc.startsWith('lsv1.k1.') && row1.policy_no_enc.startsWith('lsv1.k1.') && row1.note_enc.startsWith('lsv1.k1.'));
  const rawDb = JSON.stringify(getDb().prepare(`SELECT * FROM sensitive_docs`).all());
  check('DB 全表不含任何明文', !rawDb.includes(PLAIN_ID) && !rawDb.includes(PLAIN_POLICY) && !rawDb.includes('ZZTOPSECRET'));
  check('DB 密文不等于明文且含随机 IV（每次加密不同）', row1.doc_no_enc !== PLAIN_ID && row1.doc_no_enc.split('.')[2].length >= 16);

  const bobList = await req('GET', '/api/sensitive-docs', { key: bob.api_key });
  check('GET 列表 200 且包含本人记录', bobList.status === 200 && bobList.json.items.length === 1 && bobList.json.masked_only === true);
  check('列表全文不含明文/密文字段', !bobList.text.includes(PLAIN_ID) && !bobList.text.includes(PLAIN_POLICY) && !bobList.text.includes('ZZTOPSECRET') && !bobList.text.includes('doc_no_enc') && !bobList.text.includes('_enc'));
  check('列表项含脱敏号、存在标记与到期状态', bobList.json.items[0].doc_no_masked === '110******1234' && bobList.json.items[0].has_note === true && bobList.json.items[0].expiry_status === 'expiring' && bobList.json.items[0].days_to_expiry === 20, JSON.stringify(bobList.json.items[0]));

  // 2.3 校验
  console.log('[5] 输入校验');
  const postInvalid = async (body: unknown, label: string, expectStatus = 400) => {
    const r = await req('POST', '/api/sensitive-docs', { key: bob.api_key, body });
    check(
      `校验：${label} → ${expectStatus}`,
      r.status === expectStatus && (expectStatus < 300 || typeof r.json?.message === 'string'),
      `${r.status} ${r.text}`,
    );
    return r;
  };
  await postInvalid({ title: '', doc_type: 'id_card', doc_no: '123' }, '空 title');
  await postInvalid({ title: 'x'.repeat(101), doc_type: 'id_card', doc_no: '123' }, 'title 超 100 字');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: 'x'.repeat(81) }, 'doc_no 超 80 字');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '' }, 'doc_no 为空');
  await postInvalid({ title: 't', doc_type: 'unknown_type', doc_no: '123' }, '非法 doc_type');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', remind_days: 45 }, '非法 remind_days');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', expiry_date: '2026-02-30' }, '非法日期');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', issued_at: '2026-05-01', expiry_date: '2026-04-01' }, '到期早于签发');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', note: 'n'.repeat(5001) }, 'note 超 5000 字');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', attachments: [{ name: 'a.pdf', mime: 'application/pdf', size: 1, local_ref: 'https://evil.example.com/a.pdf' }] }, '附件第三方 URL 被拒');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', attachments: [{ name: 'a.pdf', mime: 'application/pdf', size: 1, local_ref: 'http://x/a.pdf' }] }, '附件 http URL 被拒');
  await postInvalid({ title: 't', doc_type: 'passport', doc_no: '123', attachments: [{ name: 'a.pdf', mime: 'application/pdf', size: 1, local_ref: 'locals/a.pdf', url: 'https://x' }] }, '附件仅保留白名单元数据（多余 url 字段被丢弃）', 201);
  const extraAtt = (await req('GET', '/api/sensitive-docs?q=t', { key: bob.api_key })).json.items.find((i: any) => i.title === 't');
  check('多余 url 字段未持久化', !!extraAtt && extraAtt.attachments[0].local_ref === 'locals/a.pdf' && !('url' in extraAtt.attachments[0]), JSON.stringify(extraAtt));
  await req('DELETE', `/api/sensitive-docs/${extraAtt.id}`, { key: bob.api_key });
  const badJson = await fetch(`${base}/api/sensitive-docs`, { method: 'POST', headers: { 'X-API-Key': bob.api_key, 'Content-Type': 'application/json' }, body: '{bad json' });
  check('非法 JSON → 4xx JSON', badJson.status >= 400 && badJson.status < 500 && typeof (await badJson.json()).message === 'string');
  const unauth = await req('POST', '/api/sensitive-docs', { body: { title: 't', doc_type: 'id_card', doc_no: '123' } });
  check('未带 API Key → 401 JSON', unauth.status === 401 && typeof unauth.json?.message === 'string', `${unauth.status} ${unauth.text}`);

  // 2.4 更新
  console.log('[6] 更新');
  const updInvalid = await req('PUT', `/api/sensitive-docs/${doc1.id}`, { key: bob.api_key, body: { remind_days: 31 } });
  check('PUT 非法 remind_days → 400', updInvalid.status === 400, updInvalid.text);
  const upd = await req('PUT', `/api/sensitive-docs/${doc1.id}`, {
    key: bob.api_key,
    body: { title: '本人身份证（更新）', expiry_date: addDays(50), note: '更新后的安全备注-NEWSECRET', policy_no: '', remind_days: 60 },
  });
  check('PUT 更新 → 200 且返回脱敏视图', upd.status === 200 && upd.json.doc.title === '本人身份证（更新）' && upd.json.doc.has_note === true && upd.json.doc.has_policy_no === false && upd.json.doc.policy_no_masked === '' && upd.json.doc.expiry_status === 'expiring' && upd.json.doc.remind_days === 60, upd.text);
  const row1b = getDb().prepare(`SELECT * FROM sensitive_docs WHERE id = ?`).get(doc1.id) as any;
  check('更新后密文重加密（note 变化、policy_no 清空）', row1b.note_enc !== row1.note_enc && !row1b.note_enc.includes('NEWSECRET') && row1b.policy_no_enc === null);
  check('更新响应不含新明文', !upd.text.includes('NEWSECRET') && !upd.text.includes(PLAIN_ID));

  // 2.5 reveal + 审计
  console.log('[7] reveal 明文 + 审计');
  const revealBob = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key, body: { purpose: '办理酒店入住核验' } });
  check('本人 reveal → 200 且返回明文', revealBob.status === 200 && revealBob.json.reveal.doc_no === PLAIN_ID && revealBob.json.reveal.policy_no === null && revealBob.json.reveal.note === '更新后的安全备注-NEWSECRET' && revealBob.json.reveal.auto_hide_seconds === 30, revealBob.text);
  check('reveal 响应 Cache-Control: no-store', String(revealBob.headers.get('cache-control')).includes('no-store'));
  const audits = getDb().prepare(`SELECT * FROM sensitive_doc_access_audits WHERE doc_id = ?`).all(doc1.id) as any[];
  check('审计表新增 1 条 reveal 记录（谁/何时/哪条/用途）', audits.length === 1 && audits[0].actor_id === bob.id && audits[0].owner_id === bob.id && audits[0].doc_id === doc1.id && audits[0].purpose === '办理酒店入住核验' && typeof audits[0].at === 'string' && audits[0].action === 'reveal', JSON.stringify(audits));
  const auditDump = JSON.stringify(audits);
  check('审计表不含明文', !auditDump.includes(PLAIN_ID) && !auditDump.includes('ZZTOPSECRET') && !auditDump.includes('NEWSECRET') && !auditDump.includes('1234'));
  const auditBob = await req('GET', `/api/sensitive-docs/${doc1.id}/audit`, { key: bob.api_key });
  check('本人 GET audit → 200 且 1 条、不含明文', auditBob.status === 200 && auditBob.json.items.length === 1 && auditBob.json.items[0].purpose === '办理酒店入住核验' && auditBob.json.items[0].actor_id === bob.id && !auditBob.text.includes(PLAIN_ID), auditBob.text);
  const revealAgain = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key });
  const audits2 = getDb().prepare(`SELECT * FROM sensitive_doc_access_audits WHERE doc_id = ?`).all(doc1.id) as any[];
  check('无 purpose 再次 reveal → 默认用途入审计（共 2 条）', revealAgain.status === 200 && audits2.length === 2 && audits2.every((a) => a.purpose.length > 0), revealAgain.text);

  // 2.6 owner 隔离 + 管理员
  console.log('[8] owner 隔离 / 管理员权限');
  const carolList = await req('GET', '/api/sensitive-docs', { key: carol.api_key });
  check('其他成员列表看不到 bob 的记录', carolList.status === 200 && !carolList.text.includes(doc1.id) && !carolList.text.includes('本人身份证') && carolList.json.count === 0, carolList.text);
  const carolDetail = await req('GET', `/api/sensitive-docs/${doc1.id}`, { key: carol.api_key });
  check('其他成员 GET 详情 → 404（不泄露存在性）', carolDetail.status === 404 && typeof carolDetail.json?.message === 'string');
  const carolPut = await req('PUT', `/api/sensitive-docs/${doc1.id}`, { key: carol.api_key, body: { title: '篡改' } });
  check('其他成员 PUT → 404', carolPut.status === 404 && !JSON.stringify(getDb().prepare(`SELECT title FROM sensitive_docs WHERE id = ?`).get(doc1.id)).includes('篡改'));
  const carolReveal = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: carol.api_key, body: { purpose: '越权' } });
  check('其他成员 reveal → 403 且不返回明文', carolReveal.status === 403 && !carolReveal.text.includes(PLAIN_ID) && !carolReveal.text.includes('NEWSECRET'));
  const carolAudit = await req('GET', `/api/sensitive-docs/${doc1.id}/audit`, { key: carol.api_key });
  check('其他成员 GET audit → 403', carolAudit.status === 403 && !carolAudit.text.includes('办理酒店入住核验'));
  const carolListOther = await req('GET', `/api/sensitive-docs?owner_id=${encodeURIComponent(bob.id)}`, { key: carol.api_key });
  check('其他成员按 owner_id 过滤他人 → 403', carolListOther.status === 403);
  const carolExpiringOther = await req('GET', `/api/sensitive-docs/expiring?owner_id=${encodeURIComponent(bob.id)}`, { key: carol.api_key });
  check('其他成员 expiring owner_id=他人 → 403', carolExpiringOther.status === 403);
  const carolDel = await req('DELETE', `/api/sensitive-docs/${doc1.id}`, { key: carol.api_key });
  check('其他成员 DELETE → 404 且记录仍在', carolDel.status === 404 && !!(getDb().prepare(`SELECT id FROM sensitive_docs WHERE id = ? AND deleted_at IS NULL`).get(doc1.id)));
  const carolCreateOther = await req('POST', '/api/sensitive-docs', { key: carol.api_key, body: { title: 't', doc_type: 'other', doc_no: '1234', owner_id: bob.id } });
  check('其他成员为他人创建 → 403', carolCreateOther.status === 403);
  const beforeAuditCount = (getDb().prepare(`SELECT COUNT(*) AS c FROM sensitive_doc_access_audits`).get() as any).c;
  check('越权 reveal 未写入成功审计', beforeAuditCount === 2, String(beforeAuditCount));

  const adminListBob = await req('GET', `/api/sensitive-docs?owner_id=${encodeURIComponent(bob.id)}`, { key: ADMIN_KEY });
  check('管理员按 owner_id 查看他人列表 → 200 脱敏', adminListBob.status === 200 && adminListBob.json.items.some((i: any) => i.id === doc1.id) && !adminListBob.text.includes(PLAIN_ID) && !adminListBob.text.includes('NEWSECRET'));
  const adminListAll = await req('GET', '/api/sensitive-docs?owner_id=all', { key: ADMIN_KEY });
  check('管理员 owner_id=all → 200', adminListAll.status === 200 && adminListAll.json.items.length >= 1);
  const adminAudit = await req('GET', `/api/sensitive-docs/${doc1.id}/audit`, { key: ADMIN_KEY });
  check('管理员可看他人审计 → 200 不含明文', adminAudit.status === 200 && adminAudit.json.items.length === 2 && !adminAudit.text.includes('NEWSECRET') && !adminAudit.text.includes(PLAIN_ID));
  const adminReveal = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: ADMIN_KEY, body: { purpose: '管理员合规抽查' } });
  check('管理员 reveal → 200 且审计 actor 为管理员', adminReveal.status === 200 && adminReveal.json.reveal.doc_no === PLAIN_ID);
  const audits3 = getDb().prepare(`SELECT * FROM sensitive_doc_access_audits WHERE doc_id = ? ORDER BY rowid ASC`).all(doc1.id) as any[];
  check('管理员 reveal 也入审计（3 条，actor=admin）', audits3.length === 3 && audits3[2].actor_id === adminId && audits3[2].purpose === '管理员合规抽查', JSON.stringify(audits3[2]));
  const adminPutOther = await req('PUT', `/api/sensitive-docs/${doc1.id}`, { key: ADMIN_KEY, body: { title: '管理员改' } });
  check('管理员不能修改他人记录 → 404', adminPutOther.status === 404);

  // 2.7 到期查询
  console.log('[9] 到期/过期查询');
  const mkDoc = async (key: string, title: string, expiry?: string, remind = 30) => {
    const r = await req('POST', '/api/sensitive-docs', { key, body: { title, doc_type: 'insurance_policy', doc_no: `PN-${title}-00012345`, expiry_date: expiry, remind_days: remind, note: '' } });
    assert.equal(r.status, 201, r.text);
    return r.json.doc as any;
  };
  const exp10 = await mkDoc(bob.api_key, '十天后到期', addDays(10), 30);
  const exp50 = await mkDoc(bob.api_key, '五十天后到期', addDays(50), 30);
  const expOver = await mkDoc(bob.api_key, '已过期', addDays(-3), 30);
  const expNone = await mkDoc(bob.api_key, '无到期日');
  const expCarol = await mkDoc(carol.api_key, 'carol十天后到期', addDays(5), 30);
  const e30 = await req('GET', '/api/sensitive-docs/expiring?days=30', { key: bob.api_key });
  check('expiring?days=30 仅本人：含 10 天后 + 已过期 + 之前 doc1(50天/remind 60 不在 30 窗口) 不含 50 天后/无到期日/carol', e30.status === 200 && e30.json.items.some((i: any) => i.id === exp10.id) && e30.json.items.some((i: any) => i.id === expOver.id) && !e30.json.items.some((i: any) => i.id === exp50.id) && !e30.json.items.some((i: any) => i.id === expNone.id) && !e30.json.items.some((i: any) => i.id === expCarol.id), e30.text);
  check('expiring 按到期日升序且仅脱敏', e30.json.items[0].id === expOver.id && e30.json.items[0].expiry_status === 'expired' && e30.json.items[0].days_to_expiry === -3 && !e30.text.includes('PN-十天后到期-00012345') && e30.text.includes('PN-******2345'));
  const e60 = await req('GET', '/api/sensitive-docs/expiring?days=60', { key: bob.api_key });
  check('expiring?days=60 含 50 天后，不含无到期日', e60.status === 200 && e60.json.items.some((i: any) => i.id === exp50.id) && !e60.json.items.some((i: any) => i.id === expNone.id));
  const e5 = await req('GET', '/api/sensitive-docs/expiring?days=5', { key: bob.api_key });
  check('expiring?days=5 不含 10 天后', e5.status === 200 && !e5.json.items.some((i: any) => i.id === exp10.id) && e5.json.items.some((i: any) => i.id === expOver.id));
  const eCarol = await req('GET', '/api/sensitive-docs/expiring?days=30', { key: carol.api_key });
  check('carol expiring 只含自己的记录', eCarol.status === 200 && eCarol.json.items.length === 1 && eCarol.json.items[0].id === expCarol.id);
  const eAdmin = await req('GET', `/api/sensitive-docs/expiring?days=30&owner_id=${encodeURIComponent(bob.id)}`, { key: ADMIN_KEY });
  check('管理员 expiring 按 owner_id 过滤', eAdmin.status === 200 && eAdmin.json.items.some((i: any) => i.id === exp10.id) && !eAdmin.json.items.some((i: any) => i.id === expCarol.id));
  for (const badDays of ['0', '366', 'abc', '-1']) {
    const r = await req('GET', `/api/sensitive-docs/expiring?days=${badDays}`, { key: bob.api_key });
    check(`expiring days=${badDays} → 400 JSON`, r.status === 400 && typeof r.json?.message === 'string', `${r.status} ${r.text}`);
  }

  // 2.8 篡改落库密文 → reveal 认证失败
  console.log('[10] 落库密文篡改/换绑 → 解密失败拒绝返回');
  // 用另一条记录的合法密文替换（AAD 换绑）：把 exp10 的 doc_no_enc 复制到 doc1
  const rowExp10 = getDb().prepare(`SELECT doc_no_enc FROM sensitive_docs WHERE id = ?`).get(exp10.id) as any;
  getDb().prepare(`UPDATE sensitive_docs SET doc_no_enc = ? WHERE id = ?`).run(rowExp10.doc_no_enc, doc1.id);
  const swapped = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key, body: { purpose: '换绑攻击测试' } });
  check('把其他记录的合法密文换绑到本记录 → 500 vault_decrypt_failed 且不返回明文', swapped.status === 500 && swapped.json?.error === 'vault_decrypt_failed' && !swapped.text.includes('PN-十天后到期') && !swapped.text.includes('12345'), `${swapped.status} ${swapped.text}`);
  // 篡改 tag
  const cur = getDb().prepare(`SELECT * FROM sensitive_docs WHERE id = ?`).get(doc1.id) as any;
  const noteParts = String(cur.note_enc).split('.');
  const tag0 = noteParts[3] ?? '';
  noteParts[3] = tag0.slice(0, -1) + (tag0.endsWith('A') ? 'B' : 'A');
  getDb().prepare(`UPDATE sensitive_docs SET note_enc = ? WHERE id = ?`).run(noteParts.join('.'), doc1.id);
  const tampered = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key, body: { purpose: '篡改测试' } });
  check('tag 篡改 → 500 vault_decrypt_failed 且不返回明文', tampered.status === 500 && tampered.json?.error === 'vault_decrypt_failed' && !tampered.text.includes('NEWSECRET'), `${tampered.status} ${tampered.text}`);
  const auditAfterFail = (getDb().prepare(`SELECT COUNT(*) AS c FROM sensitive_doc_access_audits WHERE doc_id = ?`).get(doc1.id) as any).c;
  check('解密失败不写入成功审计（仍为 3 条）', auditAfterFail === 3, String(auditAfterFail));
  // 换错密钥
  getDb().prepare(`UPDATE sensitive_docs SET doc_no_enc = ?, note_enc = ? WHERE id = ?`).run(row1.doc_no_enc, cur.note_enc, doc1.id);
  const realKey = process.env.LIFEOS_VAULT_KEY;
  process.env.LIFEOS_VAULT_KEY = KEY2;
  process.env.LIFEOS_VAULT_KEY_ID = 'k1';
  const wrongKey = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key, body: { purpose: '错误密钥测试' } });
  check('服务端配置错误密钥 → 500 vault_decrypt_failed 且不返回明文', wrongKey.status === 500 && wrongKey.json?.error === 'vault_decrypt_failed' && !wrongKey.text.includes(PLAIN_ID), `${wrongKey.status} ${wrongKey.text}`);
  process.env.LIFEOS_VAULT_KEY = realKey;
  process.env.LIFEOS_VAULT_KEY_ID = 'k1';
  // 恢复 note_enc 被截断的修改：重新 PUT 一次 note，确保后续删除测试
  await req('PUT', `/api/sensitive-docs/${doc1.id}`, { key: bob.api_key, body: { doc_no: PLAIN_ID, note: '恢复后的备注' } });
  const restored = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key, body: { purpose: '恢复校验' } });
  check('恢复正确密文后可正常 reveal', restored.status === 200 && restored.json.reveal.doc_no === PLAIN_ID && restored.json.reveal.note === '恢复后的备注', restored.text);

  // 2.9 软删 + 抹除密文
  console.log('[11] 软删 / 密文抹除 / 审计保留');
  const del = await req('DELETE', `/api/sensitive-docs/${doc1.id}`, { key: bob.api_key });
  check('本人 DELETE → 200 deleted=true', del.status === 200 && del.json.deleted === true, del.text);
  const rowDel = getDb().prepare(`SELECT * FROM sensitive_docs WHERE id = ?`).get(doc1.id) as any;
  check('软删后行仍在、deleted_at 非空、密文与脱敏串已抹除', !!rowDel && rowDel.deleted_at !== null && rowDel.doc_no_enc === null && rowDel.policy_no_enc === null && rowDel.note_enc === null && rowDel.doc_no_masked === '' && rowDel.has_doc_no === 0);
  const getDel = await req('GET', `/api/sensitive-docs/${doc1.id}`, { key: bob.api_key });
  check('软删后 GET 详情 → 404', getDel.status === 404);
  const revealDel = await req('POST', `/api/sensitive-docs/${doc1.id}/reveal`, { key: bob.api_key, body: { purpose: '删除后' } });
  check('软删后 reveal → 404', revealDel.status === 404);
  const delAgain = await req('DELETE', `/api/sensitive-docs/${doc1.id}`, { key: bob.api_key });
  check('重复 DELETE → 404', delAgain.status === 404);
  const auditDel = await req('GET', `/api/sensitive-docs/${doc1.id}/audit`, { key: bob.api_key });
  check('软删后审计仍可查（保留 4 条 reveal，含恢复校验）', auditDel.status === 200 && auditDel.json.items.length === 4 && !auditDel.text.includes(PLAIN_ID), auditDel.text);
  const listAfterDel = await req('GET', '/api/sensitive-docs', { key: bob.api_key });
  check('软删后列表不再出现', listAfterDel.status === 200 && !listAfterDel.json.items.some((i: any) => i.id === doc1.id));
  const getMissing = await req('GET', '/api/sensitive-docs/sd_000000000000000000', { key: bob.api_key });
  check('不存在 id → 404 JSON', getMissing.status === 404 && typeof getMissing.json?.message === 'string');
  const malformedId = await req('GET', '/api/sensitive-docs/..%2F..%2Fetc', { key: bob.api_key });
  check('非法 id → 404 JSON', malformedId.status === 404 && typeof malformedId.json?.message === 'string');

  // 通用数据导出不应带出敏感表密文/明文（sensitive_docs 不注册进 RESOURCES）
  const ex = await req('GET', '/api/resource/sensitive_docs', { key: bob.api_key });
  check('敏感表未注册为通用资源（/api/resource/sensitive_docs 不可读）', ex.status === 404 || ex.status === 403, `${ex.status} ${ex.text.slice(0, 120)}`);

  console.log(`\nRESULT: ${passed} passed, ${failed} failed${failed ? ` — FAILED: ${failures.join(' | ')}` : ''}`);
  if (failed > 0) process.exitCode = 1;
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
