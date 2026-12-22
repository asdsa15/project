/**
 * 密钥脱敏工具：所有对外视图 / 探测错误 / 调用错误在离开模型层前都要经过这里，
 * 保证完整 API key 不会出现在管理接口、审计、日志或错误消息里。
 */

/** 脱敏展示 key：不暴露前缀主体，只保留最后 4 位（过长才保留）；空 key 返回空串 */
export function maskKey(key: string | undefined | null): string {
  const value = (key ?? '').trim();
  if (!value) return '';
  if (value.length < 12) return '****';
  return `****${value.slice(-4)}`;
}

/** 过滤文本中可能出现的密钥：显式 secret 列表 + Authorization Bearer + sk-* 形态 */
export function redactSecrets(text: string, secrets: Array<string | undefined | null> = []): string {
  let out = String(text ?? '');
  for (const secret of secrets) {
    const s = (secret ?? '').trim();
    if (s.length >= 4) out = out.split(s).join('[REDACTED]');
  }
  out = out.replace(/Bearer\s+[A-Za-z0-9._~+/=-]+/gi, 'Bearer [REDACTED]');
  out = out.replace(/\bsk-[A-Za-z0-9_-]{6,}\b/g, 'sk-***');
  out = out.replace(/\bgsk_[A-Za-z0-9_-]{6,}\b/g, 'gsk_***');
  out = out.replace(/\bAIza[A-Za-z0-9_-]{10,}\b/g, 'AIza***');
  return out;
}

/** base_url 脱敏：去掉 userinfo（user:pass@）与常见敏感查询参数，仅保留协议/主机/路径 */
export function redactUrl(raw: string | undefined | null): string {
  const value = (raw ?? '').trim();
  if (!value) return '';
  try {
    const url = new URL(value);
    url.username = '';
    url.password = '';
    for (const key of [...url.searchParams.keys()]) {
      if (/key|token|secret|auth|password|sign/i.test(key)) url.searchParams.set(key, '***');
    }
    return url.toString().replace(/\/+$/, '');
  } catch {
    // 非法 URL：去掉 query 片段与可能的 userinfo，避免把凭据回显到管理端
    const noQuery = value.split(/[?#]/)[0] ?? '';
    return noQuery.replace(/\/\/[^/@]+@/, '//');
  }
}

/** 判断任意对象经 JSON 序列化后是否会包含给定密钥明文（测试辅助） */
export function objectLeaksSecret(value: unknown, secrets: string[]): boolean {
  const text = JSON.stringify(value) ?? '';
  return secrets.some((s) => s.length >= 4 && text.includes(s));
}
