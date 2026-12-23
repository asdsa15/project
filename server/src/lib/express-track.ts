/**
 * 快递物流查询服务：
 *  - 优先使用阿里云市场「快递查询 V2」（POST /express/query-v2，APPCODE 鉴权，x-www-form-urlencoded）
 *  - 未配置 EXPRESS_API_APPCODE 时回退旧版 kuaidi100 网页抓取接口
 */

export type ExpressStatus = 'in_transit' | 'pickup' | 'delivered';

export interface ExpressTraceItem {
  time: string;
  context: string;
}

export interface ExpressTrackParams {
  trackingNo: string;
  mobile?: string;
  expressCode?: string;
  sort?: 'asc' | 'desc';
}

export interface ExpressTrackConfig {
  appCode?: string;
  apiUrl?: string;
  timeoutMs?: number;
  fetchImpl?: typeof fetch;
}

export interface ExpressTrackResult {
  com_code: string;
  carrier: string;
  status: ExpressStatus;
  latest_info: string;
  traces: ExpressTraceItem[];
  source: 'alicloud' | 'kuaidi100';
  logistics_status?: string;
  logistics_status_desc?: string;
  courier?: string;
  courier_phone?: string;
  api_code?: number;
  admin_alert?: string;
}

export interface ExpressApiHealth {
  configured: boolean;
  quota_exhausted: boolean;
  total_calls: number;
  alicloud_calls: number;
  fallback_calls: number;
  error_calls: number;
  last_error: string | null;
  last_error_at: string | null;
  last_success_at: string | null;
}

const expressHealthState = {
  quotaExhausted: false,
  totalCalls: 0,
  alicloudCalls: 0,
  fallbackCalls: 0,
  errorCalls: 0,
  lastError: null as string | null,
  lastErrorAt: null as string | null,
  lastSuccessAt: null as string | null,
};

export function getExpressApiHealth(appCode?: string): ExpressApiHealth {
  return {
    configured: Boolean((appCode ?? process.env['EXPRESS_API_APPCODE'] ?? '').trim()),
    quota_exhausted: expressHealthState.quotaExhausted,
    total_calls: expressHealthState.totalCalls,
    alicloud_calls: expressHealthState.alicloudCalls,
    fallback_calls: expressHealthState.fallbackCalls,
    error_calls: expressHealthState.errorCalls,
    last_error: expressHealthState.lastError,
    last_error_at: expressHealthState.lastErrorAt,
    last_success_at: expressHealthState.lastSuccessAt,
  };
}

interface AlicloudTraceDetail {
  time?: number | string;
  logisticsStatus?: string;
  subLogisticsStatus?: string;
  desc?: string;
  areaCode?: string;
  areaName?: string;
}

interface AlicloudExpressResponse {
  code?: number;
  msg?: string;
  taskNo?: string;
  data?: {
    expressCode?: string;
    expressCompanyName?: string;
    expressCompanyLogo?: string;
    number?: string;
    logisticsStatus?: string;
    logisticsStatusDesc?: string;
    theLastMessage?: string;
    theLastTime?: string;
    takeTime?: string;
    courier?: string;
    courierPhone?: string;
    logisticsTraceDetails?: AlicloudTraceDetail[];
  };
}

const DEFAULT_ALICLOUD_URL = 'https://jmexpresv2.market.alicloudapi.com/express/query-v2';

const KUAIDI100_COM_NAMES: Record<string, string> = {
  shunfeng: '顺丰速运',
  zhongtong: '中通快递',
  yuantong: '圆通速递',
  yunda: '韵达快递',
  shentong: '申通快递',
  jtexpress: '极兔速递',
  jd: '京东物流',
  ems: '邮政EMS',
  youzhengguonei: '中国邮政',
  debangwuliu: '德邦快递',
  cainiao: '菜鸟速递',
};

/** 将毫秒时间戳或时间字符串格式化为 Asia/Shanghai 的 YYYY-MM-DD HH:mm:ss */
export function formatTraceTime(raw: number | string | undefined): string {
  if (raw === undefined || raw === null || raw === '') return '';
  if (typeof raw === 'string') {
    const trimmed = raw.trim();
    if (/^\d{10,13}$/.test(trimmed)) {
      return formatTraceTime(Number(trimmed));
    }
    return trimmed;
  }
  if (!Number.isFinite(raw) || raw <= 0) return '';
  const ms = raw < 1e12 ? raw * 1000 : raw;
  const d = new Date(ms + 8 * 3600_000);
  if (Number.isNaN(d.getTime())) return '';
  const pad = (n: number) => String(n).padStart(2, '0');
  return (
    `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ` +
    `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}`
  );
}

/** 物流状态单调等级：in_transit(0) < pickup(1) < delivered(2) */
const EXPRESS_STATUS_RANK: Record<ExpressStatus, number> = {
  in_transit: 0,
  pickup: 1,
  delivered: 2,
};

/** 合并本地与远端物流状态：只进不退；若已有取件码/驿站信号至少为 pickup。 */
export function mergeExpressStatus(
  current: string | null | undefined,
  incoming: ExpressStatus,
  hasPickupSignal = false,
): ExpressStatus {
  const norm = (current ?? '').trim() as ExpressStatus;
  const base: ExpressStatus = norm in EXPRESS_STATUS_RANK ? norm : 'in_transit';
  let next: ExpressStatus =
    EXPRESS_STATUS_RANK[incoming] >= EXPRESS_STATUS_RANK[base] ? incoming : base;
  if (hasPickupSignal && EXPRESS_STATUS_RANK[next] < EXPRESS_STATUS_RANK.pickup) {
    next = 'pickup';
  }
  return next;
}

/** 根据物流状态码和最新描述文本映射为项目统一的三态：in_transit / pickup / delivered */
export function mapLogisticsStatus(
  logisticsStatus: string | undefined,
  logisticsStatusDesc: string | undefined,
  latestText: string,
): ExpressStatus {
  const code = (logisticsStatus ?? '').trim().toUpperCase();
  const combined = `${logisticsStatusDesc ?? ''} ${latestText}`;
  if (code === 'SIGN' || code === 'DELIVERED' || /已签收|签收人|妥投/.test(combined)) {
    return 'delivered';
  }
  if (
    code === 'WAIT_PICKUP' ||
    code === 'ARRIVED' ||
    code === 'TO_PICKUP' ||
    code === 'IN_STATION' ||
    code === 'PUT_IN_CABINET' ||
    code === 'PICKUP' ||
    /已入柜|已放入|请取件|待取件|已到达.*驿站|到达.*驿站|已到站|到站|包裹已到|已存入|快递柜|代收点|自提|菜鸟驿站|妈妈驿站|兔喜|丰巢|近邻宝|凭取件码/.test(combined)
  ) {
    return 'pickup';
  }
  return 'in_transit';
}

function getNumericTime(raw: number | string | undefined): number {
  if (typeof raw === 'number' && Number.isFinite(raw)) return raw < 1e12 ? raw * 1000 : raw;
  if (typeof raw === 'string') {
    if (/^\d{10,13}$/.test(raw.trim())) {
      const n = Number(raw.trim());
      return n < 1e12 ? n * 1000 : n;
    }
    const parsed = Date.parse(raw);
    return Number.isNaN(parsed) ? 0 : parsed;
  }
  return 0;
}

/** 调用阿里云市场「快递查询 V2」 */
export async function queryAlicloudExpress(
  params: ExpressTrackParams,
  cfg: ExpressTrackConfig,
): Promise<ExpressTrackResult> {
  const appCode = (cfg.appCode ?? '').trim();
  if (!appCode) {
    throw new Error('EXPRESS_API_APPCODE is not configured');
  }
  const url = (cfg.apiUrl ?? '').trim() || DEFAULT_ALICLOUD_URL;
  const timeoutMs = cfg.timeoutMs ?? 8000;
  const fetchFn = cfg.fetchImpl ?? fetch;

  const form = new URLSearchParams();
  form.set('number', params.trackingNo.trim());
  if (params.mobile && params.mobile.trim()) {
    form.set('mobile', params.mobile.trim());
  }
  if (params.expressCode && params.expressCode.trim()) {
    form.set('expressCode', params.expressCode.trim());
  }
  if (params.sort) {
    form.set('sort', params.sort);
  }

  const res = await fetchFn(url, {
    method: 'POST',
    headers: {
      Authorization: `APPCODE ${appCode}`,
      'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
    },
    body: form.toString(),
    signal: AbortSignal.timeout(timeoutMs),
  });

  if (res.status === 401 || res.status === 403) {
    const alertMsg = '阿里云快递接口认证失败或试用额度已用完，请管理员检查 APPCODE 或套餐余量';
    expressHealthState.quotaExhausted = true;
    expressHealthState.errorCalls += 1;
    expressHealthState.lastError = `HTTP ${res.status}: ${alertMsg}`;
    expressHealthState.lastErrorAt = new Date().toISOString();
    return {
      com_code: '',
      carrier: '',
      status: 'in_transit',
      latest_info: alertMsg,
      traces: [],
      source: 'alicloud',
      api_code: res.status,
      admin_alert: alertMsg,
    };
  }

  const json = (await res.json()) as AlicloudExpressResponse;
  if (json.code !== 200 || !json.data) {
    expressHealthState.quotaExhausted = false;
    expressHealthState.errorCalls += 1;
    expressHealthState.lastError = json.msg?.trim() || `code=${json.code ?? res.status}`;
    expressHealthState.lastErrorAt = new Date().toISOString();
    return {
      com_code: '',
      carrier: '',
      status: 'in_transit',
      latest_info: json.msg?.trim() || `未查询到快递物流数据（code=${json.code ?? res.status}）`,
      traces: [],
      source: 'alicloud',
      ...(typeof json.code === 'number' ? { api_code: json.code } : {}),
    };
  }
  expressHealthState.quotaExhausted = false;
  expressHealthState.lastSuccessAt = new Date().toISOString();

  const data = json.data;
  const details = Array.isArray(data.logisticsTraceDetails) ? [...data.logisticsTraceDetails] : [];
  // 统一按时间倒序排列，确保 traces[0] 为最新节点
  details.sort((a, b) => getNumericTime(b.time) - getNumericTime(a.time));

  const traces: ExpressTraceItem[] = details
    .map((d) => ({
      time: formatTraceTime(d.time),
      context: (d.desc ?? '').trim(),
    }))
    .filter((t) => t.time || t.context);

  const latestFromTrace = traces[0] ? `${traces[0].time} ${traces[0].context}`.trim() : '';
  const latestFromSummary = `${(data.theLastTime ?? '').trim()} ${(data.theLastMessage ?? '').trim()}`.trim();
  const latestInfo = latestFromTrace || latestFromSummary || '暂无物流轨迹明细';
  const status = mapLogisticsStatus(data.logisticsStatus, data.logisticsStatusDesc, latestInfo);

  return {
    com_code: (data.expressCode ?? '').trim(),
    carrier: (data.expressCompanyName ?? '').trim(),
    status,
    latest_info: latestInfo,
    traces: traces.slice(0, 20),
    source: 'alicloud',
    ...(data.logisticsStatus ? { logistics_status: data.logisticsStatus } : {}),
    ...(data.logisticsStatusDesc ? { logistics_status_desc: data.logisticsStatusDesc } : {}),
    ...(data.courier ? { courier: data.courier } : {}),
    ...(data.courierPhone ? { courier_phone: data.courierPhone } : {}),
  };
}

/** 旧版 kuaidi100 网页抓取兜底（未配置 APPCODE 时使用） */
export async function queryKuaidi100Fallback(
  params: ExpressTrackParams,
  fetchFn: typeof fetch = fetch,
): Promise<ExpressTrackResult> {
  const no = params.trackingNo.trim();
  const phoneTail = (params.mobile ?? '').trim();
  let comCode = '';
  let carrierName = '';
  let latestInfo = '';
  let status: ExpressStatus = 'in_transit';
  let traces: ExpressTraceItem[] = [];

  try {
    const autoRes = await fetchFn(
      `https://www.kuaidi100.com/autonumber/autoComNum?text=${encodeURIComponent(no)}`,
      { headers: { 'User-Agent': 'Mozilla/5.0' }, signal: AbortSignal.timeout(6000) },
    );
    if (autoRes.ok) {
      const autoJson = (await autoRes.json()) as { auto?: Array<{ comCode?: string }> };
      comCode = autoJson.auto?.[0]?.comCode ?? '';
      carrierName = KUAIDI100_COM_NAMES[comCode] ?? comCode;
    }
  } catch {
    // 忽略识别超时
  }

  if (comCode) {
    try {
      const phoneParam = phoneTail ? `&phone=${encodeURIComponent(phoneTail)}` : '';
      const qRes = await fetchFn(
        `https://www.kuaidi100.com/query?type=${encodeURIComponent(comCode)}&postid=${encodeURIComponent(no)}${phoneParam}`,
        {
          headers: { 'User-Agent': 'Mozilla/5.0', Referer: 'https://www.kuaidi100.com/' },
          signal: AbortSignal.timeout(7000),
        },
      );
      if (qRes.ok) {
        const qJson = (await qRes.json()) as {
          state?: string;
          data?: Array<{ ftime?: string; time?: string; context?: string }>;
        };
        if (Array.isArray(qJson.data) && qJson.data.length > 0) {
          traces = qJson.data.slice(0, 6).map((d) => ({
            time: d.ftime ?? d.time ?? '',
            context: d.context ?? '',
          }));
          latestInfo = `${traces[0]!.time} ${traces[0]!.context}`.trim();
          const txt = traces[0]!.context;
          if (qJson.state === '3' || /已签收|签收人/.test(txt)) {
            status = 'delivered';
          } else if (/已入柜|已放入|请取件|待取件|已到达.*驿站|已存入/.test(txt)) {
            status = 'pickup';
          }
        }
      }
    } catch {
      // 忽略查询风控或超时
    }
  }

  if (!latestInfo) {
    latestInfo = carrierName
      ? `已识别为「${carrierName}」（部分快递需手机号验证，可点击外部链接查详情）`
      : '暂未匹配到公开轨迹，可点击下方外部链接直接查询';
  }

  return {
    com_code: comCode,
    carrier: carrierName,
    status,
    latest_info: latestInfo,
    traces,
    source: 'kuaidi100',
  };
}

/** 统一快递查询入口：优先阿里云市场 API，未配置 APPCODE 或网络异常时兜底 */
export async function trackExpress(
  params: ExpressTrackParams,
  cfg: ExpressTrackConfig,
): Promise<ExpressTrackResult> {
  expressHealthState.totalCalls += 1;
  if (cfg.appCode && cfg.appCode.trim()) {
    expressHealthState.alicloudCalls += 1;
    try {
      return await queryAlicloudExpress(params, cfg);
    } catch (err) {
      expressHealthState.errorCalls += 1;
      expressHealthState.lastError = err instanceof Error ? err.message : '请求超时或网络异常';
      expressHealthState.lastErrorAt = new Date().toISOString();
      return {
        com_code: '',
        carrier: '',
        status: 'in_transit',
        latest_info: '快递查询服务暂时超时或不可用，请稍后重试或点击外部链接查询',
        traces: [],
        source: 'alicloud',
      };
    }
  }
  expressHealthState.fallbackCalls += 1;
  return queryKuaidi100Fallback(params, cfg.fetchImpl);
}
