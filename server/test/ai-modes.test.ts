/**
 * §10.3 模式 / 三档约束 / 上下文档位纯函数测试。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  CONSTRAINT_POLICY_TABLE,
  CONTEXT_TIERS,
  buildConstraintBlock,
  computeContextUsage,
  describeModeCapabilities,
  normalizeConstraintLevel,
  normalizeContextTier,
  normalizeMode,
  resolveAutoMode,
  resolveConstraintLevel,
  resolveContextTier,
  resolveModePolicy,
  type AiMode,
} from '../src/lib/ai-modes.js';
import { runAssistantTurn, type AssistantTurnDeps, type AssistantTurnInput } from '../src/lib/citations.js';

const caps = { web_search: true, personal_data: true };

test('模式别名归一：fast→quick、deep→research、1m→max；旧 direct/agent/web 保留', () => {
  assert.equal(normalizeMode('auto'), 'auto');
  assert.equal(normalizeMode('quick'), 'quick');
  assert.equal(normalizeMode('fast'), 'quick');
  assert.equal(normalizeMode('deep'), 'research');
  assert.equal(normalizeMode('pure_model'), 'pure');
  assert.equal(normalizeMode('direct'), 'direct');
  assert.equal(normalizeMode('agent'), 'agent');
  assert.equal(normalizeMode('web'), 'web');
  assert.equal(normalizeMode('unknown'), null);
  assert.equal(normalizeConstraintLevel('strict'), 'strict');
  assert.equal(normalizeConstraintLevel('bad'), null);
  assert.equal(normalizeContextTier('1m'), 'max');
  assert.equal(normalizeContextTier('short'), 'short');
  assert.equal(normalizeContextTier('giant'), null);
});

test('auto 确定性启发式：动作/生活数据→agent；实时信息→research；简单问答→quick', () => {
  assert.equal(resolveAutoMode('帮我记一笔午饭 28 元'), 'agent');
  assert.equal(resolveAutoMode('这个月花了多少'), 'agent');
  assert.equal(resolveAutoMode('今天成都会下雨吗'), 'research');
  assert.equal(resolveAutoMode('最新的 AI 新闻有哪些'), 'research');
  assert.equal(resolveAutoMode('1+1 等于几'), 'quick');
  assert.equal(resolveAutoMode('帮我写一句生日祝福'), 'quick');
  assert.equal(resolveAutoMode('随便聊聊', { actionIntent: true }), 'agent');
  assert.equal(resolveAutoMode('随便聊聊', { currentInfo: true }), 'research');
});

test('模式策略表：缺省 legacy 保持旧行为；pure/direct 关闭工具/联网/个人数据并强制 strict', () => {
  const legacy = resolveModePolicy(undefined, '今天有什么新闻', { memberCaps: caps });
  assert.equal(legacy.resolved, 'legacy');
  assert.equal(legacy.webSearch, true);
  assert.equal(legacy.personalData, true);
  assert.equal(legacy.tools, 'all');
  assert.equal(legacy.v18, 'intent');
  assert.equal(legacy.constraintForced, null);

  for (const m of ['direct', 'pure'] as AiMode[]) {
    const p = resolveModePolicy(m, '帮我查账单', { memberCaps: caps, webSearchRequested: true, personalDataRequested: true });
    assert.equal(p.resolved, 'pure');
    assert.equal(p.pure, true);
    assert.equal(p.webSearch, false, '即使请求联网也不搜索');
    assert.equal(p.personalData, false, '即使请求个人数据也不注入');
    assert.equal(p.tools, 'off');
    assert.equal(p.v18, 'off');
    assert.equal(p.constraintForced, 'strict');
    assert.equal(p.llmInputDisclosure, true);
  }

  const quick = resolveModePolicy('quick', '你好', { memberCaps: caps });
  assert.equal(quick.resolved, 'quick');
  assert.equal(quick.tools, 'off');
  assert.equal(quick.webSearch, false, 'quick 默认不联网');
  assert.equal(quick.personalData, false, 'quick 默认不注入个人数据');
  const quickExplicit = resolveModePolicy('quick', '你好', { memberCaps: caps, webSearchRequested: true, personalDataRequested: true });
  assert.equal(quickExplicit.webSearch, true);
  assert.equal(quickExplicit.personalData, true);

  const agent = resolveModePolicy('agent', '帮我查账单', { memberCaps: caps });
  assert.equal(agent.resolved, 'agent');
  assert.equal(agent.tools, 'all');
  assert.equal(agent.v18, 'always');
  assert.equal(agent.webSearch, true);

  const web = resolveModePolicy('web', '今天有什么新闻', { memberCaps: { web_search: false, personal_data: false } });
  assert.equal(web.resolved, 'web');
  assert.equal(web.webSearch, true, 'web 强制联网');
  assert.equal(web.tools, 'all');

  const research = resolveModePolicy('research', '研究一个话题', { memberCaps: caps });
  assert.equal(research.resolved, 'research');
  assert.equal(research.research, true);
  assert.equal(research.webSearch, true, 'research 强制联网');
  assert.equal(research.tools, 'off');

  const autoAgent = resolveModePolicy('auto', '帮我记一笔午饭 28 元', { memberCaps: caps });
  assert.equal(autoAgent.requested, 'auto');
  assert.equal(autoAgent.resolved, 'agent');
  const autoResearch = resolveModePolicy('auto', '今天有什么新闻', { memberCaps: caps });
  assert.equal(autoResearch.resolved, 'research');
  const autoQuick = resolveModePolicy('auto', '你好', { memberCaps: caps });
  assert.equal(autoQuick.resolved, 'quick');
  assert.equal(autoQuick.webSearch, false, 'auto→quick 不因成员默认开启联网而联网');
});

test('三档约束：默认 standard；pure/direct 强制 strict；规则表与提示块齐全', () => {
  assert.deepEqual(resolveConstraintLevel(undefined, 'legacy'), { level: 'standard', forced: false });
  assert.deepEqual(resolveConstraintLevel('loose', 'agent'), { level: 'loose', forced: false });
  assert.deepEqual(resolveConstraintLevel('strict', 'agent'), { level: 'strict', forced: false });
  assert.deepEqual(resolveConstraintLevel('loose', 'pure'), { level: 'strict', forced: true });
  assert.deepEqual(resolveConstraintLevel(null, 'pure'), { level: 'strict', forced: true });
  assert.equal(buildConstraintBlock('standard'), null, 'standard 不追加块（保持旧提示词）');
  assert.ok(buildConstraintBlock('strict')?.includes('严格'));
  assert.ok(buildConstraintBlock('loose')?.includes('宽松'));
  assert.deepEqual(CONSTRAINT_POLICY_TABLE.map((r) => r.level), ['loose', 'standard', 'strict']);
  for (const row of CONSTRAINT_POLICY_TABLE) {
    assert.ok(row.expression && row.citation && row.tools, `${row.level} 三列表述完整`);
  }
  const capsDesc = describeModeCapabilities(128000);
  assert.equal(capsDesc.modes.length, 7);
  assert.equal(capsDesc.context_tiers.length, 4);
  assert.ok(capsDesc.llm_input_disclosure.includes('远端'));
});

test('上下文档位：1m 别名、超出模型上限拒绝并给出建议、能力内裁剪标 clamped', () => {
  assert.equal(CONTEXT_TIERS.max.requiredContext, 128000);
  const unsupported = resolveContextTier('max', 32000, { maxMessages: 16, charBudget: 5000 });
  assert.equal(unsupported.ok, false);
  if (!unsupported.ok) {
    assert.equal(unsupported.code, 'context_tier_unsupported');
    assert.equal(unsupported.max_context, 32000);
    assert.equal(unsupported.required_context, 128000);
    assert.ok(unsupported.message.includes('32000') && unsupported.message.includes('128000'));
    assert.ok(unsupported.suggestion.includes('分段摘要'));
  }
  const longUnsupported = resolveContextTier('long', 16000);
  assert.equal(longUnsupported.ok, false);

  const shortOk = resolveContextTier('short', 128000);
  assert.equal(shortOk.ok, true);
  if (shortOk.ok) {
    assert.equal(shortOk.maxMessages, 8);
    assert.equal(shortOk.charBudget, 2000);
    assert.equal(shortOk.clamped, false);
  }

  const longClamped = resolveContextTier('long', 128000, { maxMessages: 16, charBudget: 5000 });
  assert.equal(longClamped.ok, true);
  if (longClamped.ok) {
    assert.equal(longClamped.clamped, true, '模型派生预算更小时裁剪并标明');
    assert.equal(longClamped.maxMessages, 16);
    assert.equal(longClamped.charBudget, 5000);
  }
  const maxOk = resolveContextTier('max', 200000);
  assert.equal(maxOk.ok, true);
});

test('computeContextUsage：用量/裁剪/保留轮数元数据；无定价时 estimated_cost=null', () => {
  const usage = computeContextUsage({
    tier: 'long',
    maxContext: 128000,
    charBudget: 15000,
    maxMessages: 32,
    messages: [
      { role: 'system', content: 'x'.repeat(1000) },
      { role: 'user', content: '你好' },
      { role: 'assistant', content: '在的' },
      { role: 'user', content: '继续' },
    ],
    historyMessagesKept: 3,
    historyMessagesAvailable: 20,
    truncated: true,
    pricing: null,
    outputTokensEstimate: 50,
  });
  assert.equal(usage.tier, 'long');
  assert.equal(usage.truncated, true);
  assert.equal(usage.history_messages_kept, 3);
  assert.equal(usage.history_messages_available, 20);
  assert.equal(usage.history_rounds_kept, 1);
  assert.equal(usage.available_tokens, 128000);
  assert.ok(usage.used_tokens > 0);
  assert.equal(usage.estimated_cost, null);

  const priced = computeContextUsage({
    tier: 'default',
    maxContext: 100000,
    charBudget: 5000,
    maxMessages: 16,
    messages: [{ role: 'user', content: 'x'.repeat(1000) }],
    historyMessagesKept: 0,
    historyMessagesAvailable: 0,
    truncated: false,
    pricing: { input_per_1m: 2, output_per_1m: 8, currency: 'USD' },
    outputTokensEstimate: 1000,
  });
  assert.ok(priced.estimated_cost && priced.estimated_cost.total > 0);
  assert.equal(priced.estimated_cost?.currency, 'USD');
});

test('runAssistantTurn：strict 档未要求写操作时不暴露写操作工具；direct 关闭工具/联网/个人数据并披露', async () => {
  const captured: Array<{ tools?: unknown[] }> = [];
  const deps: AssistantTurnDeps = {
    search: async () => [],
    complete: async (_messages, opts) => {
      captured.push({ tools: opts.tools });
      return { content: '好的', usage: null };
    },
    stream: async function* () {
      yield { delta: '好的' };
    },
  };
  const baseInput = (over: Partial<AssistantTurnInput> = {}): AssistantTurnInput => ({
    message: '你好',
    history: [],
    webSearch: false,
    usePersonalData: false,
    nowMs: Date.parse('2026-12-21T00:00:00Z'),
    stream: false,
    ...over,
  });
  const strictNoAction = await runAssistantTurn(baseInput({ enableTools: true, enableV18Tools: true, constraintLevel: 'strict' }), deps);
  assert.equal(strictNoAction.constraintLevel, 'strict');
  assert.deepEqual(strictNoAction.toolsUsed, []);
  assert.equal(captured[captured.length - 1]!.tools, undefined, 'strict 且未要求写操作 → 无写操作工具');
  assert.ok((strictNoAction.messages[0]!.content as string).includes('本轮约束档位：严格'));

  const standard = await runAssistantTurn(baseInput({ enableTools: true }), deps);
  assert.equal(standard.constraintLevel, 'standard');
  assert.ok(Array.isArray(captured[captured.length - 1]!.tools), 'standard 保留旧工具行为');

  const strictAction = await runAssistantTurn(baseInput({ message: '帮我记一笔午饭 28 元', enableTools: true, constraintLevel: 'strict' }), deps);
  assert.ok(Array.isArray(captured[captured.length - 1]!.tools), 'strict + 明确写操作意图仍可提案');
  assert.ok(strictAction.content.length > 0);
});
