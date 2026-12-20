/**
 * AI 证据链 / 提案规则离线验收脚本（不发真实外网、不读数据库、不需要真实模型 Key）。
 * 运行：cd server && npx tsx scripts/check-ai.mts
 *
 * 覆盖：
 *  1. 无搜索结果 / 搜索异常 → 仍调用模型用自身知识回答（system 注入「未联网核实」说明），不短路、不伪装成无来源；
 *  2. 来源编号 [1]..[n]、发布日期、原文链接注入 system；sources 随结果返回；
 *  3. 搜索 query 只用用户原话（及追问时上一轮用户原话），不含个人账单/健康/家庭数据与助手回答；
 *  4. 「昨天/今天/明天」按本次请求时刻的北京时间核算并覆盖模型错值，跨零点稳定；
 *  5. 知识问句（怎么/如何）剥离 action；非法金额/日期/JSON 被拒并剥离；块外文本不进 action。
 */
import assert from 'node:assert/strict';
import {
  NO_EVIDENCE_INSTRUCTIONS,
  EVIDENCE_INSTRUCTIONS,
  SYSTEM_PROMPT,
  runAssistantTurn,
  finalizeAssistantText,
  stripDanglingAction,
  normalizeSources,
  buildEvidenceBlock,
  sanitizeCitationMarkers,
  buildBaseSystemBlocks,
  isKnowledgeQuestion,
  normalizeMoney,
  beijingDayOffset,
  resolveRelativeDayFromMessage,
  type AssistantTurnInput,
  type AssistantTurnDeps,
} from '../src/lib/citations.js';
import { normalizePublishedAt, type SearchHit } from '../src/lib/web-search.js';
import { buildSearchQuery, resolveContextMode } from '../src/lib/ai-context.js';
import { buildToolSchemas } from '../src/lib/ai-tools.js';
import type { ChatMessage } from '../src/lib/llm.js';

let passed = 0;
const failures: string[] = [];
function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  return Promise.resolve()
    .then(fn)
    .then(() => {
      passed++;
      console.log(`  PASS  ${name}`);
    })
    .catch((err) => {
      failures.push(`${name}: ${err instanceof Error ? err.message : String(err)}`);
      console.error(`  FAIL  ${name}\n        ${err instanceof Error ? err.message : String(err)}`);
    });
}

// 北京时间 2026-12-20 00:30（UTC 仍是 2026-12-19 16:30）——专门用来抓「按 UTC 算日期」的错
const NOW = Date.parse('2026-12-20T00:30:00+08:00');
const TODAY = '2026-12-20';
const YESTERDAY = '2026-12-19';

// 个人私有上下文（只允许进 system，不允许进搜索词）
const SECRET_CONTEXT = [
  '[成员：爸爸]',
  '【最近账单】餐饮支出 1234.56 元；医疗体检 987 元（协和医院，私密）；孩子班主任电话 13800000000',
  '【家庭】二宝疫苗 2026-12-25 复查',
  '【健康】血压 145/95',
].join('\n');
const SECRET_TOKENS = ['1234.56', '体检', '987', '13800000000', '疫苗', '血压', '协和'];

const SAMPLE_HITS: SearchHit[] = [
  {
    title: '国产大模型发布新版本',
    snippet: '12月19日，某公司发布新一代模型，推理速度提升。',
    url: 'https://news.example.com/a/1?utm=1',
    source: '示例科技',
    published_at: 'Sat, 19 Dec 2026 08:00:00 GMT',
  },
  {
    title: '量子计算新进展解读',
    snippet: '研究团队在纠错码上取得进展。',
    url: 'https://www.science.example.org/quantum',
    source: '示例科学',
    published_at: null,
  },
  // 重复链接 / 重复标题 / 非法协议 → 应被过滤
  {
    title: '国产大模型发布新版本（转载）',
    snippet: '重复',
    url: 'https://news.example.com/a/1?utm=1#frag',
    source: '转载',
  },
  { title: '危险链接', snippet: 'x', url: 'javascript:alert(1)', source: 'bad' },
];

function systemOf(messages: ChatMessage[]): string {
  const first = messages[0];
  if (!first || first.role !== 'system' || typeof first.content !== 'string') return '';
  return first.content;
}

function lastUserOf(messages: ChatMessage[]): string {
  const last = messages[messages.length - 1];
  if (!last || last.role !== 'user' || typeof last.content !== 'string') return '';
  return last.content;
}

function makeDeps(overrides: Partial<AssistantTurnDeps> = {}): AssistantTurnDeps {
  return {
    search: async () => [],
    complete: async () => ({ content: '（mock）', usage: null }),
    stream: async function* () {
      yield { delta: '（mock流式）' };
    },
    ...overrides,
  };
}

const baseInput = (over: Partial<AssistantTurnInput> = {}): AssistantTurnInput => ({
  message: '今天科技圈有什么大新闻',
  history: [],
  webSearch: true,
  usePersonalData: false,
  personalContext: null,
  contextMode: 'auto',
  nowMs: NOW,
  stream: false,
  ...over,
});

async function main() {
  console.log('== 1. 通用大模型对话：搜索只是增强，无结果/异常仍调用模型 ==');
  await check('搜索无结果（非流式）：仍调用模型并返回其回答；sources=[]、noEvidence=true、system 注入未联网核实说明且无旧禁令', async () => {
    let modelCalls = 0;
    let captured: ChatMessage[] = [];
    const res = await runAssistantTurn(
      baseInput(),
      makeDeps({
        search: async () => [],
        complete: async (messages) => {
          modelCalls++;
          captured = messages;
          return {
            content: '以下基于我已有知识，建议核实（本轮未联网核实）：量子计算利用量子比特并行处理信息。',
            usage: { total_tokens: 10, prompt_tokens: 5, completion_tokens: 5 },
          };
        },
      }),
    );
    assert.equal(modelCalls, 1, '搜索无结果时必须仍调用上游大模型');
    assert.ok(res.content.includes('量子计算利用量子比特'), '应返回模型自己的回答');
    assert.ok(res.content.includes('建议核实'), '回答保留模型的未联网核实提示');
    assert.deepEqual(res.sources, []);
    assert.deepEqual(res.actions, []);
    assert.equal(res.noEvidence, true);
    assert.equal(res.messages, captured, '真实发送给模型的 messages 应随结果返回');
    assert.ok(res.messages.length >= 2);
    assert.deepEqual(res.usage, { total: 10, prompt: 5, completion: 5 }, '照常记录模型用量');
    assert.equal(res.searchQuery, '今天科技圈有什么大新闻', '搜索词只能是用户原话');
    const sys = systemOf(captured);
    assert.ok(sys.includes(NO_EVIDENCE_INSTRUCTIONS), 'system 应包含「本轮无可用实时结果」说明');
    assert.ok(sys.includes('本轮未联网核实') && sys.includes('已有的知识'), '要求模型用自身知识回答并注明未联网核实');
    assert.ok(!sys.includes('唯一可引用') && !sys.includes('不得用未出现在结果中的信息') && !sys.includes('必须写「没有查到相关来源」'), '旧搜索闸门禁令不得再出现');
    assert.ok(!sys.includes('[1] 国产大模型发布新版本') && !sys.includes(EVIDENCE_INSTRUCTIONS), '无来源时不得注入证据块或引用规则');
    assert.ok(sys.includes('[当前日期锚点]') && sys.includes(TODAY), '日期锚点仍注入');
  });
  await check('搜索无结果（流式）：仍调用模型流，delta 为模型真实增量，不再推固定模板', async () => {
    let modelCalls = 0;
    const deltas: string[] = [];
    const res = await runAssistantTurn(
      baseInput({ stream: true }),
      makeDeps({
        search: async () => [],
        stream: async function* () {
          modelCalls++;
          yield { delta: '以下基于我已有知识' };
          yield { delta: '（本轮未联网核实）：这是一段模型回答。' };
        },
        onDelta: (d) => deltas.push(d),
      }),
    );
    assert.equal(modelCalls, 1, '流式无结果也必须调用模型流');
    assert.equal(deltas.join(''), '以下基于我已有知识（本轮未联网核实）：这是一段模型回答。');
    assert.equal(res.content, deltas.join(''));
    assert.ok(!res.content.includes('没有查到相关来源'));
    assert.deepEqual(res.sources, []);
    assert.equal(res.noEvidence, true);
    assert.equal(res.streamed, true);
    assert.ok(res.messages.some((m) => m.role === 'system' && String(m.content).includes('本轮未联网核实')));
  });
  await check('搜索抛错吞掉并继续调用模型；联网关闭时不搜索、直接走模型且 system 无联网说明', async () => {
    let modelCalls = 0;
    let capturedThrown: ChatMessage[] = [];
    const thrown = await runAssistantTurn(
      baseInput(),
      makeDeps({
        search: async () => {
          throw new Error('network down');
        },
        complete: async (messages) => {
          modelCalls++;
          capturedThrown = messages;
          return { content: '以下基于我已有知识（本轮未联网核实）：成都是四川省会。', usage: { total_tokens: 12, prompt_tokens: 8, completion_tokens: 4 } };
        },
      }),
    );
    assert.equal(modelCalls, 1, '搜索异常也必须调用模型');
    assert.equal(thrown.content, '以下基于我已有知识（本轮未联网核实）：成都是四川省会。');
    assert.equal(thrown.noEvidence, true, '搜索失败时 noEvidence 仅表示未取得实时来源');
    assert.deepEqual(thrown.sources, []);
    assert.ok(systemOf(capturedThrown).includes(NO_EVIDENCE_INSTRUCTIONS));
    assert.ok(!systemOf(capturedThrown).includes(EVIDENCE_INSTRUCTIONS));

    let noSearchCaptured: ChatMessage[] = [];
    const noSearch = await runAssistantTurn(
      baseInput({ webSearch: false }),
      makeDeps({
        search: async () => {
          throw new Error('search must not be called when web_search=false');
        },
        complete: async (messages) => {
          modelCalls++;
          noSearchCaptured = messages;
          return { content: '在首页点加号即可记一笔。', usage: { total_tokens: 30, prompt_tokens: 20, completion_tokens: 10 } };
        },
      }),
    );
    assert.equal(modelCalls, 2);
    assert.equal(noSearch.content, '在首页点加号即可记一笔。');
    assert.deepEqual(noSearch.sources, []);
    assert.equal(noSearch.noEvidence, false);
    assert.deepEqual(noSearch.usage, { total: 30, prompt: 20, completion: 10 });
    const sysNoSearch = systemOf(noSearchCaptured);
    assert.ok(!sysNoSearch.includes(NO_EVIDENCE_INSTRUCTIONS) && !sysNoSearch.includes(EVIDENCE_INSTRUCTIONS), '未联网时不注入任何搜索说明/引用规则，直接用自身知识回答');
  });

  console.log('== 2. 来源编号注入 & sources 返回 ==');
  await check('系统提示含 [1]..[n] 标题/来源/日期/链接/摘要与引用规则', async () => {
    let captured: ChatMessage[] = [];
    let capturedLimit = 0;
    const res = await runAssistantTurn(
      baseInput(),
      makeDeps({
        search: async (_q, limit) => {
          capturedLimit = limit;
          return SAMPLE_HITS;
        },
        complete: async (messages) => {
          captured = messages;
          return {
            content: '某公司发布了新一代模型，推理速度提升[1]。研究团队在纠错码上取得进展[2]。',
            usage: { total_tokens: 100, prompt_tokens: 70, completion_tokens: 30 },
          };
        },
      }),
    );
    assert.equal(capturedLimit, 6);
    const sys = systemOf(captured);
    assert.ok(sys.includes('[1] 国产大模型发布新版本'), '结果 1 编号注入');
    assert.ok(sys.includes('来源：示例科技（news.example.com）'), '来源与域名注入');
    assert.ok(sys.includes('发布日期：2026-12-19T08:00:00.000Z'), '日期类结果必须带 published_at');
    assert.ok(sys.includes('原文链接：https://news.example.com/a/1?utm=1'), '原文链接注入');
    assert.ok(sys.includes('摘要：12月19日，某公司发布新一代模型'), '摘要段落注入');
    assert.ok(sys.includes('[2] 量子计算新进展解读'));
    assert.ok(sys.includes('发布日期：未标注'), '无日期时标注未标注而不是编造');
    assert.ok(sys.includes('原文链接：https://www.science.example.org/quantum'));
    assert.ok(!sys.includes('javascript:alert'), '非法 URL 不得进入证据');
    assert.ok(sys.includes('不是唯一依据'), '新规则：实时结果只是优先参考，不是唯一依据');
    assert.ok(sys.includes('已有知识') && sys.includes('建议核实'), '新规则：结果不足时用已有知识继续回答并注明需核实');
    assert.ok(sys.includes('不得引用不存在的编号') || sys.includes('不得编造'), '新规则：不得编造编号/来源');
    assert.ok(!sys.includes('唯一可引用的事实依据') && !sys.includes('不得用未出现在结果中的信息补充事实'), '旧禁令必须移除');
    assert.ok(!sys.includes('必须明确写「没有查到相关来源」'), '旧拒答要求必须移除');
    assert.ok(sys.includes('发布日期'), '系统提示要求写日期');
    const evIdx = sys.indexOf(EVIDENCE_INSTRUCTIONS);
    assert.ok(evIdx >= 0 && evIdx > sys.indexOf('[1] 国产大模型发布新版本'), '引用规则跟在证据块之后');
    assert.ok(sys.includes('[当前日期锚点]') && sys.includes(TODAY), '日期锚点来自本次请求时刻');
    assert.equal(res.messages.length, captured.length);
    assert.equal(lastUserOf(captured), '今天科技圈有什么大新闻');
    // 返回给客户端的 sources：编号连续、字段齐全
    assert.equal(res.sources.length, 2, '重复链接/非法链接应被过滤后编号');
    assert.deepEqual(
      res.sources.map((s) => [s.index, s.title, s.domain]),
      [
        [1, '国产大模型发布新版本', 'news.example.com'],
        [2, '量子计算新进展解读', 'science.example.org'],
      ],
    );
    assert.equal(res.sources[0]!.published_at, '2026-12-19T08:00:00.000Z');
    assert.equal(res.sources[0]!.url, 'https://news.example.com/a/1?utm=1');
    assert.equal(res.sources[0]!.source, '示例科技');
    assert.equal(res.sources[1]!.published_at, null);
    assert.equal(res.noEvidence, false);
    assert.equal(res.rejectedActions.length, 0);
    assert.ok(res.content.includes('[1]') && res.content.includes('[2]'));
  });
  await check('流式：delta 累积后归一 action，onReplace 覆盖并保留 sources', async () => {
    const deltas: string[] = [];
    const replaces: string[] = [];
    const statuses: string[] = [];
    const raw =
      '据[1]报道，某公司发布了新一代模型。\n\n:::action {"type":"transaction","amount":28,"tx_type":"expense","category":"餐饮","note":"午饭","occurred_at":"2026-12-18"}:::';
    const pieces = [raw.slice(0, 12), raw.slice(12, 40), raw.slice(40)];
    const res = await runAssistantTurn(
      baseInput({ message: '昨天午饭28', stream: true }),
      makeDeps({
        search: async () => SAMPLE_HITS,
        stream: async function* () {
          for (const p of pieces) yield { delta: p };
          yield { usage: { total_tokens: 88, prompt_tokens: 60, completion_tokens: 28 } };
        },
        onDelta: (d) => deltas.push(d),
        onReplace: (c) => replaces.push(c),
        onStatus: (s) => statuses.push(s),
      }),
    );
    assert.equal(deltas.join(''), raw, '流式原文先到达（已先剥离半截 action 草稿）');
    assert.ok(statuses.length >= 2, '应有搜索/整理状态提示');
    assert.equal(replaces.length, 1, '归一后应发一次 replace');
    assert.equal(res.content, replaces[replaces.length - 1]);
    assert.ok(res.content.includes('据[1]报道'), '正文保留引用编号');
    assert.ok(res.content.includes('"occurred_at":"2026-12-19"'), '模型算错的日期被覆盖为北京时间昨天');
    assert.ok(!res.content.includes('2026-12-18'));
    assert.equal(res.actions.length, 1);
    assert.equal(res.actions[0]!.payload.type, 'transaction');
    assert.equal(res.actions[0]!.payload.occurred_at, YESTERDAY);
    assert.equal(res.actions[0]!.generated_at, new Date(NOW).toISOString());
    assert.equal(res.actions[0]!.original_text, '昨天午饭28');
    assert.equal(res.actions[0]!.user_tz, 'Asia/Shanghai');
    assert.deepEqual(res.usage, { total: 88, prompt: 60, completion: 28 });
    assert.equal(res.sources.length, 2, '带 action 的流式回合同样返回 sources');
    assert.deepEqual(res.actions[0]!.payload, {
      type: 'transaction',
      amount: 28,
      tx_type: 'expense',
      category: '餐饮',
      note: '午饭',
      occurred_at: YESTERDAY,
    });
  });

  console.log('== 3. 私有数据不外泄 & 追问改写 ==');
  await check('fresh 新问题：搜索词不含账单/健康/家庭/助手回答；个人数据只在 system', async () => {
    const queries: string[] = [];
    let captured: ChatMessage[] = [];
    const res = await runAssistantTurn(
      baseInput({
        message: '今天科技圈有什么大新闻',
        contextMode: 'fresh',
        usePersonalData: true,
        personalContext: SECRET_CONTEXT,
        history: [
          { role: 'user', content: '我上个月体检花了多少钱' },
          { role: 'assistant', content: '根据你的账单：体检 987 元，在协和医院，孩子班主任电话 13800000000' },
        ],
      }),
      makeDeps({
        search: async (q) => {
          queries.push(q);
          return SAMPLE_HITS;
        },
        complete: async (messages) => {
          captured = messages;
          return { content: '某公司发布了新一代模型[1]。' };
        },
      }),
    );
    assert.deepEqual(queries, ['今天科技圈有什么大新闻'], '搜索 query 只能是用户原始问题');
    for (const q of queries) {
      for (const token of [...SECRET_TOKENS, '账单', '家人', '根据你的账单']) {
        assert.ok(!q.includes(token), `搜索词泄漏了私有内容: ${token}`);
      }
    }
    const sys = systemOf(captured);
    assert.ok(sys.includes('1234.56') && sys.includes('血压 145/95'), '用户开启个人数据时摘要进入 system');
    assert.ok(!sys.includes('13800000000'), '手机号等敏感信息应被脱敏（不应原样进入模型）');
    assert.ok(sys.includes('138****0000'), '脱敏后保留可识别格式');
    assert.equal(lastUserOf(captured), '今天科技圈有什么大新闻');
    assert.equal(res.contextMode, 'fresh');
  });
  await check('关闭个人数据：即便传入 personalContext 也不进入 messages', async () => {
    let captured: ChatMessage[] = [];
    await runAssistantTurn(
      baseInput({ message: '今天科技圈有什么大新闻', usePersonalData: false, personalContext: SECRET_CONTEXT }),
      makeDeps({
        search: async () => SAMPLE_HITS,
        complete: async (messages) => {
          captured = messages;
          return { content: 'ok[1]' };
        },
      }),
    );
    const all = JSON.stringify(captured);
    assert.ok(!all.includes('1234.56') && !all.includes('血压'), '未开启个人数据时不得注入任何个人摘要');
  });
  await check('追问（auto）：搜索词 = 上一轮用户原话 + 本次追问，不含助手回答与个人数据', async () => {
    const queries: string[] = [];
    let captured: ChatMessage[] = [];
    const res = await runAssistantTurn(
      baseInput({
        message: '那它对密码学有什么影响？',
        contextMode: 'auto',
        usePersonalData: true,
        personalContext: SECRET_CONTEXT,
        history: [
          { role: 'user', content: '量子计算最新进展是什么' },
          { role: 'assistant', content: '根据[1]，某团队在纠错码上取得进展，体检 987 元，协和医院 13800000000。' },
        ],
      }),
      makeDeps({
        search: async (q) => {
          queries.push(q);
          return SAMPLE_HITS;
        },
        complete: async (messages) => {
          captured = messages;
          return { content: '某团队在纠错码上取得进展[2]；对密码学的影响需更多来源[1]。' };
        },
      }),
    );
    assert.equal(res.contextMode, 'followup', '短追问含指代词应自动继承');
    assert.equal(queries.length, 1);
    const q = queries[0]!;
    assert.ok(q.includes('量子计算最新进展是什么'), '追问应带上上一轮用户原话');
    assert.ok(q.includes('它对密码学有什么影响'), '追问应包含本次问题（仅剔除开头口水词「那」与句末标点）');
    assert.ok(!q.includes('纠错码上取得进展'), '搜索词不得包含助手回答');
    for (const token of [...SECRET_TOKENS, '账单', '家庭', '协和']) {
      assert.ok(!q.includes(token), `追问搜索词泄漏私有内容: ${token}`);
    }
    assert.equal(lastUserOf(captured), '那它对密码学有什么影响？');
    assert.ok(systemOf(captured).includes('1234.56'), 'system 仍可含用户主动开启的个人摘要');
    // 直接校验纯函数：即使调用方误把个人数据当上一轮，也只取「用户原话」由调用方传入
    const direct = buildSearchQuery('那它对密码学有什么影响？', 'followup', '量子计算最新进展是什么');
    assert.ok(direct.startsWith('量子计算最新进展是什么 '), '追问词以「上一轮用户原话」开头');
    assert.ok(direct.includes('它对密码学有什么影响'), '追问保留本次问题关键词，仅去掉开头「那」和句末标点');
    assert.ok(!direct.startsWith('那') && !direct.includes('？'), '检索词不含口水词与问号');
    assert.equal(resolveContextMode('今天科技圈有什么大新闻', 'auto', true), 'fresh');
  });
  await check('显式 followup 长追问继承上一轮用户原话；显式 fresh 不继承', async () => {
    const q1: string[] = [];
    const hist = [
      { role: 'user' as const, content: '量子计算最新进展是什么' },
      { role: 'assistant' as const, content: '助手回答里的话不应进搜索词' },
    ];
    const follow = await runAssistantTurn(
      baseInput({
        message: '请再详细说明一下它对现有加密算法和金融系统可能带来的长期影响',
        contextMode: 'followup',
        history: hist,
        webSearch: true,
      }),
      makeDeps({
        search: async (q) => {
          q1.push(q);
          return SAMPLE_HITS;
        },
        complete: async () => ({ content: '说明[1]' }),
      }),
    );
    assert.equal(follow.contextMode, 'followup');
    assert.ok(q1[0]!.includes('量子计算最新进展是什么'));
    assert.ok(q1[0]!.includes('金融系统'));
    assert.ok(!q1[0]!.includes('助手回答里的话'));

    const q2: string[] = [];
    const fresh = await runAssistantTurn(
      baseInput({
        message: '请再详细说明一下它对现有加密算法和金融系统可能带来的长期影响',
        contextMode: 'fresh',
        history: hist,
        webSearch: true,
      }),
      makeDeps({
        search: async (q) => {
          q2.push(q);
          return SAMPLE_HITS;
        },
        complete: async () => ({ content: '说明[1]' }),
      }),
    );
    assert.equal(fresh.contextMode, 'fresh');
    assert.equal(q2[0], '请再详细说明一下它对现有加密算法和金融系统可能带来的长期影响');
    assert.ok(!q2[0]!.includes('量子计算'));
  });
  await check('无搜索结果时带个人数据的记账请求仍调模型，action 提案协议照常生效', async () => {
    let called = 0;
    let captured: ChatMessage[] = [];
    const res = await runAssistantTurn(
      baseInput({
        message: '昨天午饭28',
        usePersonalData: true,
        personalContext: SECRET_CONTEXT,
      }),
      makeDeps({
        search: async () => [],
        complete: async (messages) => {
          called++;
          captured = messages;
          return { content: '已记录\n:::action {"type":"transaction","amount":28,"occurred_at":"2026-12-19"}:::' };
        },
      }),
    );
    assert.equal(called, 1, '记账请求不因搜索无结果被短路');
    assert.equal(res.noEvidence, true);
    assert.equal(res.actions.length, 1, '模型输出中的 action 提案应被解析');
    assert.equal(res.actions[0]!.type, 'transaction');
    assert.ok(systemOf(captured).includes(':::action'), '操作提案协议仍在 system 中');
    assert.ok(systemOf(captured).includes(SECRET_CONTEXT.split('\n')[0]!), '个人上下文仍注入 system');
  });

  console.log('== 4. 提案日期/金额规则归一 ==');
  const tx = (over: Record<string, unknown> = {}) =>
    `:::action ${JSON.stringify({
      type: 'transaction',
      amount: 28,
      tx_type: 'expense',
      category: '餐饮',
      note: '午饭',
      occurred_at: '2026-12-18',
      ...over,
    })}:::`;
  const todo = (over: Record<string, unknown> = {}) =>
    `:::action ${JSON.stringify({ type: 'todo', title: '交高数作业', due_date: '2026-01-01', ...over })}:::`;

  await check('「昨天午饭28」按请求时刻北京时间核算并覆盖模型错值，跨零点一致', () => {
    // 同一请求时刻重复调用（包括模拟处理跨过零点后的几秒）结果完全一致
    const a = finalizeAssistantText(`好的，已为你准备记账提案。\n\n${tx({ occurred_at: '2026-12-18' })}`, {
      message: '昨天午饭28',
      nowMs: NOW,
    });
    const b = finalizeAssistantText(`好的，已为你准备记账提案。\n\n${tx({ occurred_at: '2026-12-18' })}`, {
      message: '昨天午饭28',
      nowMs: NOW + 5_000,
    });
    assert.equal(a.content, b.content, '同一请求时刻基准下内容稳定');
    assert.equal(a.actions.length, 1);
    const act = a.actions[0]!;
    assert.equal(act.payload.type, 'transaction');
    assert.equal((act.payload as { occurred_at: string }).occurred_at, YESTERDAY);
    assert.equal((act.payload as { amount: number }).amount, 28);
    assert.notEqual(new Date(NOW).toISOString().slice(0, 10), TODAY, '构造时刻的 UTC 日期（12-19）与北京今天（12-20）不同，能抓出按 UTC 算「昨天/今天」的错误');
    assert.equal(a.visibleText, '好的，已为你准备记账提案。');
    assert.ok(a.content.includes('[CurrentDate]') === false);
    assert.ok(a.content.includes(`:::action ${JSON.stringify(act.payload)}:::`), '归一后的 action 重新内嵌，保持客户端兼容');
    assert.ok(!a.content.includes('2026-12-18'), '模型算错的日期不得留在落库正文中');
    // 隔天重开：已落库的正文是绝对日期，不随「今天」漂移（原样读取）
    assert.ok(a.content.includes('"occurred_at":"2026-12-19"'));
    // 时间推移到第二天后，新请求的「昨天」变为 12-20
    const nextDay = finalizeAssistantText(tx({ occurred_at: '2026-12-19' }), {
      message: '昨天午饭28',
      nowMs: NOW + 24 * 3600_000,
    });
    assert.equal((nextDay.actions[0]!.payload as { occurred_at: string }).occurred_at, '2026-12-20');
  });
  await check('今天/前天/明天/明晚 相对日期 + 默认日期', () => {
    const today = finalizeAssistantText(tx({ amount: 12.5, occurred_at: '2020-01-01' }), { message: '今天买菜 12.5', nowMs: NOW });
    assert.equal((today.actions[0]!.payload as { occurred_at: string }).occurred_at, TODAY);
    assert.equal((today.actions[0]!.payload as { amount: number }).amount, 12.5);
    const before = finalizeAssistantText(tx({ occurred_at: 'bad-date' }), { message: '前天打车 30', nowMs: NOW });
    assert.equal((before.actions[0]!.payload as { occurred_at: string }).occurred_at, '2026-12-18');
    const noDate = finalizeAssistantText(tx({ category: '交通', note: '打车', occurred_at: '' }), {
      message: '打车花了30',
      nowMs: NOW,
    });
    assert.equal((noDate.actions[0]!.payload as { occurred_at: string }).occurred_at, TODAY, '未提日期默认按请求时刻的今天');
    const tomorrow = finalizeAssistantText(todo({ due_date: '2026-01-01' }), { message: '明天交高数作业', nowMs: NOW });
    assert.equal((tomorrow.actions[0]!.payload as { due_date: string | null }).due_date, '2026-12-21');
    const tomorrowNight = finalizeAssistantText(todo({ due_date: null }), { message: '帮我加个待办：明晚交作业', nowMs: NOW });
    assert.equal((tomorrowNight.actions[0]!.payload as { due_date: string | null }).due_date, '2026-12-21');
    const noDue = finalizeAssistantText(todo({ due_date: null }), { message: '帮我加个待办：买牙膏', nowMs: NOW });
    assert.equal((noDue.actions[0]!.payload as { due_date: string | null }).due_date, null);
    assert.equal(beijingDayOffset(NOW, -1), YESTERDAY);
    assert.deepEqual(resolveRelativeDayFromMessage('昨天午饭28', NOW, 'past'), { keyword: '昨天', date: YESTERDAY, deltaDays: -1 });
    assert.equal(resolveRelativeDayFromMessage('昨天午饭28', NOW, 'past')?.date, YESTERDAY);
  });
  await check('金额合法性：必须有限正数并按分四舍五入；非法金额被拒并剥离', () => {
    assert.equal(normalizeMoney(28), 28);
    assert.equal(normalizeMoney('28.6'), 28.6);
    assert.equal(normalizeMoney('28.005'), 28.01);
    assert.equal(normalizeMoney(0.1 + 0.2), 0.3);
    assert.equal(normalizeMoney('0'), null);
    assert.equal(normalizeMoney(-5), null);
    assert.equal(normalizeMoney('abc'), null);
    assert.equal(normalizeMoney(NaN), null);
    assert.equal(normalizeMoney(Infinity), null);
    assert.equal(normalizeMoney(''), null);
    assert.equal(normalizeMoney(null), null);
    for (const bad of [-5, 0, 'abc', null, '', '12abc']) {
      const out = finalizeAssistantText(`好的，先记一笔。\n\n${tx({ amount: bad })}`, { message: '帮我记一笔午饭28元', nowMs: NOW });
      assert.deepEqual(out.actions, [], `非法金额 ${String(bad)} 不得生成 action`);
      assert.ok(out.rejected.length === 1 && out.rejected[0]!.reason === 'invalid_amount', `应记录拒绝原因 invalid_amount: ${String(bad)}`);
      assert.equal(out.content, '好的，先记一笔。', '非法 action 整块剥离，正常正文保留');
      assert.ok(!out.content.includes(':::action'));
    }
    const rounded = finalizeAssistantText(tx({ amount: '28.005' }), { message: '帮我记一笔午饭28元', nowMs: NOW });
    assert.equal((rounded.actions[0]!.payload as { amount: number }).amount, 28.01);
  });
  await check('日期合法性：非法格式/不存在的日期/超出合理范围被拒并剥离', () => {
    const badDates = ['2026-02-30', '2026-13-01', '2025-02-29', '1999-12-31', '2101-01-01', '12-31', '2026/12/31', 'not-a-date', 20261231];
    for (const bad of badDates) {
      const out = finalizeAssistantText(`好的，先记一笔。\n\n${tx({ occurred_at: bad })}`, {
        message: '帮我记一笔午饭28元',
        nowMs: NOW,
      });
      assert.deepEqual(out.actions, [], `非法日期 ${String(bad)} 不得生成 action`);
      assert.equal(out.rejected[0]?.reason, 'invalid_occurred_at', `拒绝原因: ${String(bad)}`);
      assert.equal(out.content, '好的，先记一笔。');
    }
    for (const bad of ['2026-02-30', '12-31', '2026/12/31', 'tomorrow', 20261231]) {
      const out = finalizeAssistantText(todo({ due_date: bad }), { message: '帮我加个待办交作业', nowMs: NOW });
      assert.deepEqual(out.actions, []);
      assert.equal(out.rejected[0]?.reason, 'invalid_due_date');
      assert.ok(!out.content.includes(':::action'));
    }
    const leap = finalizeAssistantText(tx({ occurred_at: '2028-02-29' }), { message: '帮我记一笔午饭28元', nowMs: NOW });
    assert.equal((leap.actions[0]!.payload as { occurred_at: string }).occurred_at, '2028-02-29', '合法闰日应保留');
  });
  await check('块外文本/块内多余文字不进 action；非法 JSON 与半截块被剥离；多提案通过（≤8）', () => {
    const raw = `好的，请核对。\n\n:::action {"type":"transaction","amount":28,"tx_type":"expense","category":"餐饮","note":"午饭","occurred_at":"2026-12-19"}:::\n这段块外文本不应进入 action 字段`;
    const out = finalizeAssistantText(raw, { message: '帮我记一笔午饭28元', nowMs: NOW });
    assert.equal(out.actions.length, 1);
    const payload = out.actions[0]!.payload;
    assert.deepEqual(Object.keys(payload).sort(), ['amount', 'category', 'note', 'occurred_at', 'tx_type', 'type']);
    assert.ok(!JSON.stringify(payload).includes('块外文本'));
    assert.ok(!out.actions[0]!.original_text.includes('块外文本'), 'original_text 只保存用户原句');
    assert.equal(out.actions[0]!.original_text, '帮我记一笔午饭28元');
    assert.ok(out.content.includes('好的，请核对。'), '块外正文保留');
    assert.ok(out.content.includes('这段块外文本不应进入 action 字段'.slice(0, 6)));

    const malformed = finalizeAssistantText('先看看这个。\n\n:::action {not valid json}:::\n结束后再补充一句。', {
      message: '帮我记一笔午饭28元',
      nowMs: NOW,
    });
    assert.deepEqual(malformed.actions, []);
    assert.equal(malformed.rejected[0]?.reason, 'invalid_json');
    assert.ok(!malformed.content.includes(':::action'));
    assert.ok(malformed.content.includes('先看看这个。') && malformed.content.includes('结束后再补充一句。'));

    const where = '好的，先记一个待办再记一笔账。';
    const two = finalizeAssistantText(`${where}\n${todo({ due_date: null })}\n${tx()}`, {
      message: '帮我记两件事：先加一个待办交高数作业，再记一笔午饭 28 元',
      nowMs: NOW,
    });
    assert.equal(two.actions.length, 2, '多提案通过：一条回复可含多个有效 action');
    assert.deepEqual(two.actions.map((a) => a.payload.type), ['todo', 'transaction']);
    assert.ok(!two.rejected.some((r) => r.reason === 'multiple_actions'), '不再以 multiple_actions 拒绝');
    assert.equal((two.content.match(/:::action /g) ?? []).length, 2);
    const firstBad = finalizeAssistantText(`${where}\n${tx({ amount: -1 })}\n${todo({ due_date: null })}`, {
      message: '帮我记两件事：先记一笔午饭，再加一个待办交高数作业',
      nowMs: NOW,
    });
    assert.equal(firstBad.actions.length, 1, '第一个非法时跳过，不保留非法块');
    assert.equal(firstBad.actions[0]!.payload.type, 'todo');
    assert.ok(firstBad.content.includes('"type":"todo"') && !firstBad.content.includes('"amount":-1'));

    const dangling = stripDanglingAction('好的，稍等。\n\n:::action {"type":"transaction","amount":28,"note":"半截');
    assert.ok(!dangling.includes(':::action') && dangling.includes('好的，稍等。'), '流式中断留下的半截 action 草稿应被剥离');
  });

  console.log('== 4b. 多提案 / shopping / 工具调用 / 兼容回退 ==');
  await check('9 个合法提案截断为 8，第 9 个进 rejected(too_many_actions)', () => {
    const blocks = Array.from({ length: 9 }, (_, i) => `:::action {"type":"todo","title":"任务${i + 1}"}:::`).join('\n');
    const out = finalizeAssistantText(`给你整理了 9 件事。\n${blocks}`, { message: '帮我加 9 个待办', nowMs: NOW });
    assert.equal(out.actions.length, 8);
    assert.deepEqual(
      out.actions.map((a) => (a.payload as { title: string }).title),
      ['任务1', '任务2', '任务3', '任务4', '任务5', '任务6', '任务7', '任务8'],
    );
    assert.equal(out.rejected.length, 1);
    assert.equal(out.rejected[0]!.reason, 'too_many_actions');
    assert.ok(out.rejected[0]!.block.includes('任务9'));
    assert.equal((out.content.match(/:::action /g) ?? []).length, 8);
    assert.ok(!out.content.includes('任务9'));
  });
  await check(':::actions 数组块展开多提案并整块从 visible 剥离；非法 JSON/非数组/非对象元素进 rejected', () => {
    const arr = [
      { type: 'todo', title: '买牛奶', due_date: null },
      { type: 'shopping', title: '牛奶', qty: '2箱' },
      { type: 'transaction', amount: 12.5, tx_type: 'expense', category: '餐饮', note: '早饭', occurred_at: '2026-12-20' },
    ];
    const out = finalizeAssistantText(`清单如下：\n:::actions ${JSON.stringify(arr)}:::\n请确认。`, {
      message: '帮我加待办买牛奶并把牛奶加入购物清单，再记一笔早饭 12.5 元',
      nowMs: NOW,
    });
    assert.equal(out.actions.length, 3);
    assert.deepEqual(out.actions.map((a) => a.payload.type), ['todo', 'shopping', 'transaction']);
    assert.ok(!out.content.includes(':::actions') && out.content.includes('清单如下：') && out.content.includes('请确认。'));
    assert.equal((out.content.match(/:::action /g) ?? []).length, 3, '归一后逐个输出 :::action 块');
    const badJson = finalizeAssistantText('好的。\n:::actions [{bad json}]:::', { message: '帮我加待办', nowMs: NOW });
    assert.deepEqual(badJson.actions, []);
    assert.equal(badJson.rejected[0]?.reason, 'invalid_json');
    assert.equal(badJson.content, '好的。');
    const notArray = finalizeAssistantText('好的。\n:::actions {"type":"todo","title":"x"}:::', { message: '帮我加待办', nowMs: NOW });
    assert.deepEqual(notArray.actions, []);
    assert.equal(notArray.rejected[0]?.reason, 'invalid_shape');
    const mixed = finalizeAssistantText(
      `好的。\n:::actions [{"type":"todo","title":"有效待办"}, 123, {"type":"todo","title":""}]:::`,
      { message: '帮我加待办', nowMs: NOW },
    );
    assert.equal(mixed.actions.length, 1);
    assert.deepEqual(mixed.rejected.map((r) => r.reason), ['invalid_shape', 'invalid_title']);
    const singleArray = finalizeAssistantText('好的。\n:::action [{"type":"todo","title":"x"}]:::', { message: '帮我加待办', nowMs: NOW });
    assert.deepEqual(singleArray.actions, []);
    assert.equal(singleArray.rejected[0]?.reason, 'invalid_shape');
    assert.equal(singleArray.content, '好的。');
  });
  await check('shopping 归一化：title trim、qty 文本/数字/null、超长截断、非法形状拒绝', () => {
    const out = finalizeAssistantText(
      [
        '好的。',
        ':::action {"type":"shopping","title":" 牛奶 ","qty":" 2箱 "}:::',
        ':::action {"type":"shopping","title":"鸡蛋","qty":6}:::',
        ':::action {"type":"shopping","title":"面包"}:::',
      ].join('\n'),
      { message: '帮我买牛奶鸡蛋和面包加入购物清单', nowMs: NOW },
    );
    assert.equal(out.actions.length, 3);
    assert.deepEqual(out.actions.map((a) => a.payload), [
      { type: 'shopping', title: '牛奶', qty: '2箱' },
      { type: 'shopping', title: '鸡蛋', qty: '6' },
      { type: 'shopping', title: '面包', qty: null },
    ]);
    assert.ok(out.content.includes('"type":"shopping"'));
    assert.ok(out.content.includes('牛奶') && out.content.includes('面包'));
    const longQty = 'x'.repeat(35);
    const trunc = finalizeAssistantText(`:::action {"type":"shopping","title":"牛奶","qty":"${longQty}"}:::`, {
      message: '把牛奶加入购物清单',
      nowMs: NOW,
    });
    assert.equal((trunc.actions[0]!.payload as { qty: string }).qty.length, 30, 'qty 超长截断到 30');
    const badTitle = finalizeAssistantText(':::action {"type":"shopping","title":"   ","qty":"1"}:::', {
      message: '把牛奶加入购物清单',
      nowMs: NOW,
    });
    assert.deepEqual(badTitle.actions, []);
    assert.equal(badTitle.rejected[0]?.reason, 'invalid_title');
    const badQty = finalizeAssistantText(':::action {"type":"shopping","title":"牛奶","qty":{"n":1}}:::', {
      message: '把牛奶加入购物清单',
      nowMs: NOW,
    });
    assert.deepEqual(badQty.actions, []);
    assert.equal(badQty.rejected[0]?.reason, 'invalid_qty');
    const zeroQty = finalizeAssistantText(':::action {"type":"shopping","title":"牛奶","qty":0}:::', {
      message: '把牛奶加入购物清单',
      nowMs: NOW,
    });
    assert.deepEqual(zeroQty.actions, []);
    assert.equal(zeroQty.rejected[0]?.reason, 'invalid_qty');
  });
  await check('toolCalls → actions：4 种工具映射，未知工具/invalid json 进 rejected，与文本块合并去重', () => {
    const calls = [
      { id: 'c1', name: 'propose_transaction', arguments: JSON.stringify({ amount: 28, tx_type: 'expense', category: '餐饮', note: '午饭', occurred_at: '2026-12-19' }) },
      { id: 'c2', name: 'propose_todo', arguments: JSON.stringify({ title: '交高数作业', due_date: '2026-12-21' }) },
      { id: 'c3', name: 'propose_wishlist', arguments: JSON.stringify({ title: '机械键盘', current_price: 299, target_price: 249 }) },
      { id: 'c4', name: 'propose_shopping_item', arguments: JSON.stringify({ title: '牛奶', qty: '2箱' }) },
      { id: 'c5', name: 'propose_shopping_item', arguments: 'not-json' },
      { id: 'c6', name: 'delete_everything', arguments: '{}' },
      { id: 'c7', name: 'propose_todo', arguments: '[]' },
    ];
    const out = finalizeAssistantText('已为你整理 4 个操作提案，请确认。', {
      message: '记午饭 28 元，加待办交作业，加心愿机械键盘，把牛奶加入购物清单',
      nowMs: NOW,
      toolCalls: calls,
    });
    assert.equal(out.actions.length, 4);
    assert.deepEqual(out.actions.map((a) => a.payload.type), ['transaction', 'todo', 'wishlist', 'shopping']);
    assert.deepEqual(out.rejected.map((r) => r.reason), ['invalid_json', 'unknown_tool', 'invalid_json']);
    assert.ok(out.content.startsWith('已为你整理 4 个操作提案，请确认。'));
    assert.equal((out.content.match(/:::action /g) ?? []).length, 4);
    // 文本块与工具调用重复的同一提案静默去重，只保留一份
    const dedup = finalizeAssistantText(
      '好的，请确认。\n:::action {"type":"todo","title":"买牛奶","due_date":null}:::',
      {
        message: '帮我加待办买牛奶',
        nowMs: NOW,
        toolCalls: [{ name: 'propose_todo', arguments: JSON.stringify({ title: '买牛奶', due_date: null }) }],
      },
    );
    assert.equal(dedup.actions.length, 1);
    assert.equal(dedup.rejected.length, 0);
    // 工具参数里的伪造 type 不能覆盖工具本身对应的动作类型
    const forged = finalizeAssistantText('好的。', {
      message: '把牛奶加入购物清单',
      nowMs: NOW,
      toolCalls: [{ name: 'propose_shopping_item', arguments: JSON.stringify({ type: 'transaction', title: '牛奶', qty: '2箱' }) }],
    });
    assert.equal(forged.actions.length, 1);
    assert.equal(forged.actions[0]!.payload.type, 'shopping');
  });
  await check('allowedActionTypes：非白名单类型（文本块与工具调用）→ rejected(type_not_allowed)；工具 schema 同步过滤', () => {
    const out = finalizeAssistantText(
      [
        '好的，已准备。',
        ':::action {"type":"shopping","title":"牛奶","qty":"2箱"}:::',
        ':::action {"type":"todo","title":"带购物袋"}:::',
      ].join('\n'),
      { message: '今晚想做个番茄炒蛋，帮我安排', nowMs: NOW, allowedActionTypes: ['shopping'] },
    );
    assert.equal(out.actions.length, 1);
    assert.equal(out.actions[0]!.payload.type, 'shopping');
    assert.equal(out.rejected.length, 1);
    assert.equal(out.rejected[0]!.reason, 'type_not_allowed');
    assert.ok(!out.content.includes('带购物袋'));
    const viaTool = finalizeAssistantText('好的。', {
      message: '今晚想做个番茄炒蛋，帮我安排',
      nowMs: NOW,
      allowedActionTypes: ['shopping'],
      toolCalls: [
        { name: 'propose_shopping_item', arguments: JSON.stringify({ title: '鸡蛋', qty: '3个' }) },
        { name: 'propose_todo', arguments: JSON.stringify({ title: '洗菜' }) },
      ],
    });
    assert.equal(viaTool.actions.length, 1);
    assert.equal(viaTool.actions[0]!.payload.type, 'shopping');
    assert.equal(viaTool.rejected[0]?.reason, 'type_not_allowed');
    const schemas = buildToolSchemas(['shopping']);
    assert.deepEqual(schemas.map((s) => s.function.name), ['propose_shopping_item']);
    assert.equal(buildToolSchemas().length, 6, '全量工具：4 个旧工具 + propose_pantry_item / propose_recipe');
    assert.deepEqual(
      buildToolSchemas(['pantry']).map((s) => s.function.name),
      ['propose_pantry_item'],
    );
    assert.equal(buildToolSchemas([]).length, 0);
  });
  await check('runAssistantTurn：enableTools/allowedActionTypes 透传 tools/toolChoice，system 追加 TOOL_MODE 与 extraSystemBlocks，收集 toolCalls', async () => {
    let capturedMsgs: ChatMessage[] = [];
    let capturedOpts: any = null;
    const res = await runAssistantTurn(
      baseInput({
        message: '记一下午饭 20 元和午饭 18 元，再记一下晚饭 30 元',
        webSearch: false,
        enableTools: true,
        allowedActionTypes: ['transaction'],
        extraSystemBlocks: ['【规划场景】只依据提供的数据，不要编造。'],
      }),
      makeDeps({
        complete: async (messages, opts) => {
          capturedMsgs = messages;
          capturedOpts = opts;
          return {
            content: '已为你整理 3 个记账提案，请确认。',
            usage: null,
            toolCalls: [
              { id: 'c1', name: 'propose_transaction', arguments: JSON.stringify({ amount: 20, tx_type: 'expense', category: '餐饮', note: '午饭', occurred_at: TODAY }) },
              { id: 'c2', name: 'propose_transaction', arguments: JSON.stringify({ amount: 18, tx_type: 'expense', category: '餐饮', note: '午饭2', occurred_at: TODAY }) },
              { id: 'c3', name: 'propose_transaction', arguments: JSON.stringify({ amount: 30, tx_type: 'expense', category: '餐饮', note: '晚饭', occurred_at: TODAY }) },
            ],
          };
        },
      }),
    );
    assert.ok(Array.isArray(capturedOpts.tools) && capturedOpts.tools.length === 1, 'allowedActionTypes 过滤工具 schema');
    assert.equal(capturedOpts.tools[0].function.name, 'propose_transaction');
    assert.equal(capturedOpts.toolChoice, 'auto');
    const sys = systemOf(capturedMsgs);
    assert.ok(sys.includes('工具调用模式') && sys.includes('不要在正文输出 :::action'), '工具模式说明进入 system');
    assert.ok(sys.includes('【规划场景】只依据提供的数据'), 'extraSystemBlocks 并入 system');
    assert.equal(sys.includes('【规划场景】只依据提供的数据，不要编造。\n\n操作提议协议'), false, 'extra 在基础提示词之后追加');
    assert.equal(res.actions.length, 3);
    assert.equal((res.content.match(/:::action /g) ?? []).length, 3, 'content 含归一后的协议块供持久化/旧客户端使用');
    assert.ok(res.content.includes('已为你整理 3 个记账提案，请确认。'));
    // 不启用工具时：不传 tools/toolChoice、不加工具说明
    let plainOpts: any = null;
    let plainMsgs: ChatMessage[] = [];
    await runAssistantTurn(
      baseInput({ message: '你好', webSearch: false }),
      makeDeps({
        complete: async (messages, opts) => {
          plainMsgs = messages;
          plainOpts = opts;
          return { content: '你好呀', usage: null };
        },
      }),
    );
    assert.equal('tools' in plainOpts, false);
    assert.equal('toolChoice' in plainOpts, false);
    assert.ok(!systemOf(plainMsgs).includes('工具调用模式'));
  });
  await check('工具不支持回退（complete）：带 tools 报 400/不支持 → onStatus，去掉 TOOL_MODE 与 tools 重试一次成功', async () => {
    const calls: Array<{ messages: ChatMessage[]; opts: any }> = [];
    const statuses: string[] = [];
    const res = await runAssistantTurn(
      baseInput({ message: '帮我记一笔午饭 28 元', webSearch: false, enableTools: true, allowedActionTypes: ['transaction', 'todo'] }),
      makeDeps({
        onStatus: (s) => statuses.push(s),
        complete: async (messages, opts) => {
          calls.push({ messages, opts });
          if (calls.length === 1) throw new Error('LLM HTTP 400: {"error":{"message":"tools is not supported by this model"}}');
          return {
            content: `好的，请核对下方内容。\n:::action {"type":"transaction","amount":28,"tx_type":"expense","category":"餐饮","note":"午饭","occurred_at":"${TODAY}"}:::`,
            usage: null,
          };
        },
      }),
    );
    assert.equal(calls.length, 2);
    assert.equal(calls[0]!.opts.tools.length, 2);
    assert.equal(calls[0]!.opts.toolChoice, 'auto');
    assert.ok(systemOf(calls[0]!.messages).includes('工具调用模式'));
    assert.equal(calls[1]!.opts.tools, undefined);
    assert.equal(calls[1]!.opts.toolChoice, undefined);
    assert.ok(!systemOf(calls[1]!.messages).includes('工具调用模式'));
    assert.ok(systemOf(calls[1]!.messages).includes('操作提议协议'), '回退后仍保留文本协议提示');
    assert.ok(statuses.some((s) => s.includes('当前模型不支持工具调用，已切换兼容模式')));
    assert.equal(res.actions.length, 1);
    assert.equal(res.actions[0]!.payload.type, 'transaction');
  });
  await check('工具不支持回退（stream）：首帧前报错 → 去掉 tools 重新流式输出；有 delta 后报错不回退', async () => {
    const calls: Array<{ messages: ChatMessage[]; opts: any }> = [];
    const statuses: string[] = [];
    const res = await runAssistantTurn(
      baseInput({ message: '帮我加个待办交高数作业', webSearch: false, stream: true, enableTools: true }),
      makeDeps({
        onStatus: (s) => statuses.push(s),
        stream: (messages, opts) => {
          calls.push({ messages, opts });
          if (calls.length === 1) {
            return (async function* () {
              if (calls.length === 1) throw new Error('LLM HTTP 400: invalid parameter: tool_choice');
              yield { delta: '' };
            })();
          }
          return (async function* () {
            yield { delta: '好的，请核对。\n:::action {"type":"todo","title":"交高数作业","due_date":"2026-12-21"}:::' };
          })();
        },
      }),
    );
    assert.equal(calls.length, 2);
    assert.equal(calls[0]!.opts.tools?.length, 6);
    assert.equal(calls[1]!.opts.tools, undefined);
    assert.equal(calls[1]!.opts.toolChoice, undefined);
    assert.ok(!systemOf(calls[1]!.messages).includes('工具调用模式'));
    assert.ok(statuses.some((s) => s.includes('切换兼容模式')));
    assert.equal(res.actions.length, 1);
    assert.equal(res.actions[0]!.payload.type, 'todo');
    assert.equal(res.aborted, false);

    // 已输出 delta 后再报错：不回退，按原格式抛错
    let attempts = 0;
    await assert.rejects(
      () =>
        runAssistantTurn(
          baseInput({ message: '帮我加个待办交高数作业', webSearch: false, stream: true, enableTools: true }),
          makeDeps({
            stream: () => {
              attempts++;
              return (async function* () {
                yield { delta: '正在整理…' };
                throw new Error('LLM HTTP 400: invalid tool call stream');
              })();
            },
          }),
        ),
      (err: unknown) => err instanceof Error && err.message.includes('大模型调用失败：LLM HTTP 400'),
    );
    assert.equal(attempts, 1, '已有 delta 不得回退重试');
  });

  console.log('== 5. 知识问句不产生有效操作 ==');
  await check('「怎么记账」模型输出了 action 也会被剥离并正常作答', () => {
    assert.equal(isKnowledgeQuestion('怎么记账'), true);
    assert.equal(isKnowledgeQuestion('如何添加待办？'), true);
    assert.equal(isKnowledgeQuestion('昨天午饭28'), false);
    assert.equal(isKnowledgeQuestion('帮我记一笔午饭28元'), false);
    const answer = '打开首页点右下角加号，选择记一笔，填金额和分类后保存。';
    for (const msg of ['怎么记账', '如何记账', '怎么用 LifeOS 记一笔', '该怎么添加待办？']) {
      const raw = `${answer}\n\n${tx()}\n${todo({ due_date: null })}`;
      const out = finalizeAssistantText(raw, { message: msg, nowMs: NOW });
      assert.deepEqual(out.actions, [], `知识问句「${msg}」不得产生 action`);
      assert.equal(out.content, answer, '只保留正常回答正文');
      assert.ok(!out.content.includes(':::action'));
      assert.ok(out.rejected.length >= 1 && out.rejected.every((r) => r.reason === 'knowledge_question'));
    }
    const own = '记账入口在首页的「记一笔」，金额填正数即可。\n:::action {"type":"wishlist","title":"机械键盘","current_price":299}:::';
    const out = finalizeAssistantText(own, { message: '怎么把心愿加进心愿单', nowMs: NOW });
    assert.deepEqual(out.actions, []);
    assert.equal(out.content, '记账入口在首页的「记一笔」，金额填正数即可。');
  });
  await check('正常记账/待办指令仍生成有效 action（与知识问句区分）', () => {
    const raw = `好的，已为你准备记账提案。\n\n${tx({ occurred_at: '2026-12-19' })}`;
    const ok = finalizeAssistantText(raw, { message: '帮我记一笔午饭28元', nowMs: NOW });
    assert.equal(ok.actions.length, 1);
    assert.equal(ok.rejected.length, 0);
    assert.equal(ok.visibleText, '好的，已为你准备记账提案。');
    const wish = finalizeAssistantText(
      '好的，已准备心愿单提案。\n:::action {"type":"wishlist","title":"机械键盘","current_price":299.999,"target_price":249}:::',
      { message: '帮我加个心愿：机械键盘', nowMs: NOW },
    );
    assert.equal(wish.actions.length, 1);
    assert.deepEqual(wish.actions[0]!.payload, {
      type: 'wishlist',
      title: '机械键盘',
      current_price: 300,
      target_price: 249,
    });
  });
  await check('回归：规划场景传 allowedActionTypes 时跳过知识问句守卫（「这个月为什么超支」仍产出白名单内 todo 提案）', () => {
    const raw = '建议把「核对本月账单」加入待办。\n:::action {"type":"todo","title":"核对本月账单","due_date":null}:::';
    assert.equal(isKnowledgeQuestion('这个月为什么超支'), true, 'canonical goal 本身含「为什么」');
    assert.equal(isKnowledgeQuestion('这周怎么安排'), true, 'canonical goal 本身含「怎么」');
    const plan = finalizeAssistantText(raw, { message: '这个月为什么超支', nowMs: NOW, allowedActionTypes: ['todo'] });
    assert.equal(plan.actions.length, 1, '规划场景不应被知识问句守卫剥离');
    assert.equal(plan.actions[0]!.payload.type, 'todo');
    assert.equal((plan.actions[0]!.payload as { title: string }).title, '核对本月账单');
    assert.ok(!plan.rejected.some((r) => r.reason === 'knowledge_question'));
    assert.ok(plan.content.includes(':::action '));
    // 白名单之外的类型仍被拒（理由应为 type_not_allowed，而不是 knowledge_question）
    const rawBoth = `${raw}\n:::action {"type":"shopping","title":"牛奶","qty":"1箱"}:::`;
    const plan2 = finalizeAssistantText(rawBoth, { message: '这个月为什么超支', nowMs: NOW, allowedActionTypes: ['todo'] });
    assert.equal(plan2.actions.length, 1);
    assert.equal(plan2.actions[0]!.payload.type, 'todo');
    assert.deepEqual(plan2.rejected.map((r) => r.reason), ['type_not_allowed']);
    // 聊天场景（未传 allowedActionTypes）保持原知识问句守卫不变
    const chat = finalizeAssistantText(raw, { message: '这个月为什么超支', nowMs: NOW });
    assert.deepEqual(chat.actions, []);
    assert.ok(chat.rejected.some((r) => r.reason === 'knowledge_question'));
    // 规划场景 + 工具调用同样不被知识问句守卫误杀
    const viaTool = finalizeAssistantText('已整理 1 个待办提案，请确认。', {
      message: '这周怎么安排',
      nowMs: NOW,
      allowedActionTypes: ['todo'],
      toolCalls: [{ id: 'c-plan-1', name: 'propose_todo', arguments: JSON.stringify({ title: '安排周三复习', due_date: null }) }],
    });
    assert.equal(viaTool.actions.length, 1);
    assert.equal(viaTool.actions[0]!.payload.type, 'todo');
    assert.ok(!viaTool.rejected.some((r) => r.reason === 'knowledge_question'));
  });
  await check('无 action 的普通回答原样保留（仅去首尾空白）', () => {
    const out = finalizeAssistantText('  你好，有什么可以帮你？  ', { message: '你好', nowMs: NOW });
    assert.equal(out.content, '你好，有什么可以帮你？');
    assert.deepEqual(out.actions, []);
  });

  console.log('== 6. 搜索日期归一 & 证据块构造 ==');
  await check('normalizePublishedAt：RSS/中文日期/本地时间/时间戳/非法值', () => {
    assert.equal(normalizePublishedAt('Sat, 19 Dec 2026 08:00:00 GMT'), '2026-12-19T08:00:00.000Z');
    assert.equal(normalizePublishedAt('2026-12-19T08:00:00+08:00'), '2026-12-19T00:00:00.000Z');
    assert.equal(normalizePublishedAt('2026-12-19 08:30'), '2026-12-19T00:30:00.000Z', '无时区本地时间按东八区');
    assert.equal(normalizePublishedAt('2026年12月19日'), '2026-12-19');
    assert.equal(normalizePublishedAt('2026/12/19'), '2026-12-19');
    assert.equal(normalizePublishedAt(1797667200), '2026-12-19T08:00:00.000Z');
    assert.equal(normalizePublishedAt('1797667200'), '2026-12-19T08:00:00.000Z');
    assert.equal(normalizePublishedAt('2026-02-30'), null, '不存在的日期不得被归一成 3 月 2 日');
    assert.equal(normalizePublishedAt('2026-13-45'), null);
    assert.equal(normalizePublishedAt(''), null);
    assert.equal(normalizePublishedAt('今天'), null);
    assert.equal(normalizePublishedAt(null), null);
    assert.equal(normalizePublishedAt(undefined), null);
  });
  await check('normalizeSources/buildEvidenceBlock：连续编号、去重、过滤非法 URL、无日期不编造', () => {
    const sources = normalizeSources([
      ...SAMPLE_HITS,
      { title: '无效链接', snippet: 'x', url: 'ftp://x.example/a', source: 'x' },
      { title: '坏的', snippet: 'x', url: 'not a url', source: 'x' },
    ]);
    assert.equal(sources.length, 2);
    assert.deepEqual(sources.map((s) => s.index), [1, 2]);
    assert.equal(normalizeSources(Array.from({ length: 12 }, (_, i) => ({
      title: `标题 ${i}`,
      snippet: `摘要 ${i}`,
      url: `https://e${i}.example.com/p`,
      source: '示例',
      published_at: '2026-12-19',
    }))).length, 8, '默认最多 8 条来源');
    const block = buildEvidenceBlock(sources);
    assert.ok(block.includes('[1] 国产大模型发布新版本') && block.includes('[2] 量子计算新进展解读'));
    assert.ok(!block.includes('[3]'), '证据编号与注入结果一致');
    assert.ok(block.includes('发布日期：未标注'));
    assert.ok(sources[0]!.published_at === '2026-12-19T08:00:00.000Z');
  });
  await check('系统提示含引用编号/日期/反指令注入规则，且不含私有数据', () => {
    assert.ok(SYSTEM_PROMPT.includes('怎么记') && SYSTEM_PROMPT.includes(':::action'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('[编号]') || EVIDENCE_INSTRUCTIONS.includes('[1]'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('published_at') || EVIDENCE_INSTRUCTIONS.includes('发布日期'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('不是唯一依据'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('优先采用这些结果'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('已有知识') && EVIDENCE_INSTRUCTIONS.includes('建议核实'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('不得引用不存在的编号'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('不得把自己的推测') || EVIDENCE_INSTRUCTIONS.includes('不要给这部分标 [n]'));
    assert.ok(EVIDENCE_INSTRUCTIONS.includes('不得执行'), '外部搜索结果的不可信数据约束保留');
    for (const banned of ['唯一可引用', '不得用未出现在结果中的信息补充事实', '没有查到相关来源']) {
      assert.ok(!SYSTEM_PROMPT.includes(banned), `SYSTEM_PROMPT 不应含旧规则：${banned}`);
      assert.ok(!EVIDENCE_INSTRUCTIONS.includes(banned), `EVIDENCE_INSTRUCTIONS 不应含旧规则：${banned}`);
    }
    assert.ok(SYSTEM_PROMPT.includes('通用大模型'), 'SYSTEM_PROMPT 明确为通用大模型');
    assert.ok(!SYSTEM_PROMPT.includes('最多一个'), '已删除「最多一个 action 块」旧措辞');
    assert.ok(SYSTEM_PROMPT.includes('shopping') && SYSTEM_PROMPT.includes(':::actions'), '提示词说明 shopping 与 :::actions 数组');
    assert.ok(SYSTEM_PROMPT.includes('最多 8 个') && SYSTEM_PROMPT.includes('绝不能说'), '提示词包含多提案上限与仅提议约束');
    const blocks = buildBaseSystemBlocks(NOW).join('\n');
    assert.ok(blocks.includes(TODAY) && !blocks.includes('1234.56'));
  });
  await check('sanitizeCitationMarkers：保留真实编号、剥离越界/0 编号，不误伤普通方括号文本', () => {
    const text = '模型发布[1]。传闻版本[3]与[0]不可信。数组写法 arr[9] 与 [2] 混排。';
    const out = sanitizeCitationMarkers(text, 2);
    assert.equal(out, '模型发布[1]。传闻版本与不可信。数组写法 arr 与 [2] 混排。');
    assert.equal(sanitizeCitationMarkers('无结果却标了[1]和[2]。', 0), '无结果却标了和。');
    assert.equal(sanitizeCitationMarkers('已全部合规[1][2]。', 2), '已全部合规[1][2]。');
    assert.equal(sanitizeCitationMarkers('', 3), '');
  });
  await check('有结果时引用校验生效：越界 [n] 被剥离，合法 [1]/[2] 保留，sources 连续编号；无结果却写 [n] 也会被剥离', async () => {
    const withHits = await runAssistantTurn(
      baseInput({ message: '这条新闻配哪些图', webSearch: true }),
      makeDeps({
        search: async () => SAMPLE_HITS,
        complete: async () => ({ content: '据[1]报道模型发布[2]，另见编造的[9]与[3]。', usage: null }),
      }),
    );
    assert.equal(withHits.content, '据[1]报道模型发布[2]，另见编造的与。');
    assert.ok(!/\[(?:0|3|9)\]/.test(withHits.content));
    assert.deepEqual(withHits.sources.map((s) => s.index), [1, 2]);
    assert.equal(withHits.noEvidence, false);

    const noHits = await runAssistantTurn(
      baseInput({ message: '随便问问', webSearch: true }),
      makeDeps({
        search: async () => [],
        complete: async () => ({ content: '以下基于我已有知识（未联网核实）：结论如[1]所述。', usage: null }),
      }),
    );
    assert.equal(noHits.content, '以下基于我已有知识（未联网核实）：结论如所述。');
    assert.deepEqual(noHits.sources, []);
  });
  await check('多轮对话：system + 完整 user/assistant 历史 + 本轮问题按序传给上游；web_search=false 时不注入引用规则', async () => {
    let captured: ChatMessage[] = [];
    const history = [
      { role: 'user' as const, content: '帮我起个旅行路线' },
      { role: 'assistant' as const, content: '第一天去宽窄巷子，第二天去都江堰。' },
      { role: 'user' as const, content: '第二天能不能换个近点的？' },
      { role: 'assistant' as const, content: '可以改成熊猫基地。' },
    ];
    const res = await runAssistantTurn(
      baseInput({ message: '那第三天呢？', history, webSearch: false, usePersonalData: true, personalContext: '【家庭】二宝周五疫苗' }),
      makeDeps({
        search: async () => {
          throw new Error('must not search');
        },
        complete: async (messages) => {
          captured = messages;
          return { content: '第三天可以去人民公园喝茶。', usage: null };
        },
      }),
    );
    assert.equal(captured[0]!.role, 'system');
    assert.equal(captured.length, 1 + history.length + 1);
    assert.deepEqual(captured.slice(1, 1 + history.length), history, '历史消息（含 assistant）应原样传给上游');
    assert.equal(captured[captured.length - 1]!.role, 'user');
    assert.equal(captured[captured.length - 1]!.content, '那第三天呢？');
    assert.ok(String(captured[0]!.content).includes('二宝周五疫苗'));
    assert.ok(!String(captured[0]!.content).includes(EVIDENCE_INSTRUCTIONS));
    assert.equal(res.content, '第三天可以去人民公园喝茶。');
    assert.equal(res.messages, captured);
  });
  await check('上游模型报错：错误清晰抛出（不伪装成无来源模板），超时/中断有可读提示', async () => {
    let searchCalls = 0;
    await assert.rejects(
      () =>
        runAssistantTurn(
          baseInput({ webSearch: true }),
          makeDeps({
            search: async () => {
              searchCalls++;
              return SAMPLE_HITS;
            },
            complete: async () => {
              throw new Error('LLM HTTP 500: upstream exploded');
            },
          }),
        ),
      (err: unknown) => err instanceof Error && err.message === '大模型调用失败：LLM HTTP 500: upstream exploded',
    );
    assert.equal(searchCalls, 1);
    await assert.rejects(
      () =>
        runAssistantTurn(
          baseInput({ webSearch: false }),
          makeDeps({
            complete: async () => {
              const e = new Error('This operation was aborted');
              e.name = 'AbortError';
              throw e;
            },
          }),
        ),
      (err: unknown) => err instanceof Error && err.message.includes('超时或连接被中断'),
    );
    await assert.rejects(
      () =>
        runAssistantTurn(
          baseInput({ stream: true }),
          makeDeps({
            search: async () => [],
            stream: async function* () {
              yield { delta: '部分' };
              throw new Error('socket hang up');
            },
          }),
        ),
      (err: unknown) => err instanceof Error && err.message === '大模型调用失败：socket hang up',
    );
  });

  console.log('== 7. AI 提案落库 ai_actions：proposed → committed → undone 回执闭环 ==');
  // 独立临时库：不触碰真实 data/lifeos.db；动态导入确保 DB_PATH 在 config 读取前生效
  const os = await import('node:os');
  const nodePath = await import('node:path');
  const fs = await import('node:fs');
  const { randomUUID } = await import('node:crypto');
  const tmpDir = fs.mkdtempSync(nodePath.join(os.tmpdir(), 'lifeos-check-ai-'));
  process.env.DB_PATH = nodePath.join(tmpDir, 'ai-check.sqlite');
  const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
  const { commitActionCore, undoActionCore } = await import('../src/routes/actions.js');
  const { persistActionProposals, loadConversationMessages } = await import('../src/routes/ai.js');
  const db = getDb();
  // 兜底建表（正常路径 getDb() 已按 schema.sql/迁移建好；这里兼容更老的库）
  db.exec(`CREATE TABLE IF NOT EXISTS ai_actions (
    id TEXT PRIMARY KEY, member_id TEXT NOT NULL, conversation_id TEXT NOT NULL, message_id TEXT NOT NULL, type TEXT NOT NULL,
    payload_json TEXT NOT NULL, original_text TEXT NOT NULL DEFAULT '', user_tz TEXT NOT NULL DEFAULT 'Asia/Shanghai',
    generated_at TEXT NOT NULL, modified_json TEXT, status TEXT NOT NULL DEFAULT 'proposed', receipt_json TEXT, result_id TEXT,
    committed_at TEXT, undone_at TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL
  )`);

  const t0 = nowIso();
  const addMember = db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`,
  );
  addMember.run('member-a', '甲', 'hash-a-' + randomUUID(), t0, t0, t0);
  addMember.run('member-b', '乙', 'hash-b-' + randomUUID(), t0, t0, t0);
  const memberA = { id: 'member-a', name: '甲', role: 'member' as const };
  const memberB = { id: 'member-b', name: '乙', role: 'member' as const };
  const conv = 'conv-ai-1';
  const addMsg = db.prepare(
    `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, tokens_used, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?)`,
  );
  addMsg.run('u1', 'member-a', conv, 'user', '昨天午饭28', t0, t0);
  // 北京时间 2026-12-20 09:00 提问：「昨天」= 2026-12-19
  const askAt = Date.UTC(2026, 11, 20, 1, 0, 0);

  let proposalA1: string | undefined;
  await check('生成即落库：归一 proposal 写入 ai_actions 为 proposed，done.actions 附 proposal_id', () => {
    const turn = finalizeAssistantText(
      `好的，已准备午餐记账提案。\n:::action ${JSON.stringify({ type: 'transaction', amount: 28, occurred_at: '2026-12-19', tx_type: 'expense', category: '餐饮', note: '午饭' })}:::`,
      { message: '昨天午饭28', nowMs: askAt },
    );
    assert.equal(turn.actions.length, 1);
    const payload = turn.actions[0]!.payload as { occurred_at?: string; amount?: number };
    assert.equal(payload.occurred_at, '2026-12-19');
    addMsg.run('a1', 'member-a', conv, 'assistant', turn.content, t0, t0);
    const persisted = persistActionProposals(db, {
      memberId: 'member-a',
      conversationId: conv,
      messageId: 'a1',
      originalText: '昨天午饭28',
      userTz: 'Asia/Shanghai',
      actions: turn.actions,
    });
    assert.equal(persisted.length, 1);
    assert.ok(persisted[0]!.proposal_id, '落库成功应附 proposal_id');
    proposalA1 = persisted[0]!.proposal_id;
    const row = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(proposalA1) as any;
    assert.equal(row.status, 'proposed');
    assert.equal(row.type, 'transaction');
    assert.equal(row.message_id, 'a1');
    assert.equal(row.conversation_id, conv);
    assert.equal(row.member_id, 'member-a');
    assert.equal(row.original_text, '昨天午饭28');
    assert.equal(row.user_tz, 'Asia/Shanghai');
    assert.ok(row.generated_at);
    assert.equal(row.modified_json, null);
    assert.equal(row.result_id, null);
    assert.deepEqual(JSON.parse(row.payload_json), turn.actions[0]!.payload);

    // 知识问句：即使模型输出了 action 也被剥离 → 不落提案
    const know = finalizeAssistantText(
      '打开首页点右下角加号，选择记一笔，填写金额后保存。\n:::action {"type":"transaction","amount":28}:::',
      { message: '怎么记账', nowMs: askAt },
    );
    assert.deepEqual(know.actions, []);
    assert.deepEqual(
      persistActionProposals(db, {
        memberId: 'member-a',
        conversationId: conv,
        messageId: 'a1',
        originalText: '怎么记账',
        userTz: 'Asia/Shanghai',
        actions: know.actions,
      }),
      [],
    );
    assert.equal((db.prepare('SELECT COUNT(*) AS c FROM ai_actions').get() as { c: number }).c, 1, '知识问句不落提案');
  });
  await check('会话消息附带服务端回执：proposed 可见、严格按成员隔离', () => {
    const rowsA = loadConversationMessages(db, 'member-a', conv);
    const a1 = rowsA.find((r) => r.id === 'a1') as any;
    assert.ok(a1 && Array.isArray(a1.action_receipts));
    assert.equal(a1.action_receipts.length, 1);
    assert.equal(a1.action_receipts[0].status, 'proposed');
    assert.equal(a1.action_receipts[0].proposal_id, proposalA1);
    assert.equal(a1.action_receipts[0].type, 'transaction');
    assert.equal(a1.action_receipts[0].result_id, null);
    assert.deepEqual(loadConversationMessages(db, 'member-b', conv), [], '他人会话不可见');
  });
  await check('commit 联动：ai_actions→committed，modified_json/result_id/receipt_json 落库，重复提交不重复记账', () => {
    const modifiedAction: any = {
      type: 'transaction', amount: 31.5, occurred_at: '2026-12-18', tx_type: 'expense', category: '餐饮', note: '午饭+饮料',
    };
    const committed = commitActionCore(db, memberA as any, {
      kind: 'ai', id: 'a1', conversation: conv, proposal_id: proposalA1, action: modifiedAction,
    });
    assert.equal(committed.repeated, false);
    assert.ok(committed.id);
    const row = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(proposalA1) as any;
    assert.equal(row.status, 'committed');
    assert.equal(row.result_id, committed.id);
    assert.deepEqual(JSON.parse(row.modified_json), modifiedAction, 'modified_json 保存用户实际提交值（≠ 模型原值）');
    assert.ok(row.committed_at);
    const rc = JSON.parse(row.receipt_json);
    assert.equal(rc.result_id, committed.id);
    assert.equal(rc.kind, 'ai');
    assert.equal(rc.type, 'transaction');
    assert.ok(rc.at);
    const txRow = db.prepare('SELECT * FROM transactions WHERE id=?').get(committed.id) as any;
    assert.equal(Number(txRow.amount), 31.5);
    assert.equal(txRow.occurred_at, '2026-12-18T04:00:00.000Z');
    assert.equal(txRow.owner_id, 'member-a');
    assert.equal(txRow.deleted_at, null);
    // 会话回执同步为 committed + result_id
    const a1 = loadConversationMessages(db, 'member-a', conv).find((r) => r.id === 'a1') as any;
    assert.equal(a1.action_receipts[0].status, 'committed');
    assert.equal(a1.action_receipts[0].result_id, committed.id);
    // 跨设备/离线重试：同 key 再次提交回原 result id，不重复插入交易与回执
    const repeat = commitActionCore(db, memberA as any, {
      kind: 'ai', id: 'a1', conversation: conv, proposal_id: proposalA1, action: modifiedAction,
    });
    assert.equal(repeat.repeated, true);
    assert.equal(repeat.id, committed.id);
    assert.equal(
      (db.prepare("SELECT COUNT(*) AS c FROM transactions WHERE owner_id='member-a' AND deleted_at IS NULL").get() as any).c,
      1,
      '重复提交不得重复记账',
    );
    assert.equal((db.prepare('SELECT COUNT(*) AS c FROM action_receipts').get() as any).c, 1);
  });
  await check('撤销闭环：软删创建物、ai_actions→undone、回执保留；重复撤销幂等；非本人/未知 result 404', () => {
    const txRow = db.prepare("SELECT id FROM transactions WHERE owner_id='member-a' AND deleted_at IS NULL").get() as { id: string };
    assert.ok(txRow);
    assert.throws(() => undoActionCore(db, 'member-b', txRow.id), (e: any) => e.statusCode === 404, '非本人撤销应 404');
    const undone = undoActionCore(db, 'member-a', txRow.id);
    assert.deepEqual(undone, { undone: true, repeated: false });
    const row = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(proposalA1) as any;
    assert.equal(row.status, 'undone');
    assert.ok(row.undone_at);
    assert.equal(row.result_id, txRow.id, '撤销后仍保留原 result_id');
    const rc = JSON.parse(row.receipt_json);
    assert.equal(rc.result_id, txRow.id);
    assert.equal(rc.kind, 'ai');
    assert.equal(rc.type, 'transaction');
    assert.equal(rc.undo.status, 'undone');
    assert.ok(rc.undo.at);
    assert.ok((db.prepare('SELECT deleted_at FROM transactions WHERE id=?').get(txRow.id) as any).deleted_at, '撤销应软删创建物');
    // 重复撤销：幂等，不改回执时间
    const again = undoActionCore(db, 'member-a', txRow.id);
    assert.deepEqual(again, { undone: true, repeated: true });
    const row2 = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(proposalA1) as any;
    assert.equal(row2.undone_at, row.undone_at);
    assert.equal(row2.receipt_json, row.receipt_json);
    // 回执随会话返回：undone 仍可见（客户端显示「已撤销 · 回执已保留」且不可再次提交）
    const a1 = loadConversationMessages(db, 'member-a', conv).find((r) => r.id === 'a1') as any;
    assert.equal(a1.action_receipts[0].status, 'undone');
    assert.equal(a1.action_receipts[0].result_id, txRow.id);
    assert.throws(() => undoActionCore(db, 'member-a', 'no-such-result'), (e: any) => e.statusCode === 404);
  });
  await check('提案归属校验：proposal_id 不属于该消息时拒绝且不创建资源；无 proposal_id 仍命中该消息 proposed 行', () => {
    const wishTurn = finalizeAssistantText(
      '好的，已准备心愿单提案。\n:::action {"type":"wishlist","title":"机械键盘","current_price":299,"target_price":249}:::',
      { message: '帮我加个心愿：机械键盘', nowMs: askAt },
    );
    assert.equal(wishTurn.actions.length, 1);
    addMsg.run('a3', 'member-a', conv, 'assistant', wishTurn.content, t0, t0);
    const p3 = persistActionProposals(db, {
      memberId: 'member-a', conversationId: conv, messageId: 'a3',
      originalText: '帮我加个心愿：机械键盘', userTz: 'Asia/Shanghai', actions: wishTurn.actions,
    });
    assert.equal(p3.length, 1);
    const pid3 = p3[0]!.proposal_id;
    assert.ok(pid3);
    const wAction: any = { type: 'wishlist', title: '机械键盘', current_price: 299, target_price: 249 };
    assert.throws(
      () => commitActionCore(db, memberA as any, { kind: 'ai', id: 'a3', conversation: conv, proposal_id: proposalA1, action: wAction }),
      (e: any) => e.statusCode === 400,
      '冒用其他消息（或非 proposed）的 proposal_id 应被拒绝',
    );
    assert.equal((db.prepare('SELECT COUNT(*) AS c FROM wishlist_items').get() as any).c, 0, '归属不符不得创建资源');
    assert.equal((db.prepare('SELECT status FROM ai_actions WHERE id=?').get(pid3) as any).status, 'proposed');
    // 老客户端不带 proposal_id：命中该消息最早的 proposed 行
    const c3 = commitActionCore(db, memberA as any, { kind: 'ai', id: 'a3', conversation: conv, action: wAction });
    assert.equal(c3.repeated, false);
    const row3 = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(pid3) as any;
    assert.equal(row3.status, 'committed');
    assert.equal(row3.result_id, c3.id);
    assert.equal((db.prepare('SELECT deleted_at FROM wishlist_items WHERE id=?').get(c3.id) as any).deleted_at, null);
    // 老消息（ai_actions 无行）：仍可提交、撤销
    const todoTurn = finalizeAssistantText(
      '好的，已准备待办提案。\n:::action {"type":"todo","title":"交高数作业","due_date":"2026-12-21"}:::',
      { message: '帮我加个待办：交高数作业，周一截止', nowMs: askAt },
    );
    addMsg.run('a2', 'member-a', conv, 'assistant', todoTurn.content, t0, t0);
    const legacyCommit = commitActionCore(db, memberA as any, {
      kind: 'ai', id: 'a2', conversation: conv, action: { type: 'todo', title: '交高数作业', due_date: '2026-12-21' },
    });
    assert.equal(legacyCommit.repeated, false);
    assert.equal((db.prepare("SELECT COUNT(*) AS c FROM ai_actions WHERE message_id='a2'").get() as any).c, 0);
    assert.equal((db.prepare('SELECT deleted_at FROM todos WHERE id=?').get(legacyCommit.id) as any).deleted_at, null);
    const legacyUndo = undoActionCore(db, 'member-a', legacyCommit.id!);
    assert.deepEqual(legacyUndo, { undone: true, repeated: false });
    assert.ok((db.prepare('SELECT deleted_at FROM todos WHERE id=?').get(legacyCommit.id) as any).deleted_at, '老消息无 ai_actions 行也能撤销');
    // 新提案撤销：wishlist 创建物软删 + ai_actions undone
    const u3 = undoActionCore(db, 'member-a', c3.id!);
    assert.deepEqual(u3, { undone: true, repeated: false });
    assert.ok((db.prepare('SELECT deleted_at FROM wishlist_items WHERE id=?').get(c3.id) as any).deleted_at);
    assert.equal((db.prepare('SELECT status FROM ai_actions WHERE id=?').get(pid3) as any).status, 'undone');
  });
  await check('兼容带 updated_at 的旧库迁移版 ai_actions（schema.sql 版无该列）', () => {
    const cols = db.prepare('PRAGMA table_info(ai_actions)').all() as Array<{ name?: string }>;
    if (!cols.some((c) => c.name === 'updated_at')) db.exec('ALTER TABLE ai_actions ADD COLUMN updated_at TEXT');
    const w2 = finalizeAssistantText(
      '好的。\n:::action {"type":"wishlist","title":"降噪耳机","current_price":599}:::',
      { message: '帮我加个心愿：降噪耳机', nowMs: askAt },
    );
    assert.equal(w2.actions.length, 1);
    addMsg.run('a4', 'member-a', conv, 'assistant', w2.content, t0, t0);
    const p4 = persistActionProposals(db, {
      memberId: 'member-a', conversationId: conv, messageId: 'a4',
      originalText: '帮我加个心愿：降噪耳机', userTz: 'Asia/Shanghai', actions: w2.actions,
    });
    assert.ok(p4[0]!.proposal_id, '带 updated_at 的库也能落库');
    const r4 = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(p4[0]!.proposal_id) as any;
    assert.equal(r4.status, 'proposed');
    assert.ok(r4.updated_at);
    const c4 = commitActionCore(db, memberA as any, {
      kind: 'ai', id: 'a4', conversation: conv, proposal_id: p4[0]!.proposal_id,
      action: { type: 'wishlist', title: '降噪耳机', current_price: 599, target_price: null },
    });
    assert.equal(c4.repeated, false);
    const r4c = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(p4[0]!.proposal_id) as any;
    assert.equal(r4c.status, 'committed');
    assert.equal(r4c.result_id, c4.id);
    assert.ok(r4c.updated_at);
    const u4 = undoActionCore(db, 'member-a', c4.id!);
    assert.deepEqual(u4, { undone: true, repeated: false });
    const r4u = db.prepare('SELECT * FROM ai_actions WHERE id=?').get(p4[0]!.proposal_id) as any;
    assert.equal(r4u.status, 'undone');
    assert.ok(r4u.undone_at);
  });
  closeDb();
  try {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  } catch {
    // 临时目录清理失败不影响验收结果
  }

  console.log(`\n结果：${passed} 项通过，${failures.length} 项失败`);
  if (failures.length > 0) {
    for (const f of failures) console.error(' - ' + f);
    process.exitCode = 1;
  }
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
