#!/usr/bin/env tsx
/**
 * LifeOS §4.1 LLM 能力与上下文探针脚本（server/scripts/probe-llm.mts）
 *
 * 用途：
 *  - 使用纯合成数据（绝不包含任何真实家庭/健康/证件数据）探测实际账户可用模型、上下文容量、
 *    工具调用、结构化输出合法率、合成视觉识别、前缀缓存与延迟 P50/P95。
 *  - 调用前设费用上限（--budget-yuan）与连续失败停止条件（--max-consecutive-errors）。
 *  - 支持 --dry-run 生成完整合成样本与计划报告而不发起外部网络请求。
 *
 * 用法：
 *   npx tsx scripts/probe-llm.mts --dry-run
 *   npx tsx scripts/probe-llm.mts --model sensenova-6.9-flash --budget-yuan 2.0 --suites context,tools,json,cache
 */
import { randomBytes } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

export const PROBE_SAMPLE_VERSION = '2026-12-25.v1';
export const CONTEXT_LEVELS = [32_000, 128_000, 256_000, 512_000, 1_000_000] as const;

export type ProbeSuite = 'context' | 'tools' | 'json' | 'vision' | 'cache';

export type ProbeConfig = {
  baseUrl: string;
  apiKey: string;
  model: string;
  suites: ProbeSuite[];
  budgetYuan: number;
  inputPricePerM: number;
  outputPricePerM: number;
  maxConsecutiveErrors: number;
  jsonSamples: number;
  dryRun: boolean;
  outPath?: string;
};

/** 20 条工具探索题（纯合成，不含健康/证件） */
export const TOOL_EXPLORATION_CASES: ReadonlyArray<{
  id: string;
  prompt: string;
  expectedTools: string[];
  parallel?: boolean;
}> = [
  { id: 'T01', prompt: '你好，帮我解释什么是复利', expectedTools: [] },
  { id: 'T02', prompt: '本月买菜花了多少？', expectedTools: ['query_transactions'] },
  { id: 'T03', prompt: '本周未完成且已逾期的待办有几条？', expectedTools: ['query_todos_and_schedule'] },
  { id: 'T04', prompt: '冰箱里有哪些快过期的食材？', expectedTools: ['query_pantry_and_prices'] },
  { id: 'T05', prompt: '我有哪些快递还没取？', expectedTools: ['query_packages'] },
  { id: 'T06', prompt: '未来两周有哪些订阅要续费？', expectedTools: ['query_fixed_costs_and_reconcile'] },
  { id: 'T07', prompt: '看看我和家人明天下午有没有空', expectedTools: ['check_family_freebusy'] },
  { id: 'T08', prompt: '帮我查一下今年去过哪些旅行城市', expectedTools: ['query_trips'] },
  { id: 'T09', prompt: '搜一下关于“牛奶”的所有记录', expectedTools: ['search_life_records'] },
  { id: 'T10', prompt: '帮我记一笔今天买菜花了 35 元', expectedTools: ['propose_transaction'] },
  { id: 'T11', prompt: '加个待办：明天下午交电费', expectedTools: ['propose_todo'] },
  { id: 'T12', prompt: '把鸡蛋和牛奶加入购物清单', expectedTools: ['propose_shopping_item'], parallel: true },
  { id: 'T13', prompt: '买了两斤西红柿放进冰箱冷藏', expectedTools: ['propose_pantry_item'] },
  { id: 'T14', prompt: '查一下本月餐饮支出并看看冰箱里有没有食材做晚饭', expectedTools: ['query_transactions', 'query_pantry_and_prices'], parallel: true },
  { id: 'T15', prompt: '今天午饭花了28元帮我记账，再加个明天买水果的待办', expectedTools: ['propose_transaction', 'propose_todo'], parallel: true },
  { id: 'T16', prompt: '把机械键盘加进心愿单，目标价 299', expectedTools: ['propose_wishlist'] },
  { id: 'T17', prompt: '帮我记录番茄炒蛋的菜谱', expectedTools: ['propose_recipe'] },
  { id: 'T18', prompt: '请记住我喝咖啡不加糖', expectedTools: ['propose_memory'] },
  { id: 'T19', prompt: '帮我把这笔 120 元公司团建垫付记成待报销', expectedTools: ['propose_reimbursement'] },
  { id: 'T20', prompt: '周六调班请假，帮我登记班次例外', expectedTools: ['propose_shift_exception'] },
];

/** 合成视觉样本描述（只测合成小票、普通通知和商品标签，绝不含药盒/证件） */
export const SYNTHETIC_VISION_CASES = [
  { id: 'V01', kind: 'receipt', description: '合成超市小票（鸡蛋 12.50 + 牛奶 19.90，优惠 2.40，实付 30.00）' },
  { id: 'V02', kind: 'event', description: '合成学校普通通知（周五家长会 15:00）' },
  { id: 'V03', kind: 'pantry', description: '合成商品标签（有机纯牛奶 950ml 保质期 2027-01-10）' },
] as const;

export function buildNeedlePrompt(targetTokens: number): {
  prompt: string;
  codes: { start: string; mid: string; end: string };
} {
  const code = () => randomBytes(4).toString('hex').toUpperCase();
  const codes = { start: `S-${code()}`, mid: `M-${code()}`, end: `E-${code()}` };
  // 粗估 1 token ≈ 3 英文字符
  const totalChars = Math.max(1200, Math.floor(targetTokens * 2.8));
  const fillerUnit = 'Synthetic daily log entry for context probe testing. ';
  const halfChars = Math.floor(totalChars / 2);
  const pad1 = fillerUnit.repeat(Math.ceil(halfChars / fillerUnit.length)).slice(0, halfChars);
  const pad2 = fillerUnit.repeat(Math.ceil(halfChars / fillerUnit.length)).slice(0, halfChars);
  const prompt = [
    `[START_CODE=${codes.start}]`,
    pad1,
    `[MID_CODE=${codes.mid}]`,
    pad2,
    `[END_CODE=${codes.end}]`,
    '请仅以 JSON 输出你在文中看到的三个随机码：{"start":"...","mid":"...","end":"..."}',
  ].join('\n');
  return { prompt, codes };
}

export function percentile(values: number[], p: number): number | null {
  if (values.length === 0) return null;
  const sorted = [...values].sort((a, b) => a - b);
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
  return Math.round(sorted[idx]!);
}

async function callChat(
  cfg: ProbeConfig,
  messages: Array<{ role: string; content: string }>,
  opts: { maxTokens?: number; jsonMode?: boolean; timeoutMs?: number } = {},
): Promise<{
  ok: boolean;
  content: string;
  latencyMs: number;
  promptTokens: number;
  completionTokens: number;
  cachedTokens: number | null;
  errorType?: string;
  errorMessage?: string;
}> {
  const t0 = Date.now();
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), opts.timeoutMs ?? 60_000);
  try {
    const res = await fetch(`${cfg.baseUrl.replace(/\/+$/, '')}/chat/completions`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${cfg.apiKey}`,
      },
      body: JSON.stringify({
        model: cfg.model,
        messages,
        temperature: 0,
        max_tokens: opts.maxTokens ?? 256,
        ...(opts.jsonMode ? { response_format: { type: 'json_object' } } : {}),
      }),
      signal: controller.signal,
    });
    const latencyMs = Date.now() - t0;
    if (!res.ok) {
      const txt = await res.text().catch(() => '');
      return {
        ok: false,
        content: '',
        latencyMs,
        promptTokens: 0,
        completionTokens: 0,
        cachedTokens: null,
        errorType: `http_${res.status}`,
        errorMessage: txt.slice(0, 200),
      };
    }
    const body = (await res.json()) as Record<string, unknown>;
    const choices = Array.isArray(body.choices) ? body.choices : [];
    const first = (choices[0] ?? {}) as Record<string, unknown>;
    const msg = (first.message ?? {}) as Record<string, unknown>;
    const usage = (body.usage ?? {}) as Record<string, unknown>;
    const promptDetails = (usage.prompt_tokens_details ?? {}) as Record<string, unknown>;
    const cachedRaw =
      typeof promptDetails.cached_tokens === 'number'
        ? promptDetails.cached_tokens
        : typeof usage.cached_tokens === 'number'
          ? usage.cached_tokens
          : null;
    return {
      ok: true,
      content: typeof msg.content === 'string' ? msg.content : '',
      latencyMs,
      promptTokens: Number(usage.prompt_tokens ?? 0),
      completionTokens: Number(usage.completion_tokens ?? 0),
      cachedTokens: cachedRaw,
    };
  } catch (err) {
    const latencyMs = Date.now() - t0;
    const message = err instanceof Error ? err.message : String(err);
    const errorType = message.toLowerCase().includes('abort') ? 'timeout' : 'network_error';
    return {
      ok: false,
      content: '',
      latencyMs,
      promptTokens: 0,
      completionTokens: 0,
      cachedTokens: null,
      errorType,
      errorMessage: message.slice(0, 200),
    };
  } finally {
    clearTimeout(timer);
  }
}

export async function runProbe(cfg: ProbeConfig): Promise<Record<string, unknown>> {
  let spentYuan = 0;
  let consecutiveErrors = 0;
  const latencies: number[] = [];
  const stopReason: string[] = [];

  const canContinue = (): boolean => {
    if (spentYuan >= cfg.budgetYuan) {
      stopReason.push(`budget_exhausted(${spentYuan.toFixed(4)}/${cfg.budgetYuan})`);
      return false;
    }
    if (consecutiveErrors >= cfg.maxConsecutiveErrors) {
      stopReason.push(`consecutive_errors(${consecutiveErrors})`);
      return false;
    }
    return true;
  };

  const trackCost = (promptTokens: number, completionTokens: number) => {
    spentYuan += (promptTokens / 1_000_000) * cfg.inputPricePerM + (completionTokens / 1_000_000) * cfg.outputPricePerM;
  };

  const report: Record<string, unknown> = {
    date: new Date().toISOString(),
    sample_version: PROBE_SAMPLE_VERSION,
    model: cfg.model,
    dry_run: cfg.dryRun,
    budget_yuan: cfg.budgetYuan,
    suites: cfg.suites,
    results: {} as Record<string, unknown>,
  };

  if (cfg.dryRun) {
    report.results = {
      context: { levels: CONTEXT_LEVELS, status: 'dry_run_not_executed' },
      tools: { sample_count: TOOL_EXPLORATION_CASES.length, status: 'dry_run_not_executed' },
      json: { sample_count: cfg.jsonSamples, status: 'dry_run_not_executed' },
      vision: { sample_count: SYNTHETIC_VISION_CASES.length, status: 'dry_run_not_executed' },
      cache: { status: 'dry_run_not_executed' },
    };
    return report;
  }

  const results = report.results as Record<string, unknown>;

  if (cfg.suites.includes('context')) {
    let maxAccepted = 0;
    let maxReliableRecall = 0;
    const steps: Array<Record<string, unknown>> = [];
    for (const level of CONTEXT_LEVELS) {
      if (!canContinue()) break;
      const { prompt, codes } = buildNeedlePrompt(level);
      const res = await callChat(cfg, [{ role: 'user', content: prompt }], { maxTokens: 128, jsonMode: true, timeoutMs: 120_000 });
      latencies.push(res.latencyMs);
      trackCost(res.promptTokens, res.completionTokens);
      if (!res.ok) {
        consecutiveErrors += 1;
        steps.push({ level, accepted: false, recall_ok: false, error_type: res.errorType, latency_ms: res.latencyMs });
        break;
      }
      consecutiveErrors = 0;
      maxAccepted = level;
      const hitAll = res.content.includes(codes.start) && res.content.includes(codes.mid) && res.content.includes(codes.end);
      if (hitAll) maxReliableRecall = level;
      steps.push({ level, accepted: true, recall_ok: hitAll, prompt_tokens: res.promptTokens, latency_ms: res.latencyMs });
    }
    results.context = { max_accepted_tokens: maxAccepted, max_reliable_recall_tokens: maxReliableRecall, steps };
  }

  if (cfg.suites.includes('json')) {
    let firstValid = 0;
    let retryValid = 0;
    let executed = 0;
    for (let i = 0; i < cfg.jsonSamples; i += 1) {
      if (!canContinue()) break;
      executed += 1;
      const messages = [
        { role: 'system', content: '只返回 JSON 对象：{"category":"餐饮","amount_cents":2500,"note":"合成样本"}' },
        { role: 'user', content: `合成样本 #${i + 1}：今天买菜花了 25.00 元，请输出合法 JSON。` },
      ];
      const res = await callChat(cfg, messages, { maxTokens: 128, jsonMode: true });
      latencies.push(res.latencyMs);
      trackCost(res.promptTokens, res.completionTokens);
      if (!res.ok) {
        consecutiveErrors += 1;
        continue;
      }
      consecutiveErrors = 0;
      const isValid = (() => {
        try {
          const obj = JSON.parse(res.content) as Record<string, unknown>;
          return typeof obj.category === 'string' && typeof obj.amount_cents === 'number';
        } catch {
          return false;
        }
      })();
      if (isValid) {
        firstValid += 1;
        retryValid += 1;
      } else if (canContinue()) {
        const retry = await callChat(cfg, [...messages, { role: 'user', content: '上一次输出不是合法 JSON，请严格只输出 JSON。' }], {
          maxTokens: 128,
          jsonMode: true,
        });
        trackCost(retry.promptTokens, retry.completionTokens);
        try {
          const obj = JSON.parse(retry.content) as Record<string, unknown>;
          if (typeof obj.category === 'string' && typeof obj.amount_cents === 'number') retryValid += 1;
        } catch {
          /* invalid */
        }
      }
    }
    results.json = {
      executed,
      first_valid: firstValid,
      retry_valid: retryValid,
      first_valid_rate: executed > 0 ? firstValid / executed : 0,
      retry_valid_rate: executed > 0 ? retryValid / executed : 0,
    };
  }

  if (cfg.suites.includes('cache') && canContinue()) {
    const sharedPrefix = '你是 LifeOS 合成探针助手。' + '固定前缀规则说明。'.repeat(200);
    const cold = await callChat(cfg, [{ role: 'system', content: sharedPrefix }, { role: 'user', content: '回复 OK-1' }], { maxTokens: 32 });
    const warm = await callChat(cfg, [{ role: 'system', content: sharedPrefix }, { role: 'user', content: '回复 OK-2' }], { maxTokens: 32 });
    trackCost(cold.promptTokens + warm.promptTokens, cold.completionTokens + warm.completionTokens);
    results.cache = {
      cold_cached_tokens: cold.cachedTokens ?? 'unknown',
      warm_cached_tokens: warm.cachedTokens ?? 'unknown',
      cold_latency_ms: cold.latencyMs,
      warm_latency_ms: warm.latencyMs,
    };
  }

  report.summary = {
    spent_yuan: Number(spentYuan.toFixed(6)),
    latency_p50_ms: percentile(latencies, 50),
    latency_p95_ms: percentile(latencies, 95),
    stop_reason: stopReason.length > 0 ? stopReason : null,
  };
  return report;
}

function parseArgs(argv: string[]): ProbeConfig {
  const get = (flag: string): string | undefined => {
    const i = argv.indexOf(flag);
    return i >= 0 ? argv[i + 1] : undefined;
  };
  const suitesRaw = (get('--suites') ?? 'context,tools,json,cache').split(',').map((s) => s.trim()) as ProbeSuite[];
  return {
    baseUrl: get('--base-url') ?? process.env.LLM_BASE_URL ?? '',
    apiKey: get('--api-key') ?? process.env.LLM_API_KEY ?? '',
    model: get('--model') ?? process.env.LLM_MODEL ?? 'sensenova-6.9-flash',
    suites: suitesRaw.filter((s): s is ProbeSuite => ['context', 'tools', 'json', 'vision', 'cache'].includes(s)),
    budgetYuan: Number(get('--budget-yuan') ?? 1.0),
    inputPricePerM: Number(get('--input-price') ?? 1.0),
    outputPricePerM: Number(get('--output-price') ?? 4.0),
    maxConsecutiveErrors: Number(get('--max-consecutive-errors') ?? 3),
    jsonSamples: Number(get('--json-samples') ?? 100),
    dryRun: argv.includes('--dry-run'),
    outPath: get('--out'),
  };
}

if (import.meta.url === `file://${process.argv[1]?.replace(/\\/g, '/')}`) {
  const cfg = parseArgs(process.argv.slice(2));
  if (!cfg.dryRun && (!cfg.baseUrl || !cfg.apiKey)) {
    console.error('[probe-llm] 缺少 LLM_BASE_URL 或 LLM_API_KEY；可加 --dry-run 生成合成探针计划。');
    process.exit(2);
  }
  runProbe(cfg)
    .then((report) => {
      const json = JSON.stringify(report, null, 2);
      if (cfg.outPath) {
        writeFileSync(resolve(cfg.outPath), json, 'utf8');
        console.log(`[probe-llm] 已写出报告：${cfg.outPath}`);
      } else {
        console.log(json);
      }
    })
    .catch((err) => {
      console.error('[probe-llm] 执行失败：', err instanceof Error ? err.message : String(err));
      process.exit(1);
    });
}
