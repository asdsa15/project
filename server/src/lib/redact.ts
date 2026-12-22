/**
 * 日志 / 遥测 / 告警脱敏工具（v1.6 §13.4 V7）
 * ---------------------------------------------------------------------------
 * 目标：日历订阅（/api/export/ics）、仪表盘（/dashboard）等允许 `?token=` 查询参数的入口，
 * 在请求日志、异常摘要、指标标签、错误上报中都不能留下令牌原值；同时兜底清理常见凭据形态。
 *
 * 只做字符串级替换，不解析业务数据；宁可多遮盖，不影响业务响应本身。
 */

/** 视为敏感的查询参数名（小写比较） */
const SENSITIVE_QUERY_KEYS = new Set([
  'token',
  'api_key',
  'apikey',
  'api-key',
  'access_token',
  'accesstoken',
  'auth',
  'password',
  'passwd',
  'secret',
  'key',
  'sig',
  'signature',
]);

const REDACTED = '[REDACTED]';

/**
 * 清理 URL 查询串里的敏感参数值（保留路径与其它参数，便于排障）。
 * 例：`/api/export/ics?token=lof_xxx&member=m1` → `/api/export/ics?token=[REDACTED]&member=m1`
 */
export function scrubUrl(url: string | undefined | null): string {
  if (!url) return '';
  const q = url.indexOf('?');
  if (q === -1) return url;
  const path = url.slice(0, q);
  const rest = url.slice(q + 1);
  const hashIdx = rest.indexOf('#');
  const query = hashIdx === -1 ? rest : rest.slice(0, hashIdx);
  const hash = hashIdx === -1 ? '' : rest.slice(hashIdx);
  if (!query) return url;
  const parts = query.split('&').map((pair) => {
    if (!pair) return pair;
    const eq = pair.indexOf('=');
    const rawKey = eq === -1 ? pair : pair.slice(0, eq);
    let key = rawKey;
    try {
      key = decodeURIComponent(rawKey);
    } catch {
      /* 非法编码按原样比较 */
    }
    if (SENSITIVE_QUERY_KEYS.has(key.toLowerCase())) return `${rawKey}=${REDACTED}`;
    return pair;
  });
  return `${path}?${parts.join('&')}${hash}`;
}

/**
 * 清理自由文本中的凭据：`token=...`、`api_key=...`、Bearer 令牌、URL 中的 user:pass@。
 * 用于异常消息 / 堆栈摘要 / 告警与遥测字段；并截断到 maxLength。
 */
export function scrubText(input: unknown, maxLength = 1000): string {
  if (input === undefined || input === null) return '';
  let text = typeof input === 'string' ? input : input instanceof Error ? input.message : String(input);
  text = text.replace(
    /\b(token|api[_-]?key|access[_-]?token|refresh[_-]?token|password|passwd|secret|auth)\s*=\s*([^&\s"'<>]+)/gi,
    (_m, k: string) => `${k}=${REDACTED}`,
  );
  text = text.replace(/\b(Bearer\s+)[A-Za-z0-9._~+/=-]{6,}/gi, `$1${REDACTED}`);
  text = text.replace(/(https?:\/\/)([^/\s:@]+):([^/\s@]+)@/gi, `$1$2:${REDACTED}@`);
  // 常见 LifeOS API Key 形态（lof_ 开头）
  text = text.replace(/\blof_[A-Za-z0-9_-]{8,}\b/g, REDACTED);
  if (maxLength > 0 && text.length > maxLength) text = `${text.slice(0, maxLength)}…`;
  return text;
}

/** 抹掉 URL 中可能携带的密钥（webhook/ntfy 路径或查询串），只保留协议+主机 */
export function maskSecretUrl(url: string | undefined | null): string {
  if (!url) return '';
  try {
    const u = new URL(url);
    return `${u.protocol}//${u.host}${u.pathname && u.pathname !== '/' ? '/…' : ''}`;
  } catch {
    return scrubText(url, 60);
  }
}
