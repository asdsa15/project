/**
 * v1.8.1 快递单号/取件短信解析（纯函数，零依赖）：
 *  - 从菜鸟驿站 / 丰巢 / 妈妈驿站 / 快递柜等中文取件短信中提取：快递单号、快递公司、取件码、驿站/柜位置；
 *  - 供 POST /api/packages/parse-sms 与 POST /api/packages/track（从物流轨迹文本检测取件码）共用。
 */

export type ParsedPickupSms = {
  tracking_no: string | null;
  carrier: string | null;
  pickup_code: string | null;
  pickup_station: string | null;
};

const CARRIER_KEYWORDS: Array<[RegExp, string]> = [
  [/顺丰/, '顺丰'],
  [/中通/, '中通'],
  [/圆通/, '圆通'],
  [/申通/, '申通'],
  [/韵达/, '韵达'],
  [/极兔/, '极兔'],
  [/京东/, '京东'],
  [/邮政|EMS|中国邮政/i, '邮政'],
  [/德邦/, '德邦'],
  [/菜鸟/, '菜鸟'],
];

const PREFIX_TO_CARRIER: Record<string, string> = {
  SF: '顺丰',
  JD: '京东',
  JDX: '京东',
  JDVA: '京东',
  YT: '圆通',
  ST: '申通',
  JT: '极兔',
  YD: '韵达',
  ZTO: '中通',
  ZJS: '中通',
  EMS: '邮政',
  EY: '邮政',
  DP: '德邦',
  DBL: '德邦',
  CN: '菜鸟',
};

/** 由单号前缀 / 文本关键词推断快递公司（顺丰/中通/圆通/申通/韵达/极兔/京东/邮政/德邦/菜鸟） */
export function guessCarrier(text: string, trackingNo?: string | null): string | null {
  const no = (trackingNo ?? '').trim();
  if (no) {
    const pm = /^([A-Za-z]{2,4})\d{6,}/.exec(no);
    if (pm && pm[1]) {
      const c = PREFIX_TO_CARRIER[pm[1].toUpperCase()];
      if (c) return c;
    }
  }
  const raw = String(text ?? '');
  // 文本里出现带前缀的单号（优先级高于泛关键词）
  const pref = /\b(SF|JDX|JDVA|JD|YT|ST|JT|YD|ZTO|ZJS|EMS|EY|DP|DBL|CN)[A-Za-z0-9]{6,}\b/i.exec(raw);
  if (pref && pref[1]) {
    const c = PREFIX_TO_CARRIER[pref[1].toUpperCase()];
    if (c) return c;
  }
  for (const [re, name] of CARRIER_KEYWORDS) {
    if (re.test(raw)) return name;
  }
  // 纯数字单号前缀规则：75/78/73 中通，77 申通，43/46 韵达，10/11/12/98 邮政
  if (no && /^\d{10,20}$/.test(no)) {
    if (/^(75|78|73)/.test(no)) return '中通';
    if (/^77/.test(no)) return '申通';
    if (/^(43|46)/.test(no)) return '韵达';
    if (/^(10|11|12|98)/.test(no)) return '邮政';
  }
  return null;
}

/** 提取快递单号（关键字优先 → 带字母前缀 → 长数字；避开手机号/取件码） */
export function extractTrackingNo(text: string): string | null {
  const raw = String(text ?? '');
  const kw =
    /(?:运单号|快递单号|物流单号|包裹号|单号)\s*(?:为|是|[:：])?\s*([A-Za-z0-9]{8,24})/.exec(raw) ??
    /(?:运单号|快递单号|物流单号|包裹号|单号)[^A-Za-z0-9]{0,6}([A-Za-z0-9]{8,24})/.exec(raw);
  if (kw && kw[1]) {
    const candidate = kw[1];
    if (!/^\d{6,8}$/.test(candidate)) return candidate;
  }
  const pref = /\b((?:SF|JDX|JDVA|JD|YT|ST|JT|YD|ZTO|ZJS|EMS|EY|DP|DBL|CN)\d{6,22})\b/i.exec(raw);
  if (pref && pref[1]) return pref[1];
  const alnum = /\b([A-Za-z]{2,4}\d{8,20})\b/.exec(raw);
  if (alnum && alnum[1]) return alnum[1];
  // 长数字（10-20 位），排除 11 位手机号与取件码短数字
  const digitRe = /\b(\d{10,20})\b/g;
  let m: RegExpExecArray | null;
  while ((m = digitRe.exec(raw)) !== null) {
    const d = m[1]!;
    if (/^1[3-9]\d{9}$/.test(d)) continue; // 手机号
    return d;
  }
  return null;
}

const GENERIC_STATIONS = new Set([
  '驿站',
  '菜鸟驿站',
  '菜鸟',
  '丰巢',
  '丰巢快递柜',
  '快递柜',
  '快递驿站',
  '妈妈驿站',
  '兔喜',
  '快递',
]);

/** 提取取件码：取件码/凭码/取货码关键字 → X-X-XXXX 结构 → 6-8 位数字（需靠近关键词） */
export function extractPickupCode(text: string): string | null {
  const raw = String(text ?? '');
  const kw =
    /(?:取件码|取货码|凭码|取件密码|开柜码|密码)\s*(?:为|是|[:：])?\s*([A-Za-z0-9]{1,12}(?:\s*-\s*[A-Za-z0-9]{1,6}){0,3})/i.exec(raw);
  if (kw && kw[1]) {
    const code = kw[1].replace(/\s+/g, '');
    if (code.length >= 3 && !/^\d{10,}$/.test(code)) return code;
  }
  const structured = /\b(\d{1,2}-\d{1,2}-\d{3,4})\b/.exec(raw);
  if (structured && structured[1]) return structured[1];
  const near = /(?:取件码|取货码|凭码|取件|柜)[^0-9A-Za-z]{0,10}(\d{6,8})\b/.exec(raw);
  if (near && near[1]) return near[1];
  return null;
}

function cleanStationToken(token: string): string {
  let s = token.trim();
  s = s.replace(/^(您的|您|请|包裹|快递|已|到达|到|送至|送|存放至|存放在|存入|存至|位于|在|凭|取件码|取件|自提|至|达)+/g, '');
  s = s.replace(/[。.!！,，;；:：]+$/g, '').trim();
  return s;
}

/** 提取驿站/快递柜位置（请到...取件 / 已到...驿站 / 【...驿站】 / token 兜底） */
export function extractPickupStation(text: string): string | null {
  const raw = String(text ?? '');
  const patterns: RegExp[] = [
    /请到\s*([^\s，。,.!！]{2,40}?)\s*(?:取件|自提|领取|拿件|拿)/,
    /(?:已到|已到达|到达|已存至|已存入|存放在|存放至|已放至|放至|送至|送到|位于|放在)\s*([^\s，。,.!！]{2,36}?(?:丰巢快递柜|快递柜|菜鸟驿站|妈妈驿站|驿站|丰巢|快递点|兔喜|超市|便利店|门卫|物业|柜))/,
  ];
  for (const re of patterns) {
    const m = re.exec(raw);
    if (m && m[1]) {
      const station = cleanStationToken(m[1]);
      if (station.length >= 2 && !GENERIC_STATIONS.has(station)) return station;
    }
  }
  // 【...】 中的具体驿站/柜名称
  const bracketRe = /【([^】]{2,40})】/g;
  let bm: RegExpExecArray | null;
  while ((bm = bracketRe.exec(raw)) !== null) {
    const content = bm[1]!.trim();
    if (!/(驿站|丰巢|快递柜|柜|快递点|妈妈驿站|兔喜|超市|便利店)/.test(content)) continue;
    if (GENERIC_STATIONS.has(content)) continue;
    return content;
  }
  // token 兜底：找包含驿站/柜等关键词的片段
  const tokens = raw.split(/[，。,.!！？?；;：:\s"“”【】\[\]()（）]+/).filter(Boolean);
  for (const token of tokens) {
    if (!/(驿站|丰巢|快递柜|快递点|妈妈驿站|兔喜|超市|便利店|门卫|物业)/.test(token)) continue;
    const station = cleanStationToken(token);
    if (station.length >= 2 && !GENERIC_STATIONS.has(station)) return station;
  }
  return null;
}

/** 解析中文取件短信：单号 / 快递公司 / 取件码 / 驿站位置（缺失字段为 null） */
export function parsePickupSms(text: string): ParsedPickupSms {
  const raw = String(text ?? '');
  const trackingNo = extractTrackingNo(raw);
  const carrier = guessCarrier(raw, trackingNo);
  const pickupCode = extractPickupCode(raw);
  const pickupStation = extractPickupStation(raw);
  return {
    tracking_no: trackingNo,
    carrier,
    pickup_code: pickupCode,
    pickup_station: pickupStation,
  };
}
