/**
 * §10.2 S4 垂类来源注册表（元数据 + 安全抓取约束，不编造接口）。
 *
 * 复用现有天气 / 油价模块；汇率 / 快递 / 学术 / 政策法规 / 药品等未配置授权来源时
 * 明确标记 manual_only / unverified，绝不伪装成实时已核实来源。
 */
import { env } from '../config.js';
import { fetchSafeText, isSafePublicUrl } from './search-providers.js';

export type VerticalAuthorization = 'public' | 'env_key' | 'authorized_account' | 'manual';
export type VerticalVerification = 'verified' | 'unverified' | 'manual_only' | 'disabled';
export type VerticalStatus = 'available' | 'degraded_capable' | 'unverified' | 'manual_only' | 'disabled';

export type VerticalSourceMeta = {
  id: string;
  name: string;
  category: string;
  provider: string;
  module: string;
  authorization: VerticalAuthorization;
  cost_note: string;
  refresh_interval_min: number;
  cache_ttl_min: number;
  expire_policy: string;
  configured: boolean;
  verified: boolean;
  verification_status: VerticalVerification;
  status: VerticalStatus;
  note: string;
};

function fxConfigured(): boolean {
  return Boolean((env.FX_API_URL ?? '').trim());
}

function expressConfigured(): boolean {
  return Boolean((env.EXPRESS_API_APPCODE ?? '').trim());
}

export function listVerticalSources(): VerticalSourceMeta[] {
  const fx = fxConfigured();
  const express = expressConfigured();
  return [
    {
      id: 'weather',
      name: '天气',
      category: 'weather',
      provider: 'Open-Meteo（首选）+ wttr.in（降级）',
      module: 'src/lib/briefing-sources.ts',
      authorization: 'public',
      cost_note: '免费公网接口；无 Key',
      refresh_interval_min: 30,
      cache_ttl_min: 20,
      expire_policy: '数值预报含生成时刻 fetched_at/valid_at；降级 wttr.in 标 degraded=true',
      configured: true,
      verified: true,
      verification_status: 'verified',
      status: 'degraded_capable',
      note: '已接入现有天气模块；降级时界面必须标注 degraded',
    },
    {
      id: 'oil',
      name: '油价',
      category: 'finance_energy',
      provider: '奇游油价网 / 油价查 / 小熊油耗（实时）+ 内置静态兜底',
      module: 'src/lib/oil-price.ts',
      authorization: 'public',
      cost_note: '免费公网页面；无 Key',
      refresh_interval_min: 60,
      cache_ttl_min: 30,
      expire_policy: '解析页面 updated_at；静态兜底 stale=true 必须标注非实时',
      configured: true,
      verified: true,
      verification_status: 'verified',
      status: 'degraded_capable',
      note: '已接入现有油价模块；静态兜底不可当作实时价',
    },
    {
      id: 'fx',
      name: '汇率',
      category: 'finance',
      provider: fx ? '环境变量配置（FX_API_URL）' : '未配置',
      module: 'src/lib/vertical-sources.ts',
      authorization: (env.FX_API_KEY ?? '').trim() ? 'env_key' : fx ? 'public' : 'manual',
      cost_note: fx ? '由 FX_API_URL 配置来源决定；未核验前不承诺实时' : '无授权来源：仅手动记录，以银行/官方牌价为准',
      refresh_interval_min: 60,
      cache_ttl_min: 30,
      expire_policy: '未配置时不提供汇率数据，仅显示手动记录入口',
      configured: fx,
      verified: false,
      verification_status: fx ? 'unverified' : 'manual_only',
      status: fx ? 'unverified' : 'manual_only',
      note: fx ? '已配置端点，但未经人工核验前一律标 unverified，不用于交易决策' : '未配置汇率来源：仅手动记录；以银行/官方渠道为准',
    },
    {
      id: 'express',
      name: '快递',
      category: 'express',
      provider: express ? '阿里云市场快递查询 V2（已配置）' : '手动登记 / 面单识别导入（packages）',
      module: express ? 'src/lib/express-track.ts' : 'src/lib/recognize.ts',
      authorization: express ? 'env_key' : 'manual',
      cost_note: express ? '已配置 EXPRESS_API_APPCODE，按次计费；已签收单号默认跳过重查' : '未配置授权物流查询 API：仅手动/识别导入或 kuaidi100 回退',
      refresh_interval_min: express ? 60 : 0,
      cache_ttl_min: express ? 10 : 0,
      expire_policy: express ? '在途轨迹内存缓存 10 分钟；已签收（delivered）默认直接读库不再重复计费' : '手动登记时间即记录时间；无自动刷新',
      configured: express,
      verified: express,
      verification_status: express ? 'verified' : 'manual_only',
      status: express ? 'degraded_capable' : 'manual_only',
      note: express ? '已接入阿里云市场快递查询 V2；额度耗尽时仅管理员告警' : '可通过截图识别或授权导入登记包裹；未授权查询源时显示手工记录时间',
    },
    {
      id: 'academic',
      name: '学术',
      category: 'academic',
      provider: '教务导入（/api/import/authorized）/ 手动登记',
      module: 'src/lib/authorized-import.ts',
      authorization: 'authorized_account',
      cost_note: '未接入外部学术数据库 API：仅授权导入/手动',
      refresh_interval_min: 0,
      cache_ttl_min: 0,
      expire_policy: '按导入批次记录来源；无自动过期',
      configured: false,
      verified: false,
      verification_status: 'manual_only',
      status: 'manual_only',
      note: '校园教务、课表与考试通过授权导入（邮件/截图文本/结构化文本）预览后确认写入',
    },
    {
      id: 'policy',
      name: '政策法规',
      category: 'policy',
      provider: '未配置官方来源',
      module: 'src/lib/vertical-sources.ts',
      authorization: 'manual',
      cost_note: '未接入官方发布接口：不承诺实时，以政府/机构官方发布为准',
      refresh_interval_min: 0,
      cache_ttl_min: 0,
      expire_policy: '无自动来源；建议通过官方渠道核实',
      configured: false,
      verified: false,
      verification_status: 'manual_only',
      status: 'manual_only',
      note: '涉及政策/法规问题时只提供检索线索与核实方法，不臆造条款',
    },
    {
      id: 'drugs',
      name: '药品',
      category: 'medical',
      provider: '手动记录（medications）/ 勿作医疗建议',
      module: 'src/lib/vertical-sources.ts',
      authorization: 'manual',
      cost_note: '未接入授权药品数据库：不提供用药推荐',
      refresh_interval_min: 0,
      cache_ttl_min: 0,
      expire_policy: '无自动来源；用药请遵医嘱',
      configured: false,
      verified: false,
      verification_status: 'manual_only',
      status: 'manual_only',
      note: '仅支持手动用药记录与提醒；药品信息请咨询医生或药师',
    },
  ];
}

export function getVerticalSource(id: string): VerticalSourceMeta | undefined {
  return listVerticalSources().find((s) => s.id === id);
}

export type VerticalFetchResult = {
  id: string;
  ok: boolean;
  skipped: boolean;
  status: VerticalStatus;
  verification_status: VerticalVerification;
  items: Array<{ title: string; value: string }>;
  note: string;
  error?: string;
  fetched_at: string;
};

/**
 * 垂类安全抓取：仅对已配置且通过公网安全校验的新端点发起抓取；未配置/未授权一律返回 manual_only/unverified，
 * 不发请求、不编造数据。天气/油价请走现有模块接口（此处只返回模块指引）。
 */
export async function fetchVerticalSource(
  id: string,
  opts: { fetchImpl?: typeof fetch; timeoutMs?: number; nowMs?: number } = {},
): Promise<VerticalFetchResult> {
  const now = new Date(opts.nowMs ?? Date.now()).toISOString();
  const meta = getVerticalSource(id);
  if (!meta) {
    return { id, ok: false, skipped: true, status: 'disabled', verification_status: 'disabled', items: [], note: '未知垂类来源', error: 'unknown_vertical_source', fetched_at: now };
  }
  if (id === 'weather' || id === 'oil') {
    return {
      id,
      ok: false,
      skipped: true,
      status: meta.status,
      verification_status: meta.verification_status,
      items: [],
      note: `请通过现有${meta.name}接口读取（${meta.module}），本适配器不重复抓取`,
      fetched_at: now,
    };
  }
  if (!meta.configured) {
    return { id, ok: false, skipped: true, status: meta.status, verification_status: meta.verification_status, items: [], note: meta.note, fetched_at: now };
  }
  if (id === 'fx') {
    const url = (env.FX_API_URL ?? '').trim();
    if (!url || !isSafePublicUrl(url)) {
      return { id, ok: false, skipped: true, status: 'manual_only', verification_status: 'unverified', items: [], note: meta.note, error: 'unsafe_or_unconfigured_url', fetched_at: now };
    }
    try {
      const text = await fetchSafeText(url, {
        timeoutMs: opts.timeoutMs ?? env.SOURCE_FETCH_TIMEOUT_MS,
        headers: (env.FX_API_KEY ?? '').trim() ? { Authorization: `Bearer ${(env.FX_API_KEY ?? '').trim()}` } : undefined,
        ...(opts.fetchImpl ? { fetchImpl: opts.fetchImpl } : {}),
      });
      const items: Array<{ title: string; value: string }> = [];
      try {
        const json = JSON.parse(text) as unknown;
        if (json && typeof json === 'object' && !Array.isArray(json)) {
          const rec = json as Record<string, unknown>;
          const base = rec.rates && typeof rec.rates === 'object' ? (rec.rates as Record<string, unknown>) : rec;
          for (const [k, v] of Object.entries(base).slice(0, 20)) {
            if (typeof v === 'number' || typeof v === 'string') items.push({ title: k, value: String(v) });
          }
        }
      } catch {
        const firstLine = text.split(/\r?\n/).find((l) => l.trim()) ?? '';
        if (firstLine) items.push({ title: 'raw', value: firstLine.slice(0, 200) });
      }
      return {
        id,
        ok: items.length > 0,
        skipped: false,
        status: 'unverified',
        verification_status: 'unverified',
        items,
        note: '来源由 FX_API_URL 配置但未经人工核验：一律标 unverified，仅供信息参考，以银行/官方牌价为准',
        fetched_at: now,
      };
    } catch (err) {
      return {
        id,
        ok: false,
        skipped: false,
        status: 'unverified',
        verification_status: 'unverified',
        items: [],
        note: meta.note,
        error: err instanceof Error ? err.message.slice(0, 200) : String(err),
        fetched_at: now,
      };
    }
  }
  return { id, ok: false, skipped: true, status: meta.status, verification_status: meta.verification_status, items: [], note: meta.note, fetched_at: now };
}
