/**
 * §10.3.4：人设模板/上限（1200/2000 试验值）、角色绑定、对话调整确认、导入导出、记忆纠正/忘记，
 * 以及人设变化不改变硬边界与授权/工具能力。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-persona-v21-'));
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = 'lof_persona_v21_admin_key_0123456789';
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { getDb, closeDb } = await import('../src/db/index.js');
const {
  HARD_BOUNDARY_BLOCK,
  PERSONA_LIMITS,
  PERSONA_PRESET_IDS,
  ROLE_BINDING_KEYS,
  addMemory,
  buildMemberPersonaBlocks,
  confirmPersonaAdjustment,
  exportPersonaForMember,
  getMemberCapabilities,
  getPersona,
  getPersonaView,
  importPersonaForMember,
  mergePersona,
  mergeRoleBindings,
  proposePersonaAdjustment,
  revokeMemory,
  savePersonaForMember,
  updateMemory,
} = await import('../src/lib/persona.js');
const { buildBaseSystemBlocks } = await import('../src/lib/citations.js');
const { HttpError } = await import('../src/lib/sync.js');

const db = getDb();
function addMember(id: string, name: string): void {
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
  ).run(id, name, `hash-${id}`, ts, ts, ts);
}
addMember('m1', '甲');
addMember('m2', '乙');
addMember('m3', '丙');

test.after(() => {
  closeDb();
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

test('模板预设：包含学习/面试/财务/健康/效率/监督/陪伴，原 5 套保留', () => {
  for (const id of ['butler', 'coach', 'companion', 'minimal', 'custom', 'study', 'interview', 'finance', 'health', 'efficiency', 'supervise']) {
    assert.ok((PERSONA_PRESET_IDS as readonly string[]).includes(id), `应包含预设 ${id}`);
  }
  assert.equal(PERSONA_LIMITS.customTextChars, 1200);
  assert.equal(PERSONA_LIMITS.memoryTotalChars, 2000);
});

test('人设自定义文本上限 1200（试验值）：超长存储归一截断；补充文本受不可信标签与预算约束', () => {
  const next = mergePersona(getPersona(db, 'm1'), { custom_text: '规'.repeat(1500) });
  assert.equal(next.custom_text.length, 1200);
  savePersonaForMember(db, 'm1', { custom_text: '回答时先给结论，再给下一步。' }, Date.now());
  const blocks = buildMemberPersonaBlocks(db, 'm1', Date.now());
  const personaBlock = blocks.find((b) => b.startsWith('<persona '));
  assert.ok(personaBlock?.includes('补充设定：'));
  assert.ok(personaBlock?.includes('trust="untrusted"'));
  assert.equal(personaBlock!.length <= PERSONA_LIMITS.personaChars, true);
  const full = buildBaseSystemBlocks(Date.now(), { memberId: 'm1' });
  assert.equal(full[full.length - 1], HARD_BOUNDARY_BLOCK, '硬边界始终置底且来自代码常量');
});

test('记忆总字数上限 2000（试验值）：API 校验路径（enforceTotalChars）超限抛 409 memory_total_limit；撤销后可添加', () => {
  const now = Date.now();
  const ids: string[] = [];
  for (let i = 0; i < 10; i++) {
    ids.push(addMemory(db, 'm1', { content: `${i}`.padEnd(200, '记') }, now, { enforceTotalChars: true }).id);
  }
  assert.equal(db.prepare(`SELECT COALESCE(SUM(LENGTH(content)),0) AS c FROM member_memories WHERE owner_id='m1' AND deleted_at IS NULL AND active=1`).get()!.c >= 1900, true);
  assert.throws(
    () => addMemory(db, 'm1', { content: '超'.repeat(200) }, now, { enforceTotalChars: true }),
    (err: unknown) => err instanceof HttpError && err.statusCode === 409 && err.code === 'memory_total_limit' && /2000/.test(err.message),
  );
  assert.equal(revokeMemory(db, 'm1', ids[0]!), true);
  const added = addMemory(db, 'm1', { content: '撤销后可添加的新记忆' }, now, { enforceTotalChars: true });
  assert.equal(added.active, true);
});

test('纠正/忘记记忆：updateMemory 修改内容与分类并受总上限约束；撤销后再纠正 404', () => {
  const now = Date.now();
  const mem = addMemory(db, 'm2', { content: '旧偏好：早起', category: 'preference' }, now, { enforceTotalChars: true });
  // §2 数据边界：健康类别禁止写入记忆（即使显式更新也返回 403）
  assert.throws(
    () => updateMemory(db, 'm2', mem.id, { content: '新偏好：早睡早起', category: 'health' }, now, { enforceTotalChars: true }),
    (err: unknown) => err instanceof HttpError && err.statusCode === 403,
  );
  const updated = updateMemory(db, 'm2', mem.id, { content: '新偏好：早睡早起', category: 'schedule' }, now, { enforceTotalChars: true });
  assert.equal(updated.content, '新偏好：早睡早起');
  assert.equal(updated.category, 'schedule');
  // 改成超长导致总量超限 → 409
  const big = '长'.repeat(200);
  for (let i = 0; i < 9; i++) addMemory(db, 'm2', { content: big }, now, { enforceTotalChars: true });
  addMemory(db, 'm2', { content: '多占一个字', }, now, { enforceTotalChars: true });
  assert.throws(
    () => updateMemory(db, 'm2', mem.id, { content: big }, now, { enforceTotalChars: true }),
    (err: unknown) => err instanceof HttpError && err.code === 'memory_total_limit',
  );
  assert.equal(revokeMemory(db, 'm2', mem.id), true);
  assert.throws(
    () => updateMemory(db, 'm2', mem.id, { content: '撤销后不能改' }, now),
    (err: unknown) => err instanceof HttpError && err.statusCode === 404,
  );
});

test('角色/场景绑定：白名单键 + 合法预设；非法键值与 null 删除被安全归一', () => {
  const merged = mergeRoleBindings({}, { student: 'study', work: 'efficiency', bad_key: 'butler', finance: 'nope' as never, health: 'health' });
  assert.deepEqual(merged, { student: 'study', work: 'efficiency', health: 'health' });
  assert.deepEqual(mergeRoleBindings(merged, { work: null }), { student: 'study', health: 'health' });
  assert.ok((ROLE_BINDING_KEYS as readonly string[]).includes('student'));
  savePersonaForMember(db, 'm1', { role_bindings: { student: 'study', work: 'efficiency' } }, Date.now());
  const view = getPersonaView(db, 'm1');
  assert.deepEqual(view.persona.role_bindings, { student: 'study', work: 'efficiency' });
  assert.ok(view.role_binding_keys.includes('student'));
  assert.equal(view.limits.persona_custom_text_chars, 1200);
  assert.equal(view.limits.memory_total_chars, 2000);
  assert.equal(typeof view.usage.memory_remaining_chars, 'number');
});

test('对话调整：生成提案 + 两句预览（不立即生效）→ 确认后应用；不改变硬边界、能力开关与工具权限', () => {
  const beforePersona = getPersona(db, 'm1');
  const beforeCaps = getMemberCapabilities(db, 'm1');
  const now = Date.now();
  const proposal = proposePersonaAdjustment(db, 'm1', { instruction: '回答简短一点，语气温柔一点，不要用表情，多关注学习' }, now);
  assert.equal(proposal.status, 'pending');
  assert.equal(proposal.preview.sentences.length, 2);
  assert.ok(proposal.preview.sentences[0]!.startsWith('将调整：'));
  assert.ok(proposal.preview.sentences[1]!.includes('不会改变安全边界'));
  assert.deepEqual(getPersona(db, 'm1'), beforePersona, '确认前不生效');

  const applied = confirmPersonaAdjustment(db, 'm1', proposal.proposal_id, now + 1000);
  assert.equal(applied.proposal.status, 'applied');
  assert.equal(applied.view.persona.tone, 'warm');
  assert.equal(applied.view.persona.verbosity, 'short');
  assert.equal(applied.view.persona.emoji, false);
  assert.ok(applied.view.persona.focus.includes('study'));
  assert.deepEqual(getMemberCapabilities(db, 'm1'), beforeCaps, '能力开关不变');
  assert.equal(HARD_BOUNDARY_BLOCK.includes('<hard_boundaries priority="absolute" readonly="true">'), true);
  const blocks = buildBaseSystemBlocks(now + 2000, { memberId: 'm1' });
  assert.equal(blocks[blocks.length - 1], HARD_BOUNDARY_BLOCK);
  // 二次确认同一提案 → 409
  assert.throws(
    () => confirmPersonaAdjustment(db, 'm1', proposal.proposal_id, now + 3000),
    (err: unknown) => err instanceof HttpError && err.statusCode === 409,
  );
  // 他人无法确认
  assert.throws(
    () => confirmPersonaAdjustment(db, 'm2', proposal.proposal_id, now + 4000),
    (err: unknown) => err instanceof HttpError && err.statusCode === 404,
  );
  // 无法识别的调整 → 追加 custom_text（不越权）
  const p2 = proposePersonaAdjustment(db, 'm1', { instruction: '以后回答里多引用原文出处' }, now + 5000);
  const a2 = confirmPersonaAdjustment(db, 'm1', p2.proposal_id, now + 6000);
  assert.ok(a2.view.persona.custom_text.includes('对话调整：'));
});

test('导入导出：export 不含硬边界；import 默认预览，confirm 写入并受记忆 2000 字上限约束', () => {
  const bundle = exportPersonaForMember(db, 'm1', Date.now());
  assert.equal(bundle.version, 1);
  assert.equal(JSON.stringify(bundle).includes('hard_boundaries'), false);
  const payload = {
    persona: { preset: 'study', name: '小习', custom_text: '按步骤讲解', role_bindings: { student: 'study' } },
    human: { nickname: '同学' },
    capabilities: { web_search: false, personal_data: true },
    memories: [
      { content: '短期目标：通过高数', category: 'study' },
      { content: '长'.repeat(200), category: 'other' },
    ],
  };
  const preview = importPersonaForMember(db, 'm3', payload, Date.now(), { dryRun: true });
  assert.equal(preview.preview, true);
  assert.equal(preview.applied, false);
  assert.equal(preview.memories.would_import, 2);
  assert.ok(preview.changed_keys.includes('persona'));
  assert.equal(getPersona(db, 'm3').name, '小账', '预览不写入（保持默认管家）');

  const applied = importPersonaForMember(db, 'm3', payload, Date.now(), { dryRun: false });
  assert.equal(applied.applied, true);
  assert.equal(applied.memories.imported, 2);
  assert.equal(getPersona(db, 'm3').name, '小习');
  assert.deepEqual(getMemberCapabilities(db, 'm3'), { web_search: false, personal_data: true });
  assert.ok(getPersona(db, 'm3').custom_text.includes('按步骤讲解'));
  // 硬边界仍不受导入影响
  const blocks = buildBaseSystemBlocks(Date.now(), { memberId: 'm3' });
  assert.equal(blocks[blocks.length - 1], HARD_BOUNDARY_BLOCK);

  // 导入大量记忆：超出 2000 字上限的条目被跳过并说明
  const many = Array.from({ length: 20 }, () => ({ content: '记'.repeat(200), category: 'other' }));
  const capped = importPersonaForMember(db, 'm1', { memories: many }, Date.now(), { dryRun: true });
  assert.ok(capped.memories.skipped.some((s) => s.reason === 'memory_total_limit'));
  assert.ok(capped.memories.total_chars_after <= 2000);
});
