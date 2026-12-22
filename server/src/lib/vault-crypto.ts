// LifeOS v1.6 敏感证件/保单字段级加密（服务端持钥）。
//
// 算法：AES-256-GCM，随机 12 字节 IV，16 字节认证 tag，AAD 绑定「版本|记录 id|字段名」。
// 密文信封：lsv1.<keyId>.<iv base64url>.<tag base64url>.<ciphertext base64url>
//
// 密钥来源（环境变量，绝不落库/落日志）：
//   LIFEOS_VAULT_KEY        当前加密密钥；支持 64 位 hex、base64（32 字节）、或任意 >=8 位口令（scrypt 派生）
//   LIFEOS_VAULT_KEY_ID     当前 key id（默认 v1）；密文信封里带 keyId，用于轮换时识别
//   LIFEOS_VAULT_PREVIOUS_KEYS  可选 JSON 对象 {"旧keyId":"旧密钥字符串"}，仅用于解密旧密文
//
// 没有密钥时抛 VaultUnavailableError（路由映射 503），绝不回退明文。
// 本模块不写任何日志；错误信息不包含明文与密钥。

import {
  createCipheriv,
  createDecipheriv,
  randomBytes,
  scryptSync,
  timingSafeEqual,
} from 'node:crypto';

export const VAULT_ENVELOPE_VERSION = 'lsv1';
const IV_BYTES = 12;
const TAG_BYTES = 16;
const KEY_BYTES = 32;
const KEY_ID_RE = /^[A-Za-z0-9_-]{1,32}$/;

export class VaultUnavailableError extends Error {
  readonly code = 'vault_unavailable';
  constructor(message = '服务端未配置证件加密密钥（LIFEOS_VAULT_KEY），该操作不可用') {
    super(message);
    this.name = 'VaultUnavailableError';
  }
}

export class VaultConfigError extends Error {
  readonly code = 'vault_misconfigured';
  constructor(message = '服务端证件加密密钥配置无效') {
    super(message);
    this.name = 'VaultConfigError';
  }
}

export class VaultDecryptError extends Error {
  readonly code = 'vault_decrypt_failed';
  constructor(message = '密文认证失败或格式无效') {
    super(message);
    this.name = 'VaultDecryptError';
  }
}

interface KeyMaterial {
  keyId: string;
  key: Buffer;
}

const derivedCache = new Map<string, Buffer>();

function parseKeyBytes(keyId: string, raw: string): Buffer {
  let s = raw.trim();
  if (!s) throw new VaultConfigError();
  if (s.startsWith('hex:')) s = s.slice(4).trim();
  else if (s.startsWith('base64:')) s = s.slice(7).trim();
  else if (s.startsWith('scrypt:')) s = s.slice(7);

  // 64 位十六进制 → 32 字节
  if (/^[0-9a-fA-F]{64}$/.test(s)) {
    return Buffer.from(s, 'hex');
  }
  // base64（32 字节编码后为 43~44 字符）
  if (s.length >= 43 && s.length <= 44 + 4 && !/\s/.test(s)) {
    try {
      const b = Buffer.from(s, 'base64');
      if (b.length === KEY_BYTES) return b;
    } catch {
      // 继续当口令处理
    }
  }
  // 口令派生（scrypt，固定 per-keyId salt 以便重启后一致；N=16384,r=8,p=1）
  if (s.length < 8) throw new VaultConfigError();
  const cacheKey = `${keyId}\u0000${s}`;
  const cached = derivedCache.get(cacheKey);
  if (cached) return cached;
  const derived = scryptSync(s, `lifeos-vault-key:${keyId}`, KEY_BYTES, {
    N: 16384,
    r: 8,
    p: 1,
    maxmem: 64 * 1024 * 1024,
  });
  derivedCache.set(cacheKey, derived);
  return derived;
}

function normalizeKeyId(raw: string | undefined): string {
  const s = (raw ?? '').trim();
  if (!s) return 'v1';
  if (!KEY_ID_RE.test(s)) throw new VaultConfigError('LIFEOS_VAULT_KEY_ID 只能包含字母/数字/_/-，最长 32 位');
  return s;
}

/** 读取当前密钥环：active + 可选旧密钥。无密钥返回 null。 */
function loadKeyRing(): { active: KeyMaterial; all: Map<string, Buffer> } | null {
  const raw = (process.env.LIFEOS_VAULT_KEY ?? '').trim();
  if (!raw) return null;
  const keyId = normalizeKeyId(process.env.LIFEOS_VAULT_KEY_ID);
  const ring = new Map<string, Buffer>();
  const prevRaw = (process.env.LIFEOS_VAULT_PREVIOUS_KEYS ?? '').trim();
  if (prevRaw) {
    let prev: unknown;
    try {
      prev = JSON.parse(prevRaw);
    } catch {
      throw new VaultConfigError('LIFEOS_VAULT_PREVIOUS_KEYS 必须是 JSON 对象');
    }
    if (!prev || typeof prev !== 'object' || Array.isArray(prev)) {
      throw new VaultConfigError('LIFEOS_VAULT_PREVIOUS_KEYS 必须是 JSON 对象');
    }
    for (const [kid, kval] of Object.entries(prev as Record<string, unknown>)) {
      if (!KEY_ID_RE.test(kid) || typeof kval !== 'string') {
        throw new VaultConfigError('LIFEOS_VAULT_PREVIOUS_KEYS 条目不合法');
      }
      if (kid === keyId) continue;
      ring.set(kid, parseKeyBytes(kid, kval));
    }
  }
  const activeKey = parseKeyBytes(keyId, raw);
  ring.set(keyId, activeKey);
  return { active: { keyId, key: activeKey }, all: ring };
}

/** 当前加密是否可用（供 /status 与路由快速判断）。 */
export function vaultStatus(): { available: boolean; key_id: string | null; cipher: string } {
  try {
    const ring = loadKeyRing();
    return { available: !!ring, key_id: ring ? ring.active.keyId : null, cipher: 'aes-256-gcm' };
  } catch {
    return { available: false, key_id: null, cipher: 'aes-256-gcm' };
  }
}

function buildAad(recordId: string, field: string): Buffer {
  return Buffer.from(`${VAULT_ENVELOPE_VERSION}|${recordId}|${field}`, 'utf8');
}

export interface FieldContext {
  /** 记录 id（如 sd_xxx）；换绑到其他记录会导致认证失败 */
  recordId: string;
  /** 字段名（doc_no / policy_no / note）；换绑到其他字段会导致认证失败 */
  field: string;
}

/** 加密单个字段；无密钥抛 VaultUnavailableError，配置错误抛 VaultConfigError。 */
export function encryptField(plaintext: string, ctx: FieldContext): string {
  if (typeof plaintext !== 'string') throw new TypeError('plaintext must be string');
  const ring = loadKeyRing();
  if (!ring) throw new VaultUnavailableError();
  const iv = randomBytes(IV_BYTES);
  const cipher = createCipheriv('aes-256-gcm', ring.active.key, iv, { authTagLength: TAG_BYTES });
  cipher.setAAD(buildAad(ctx.recordId, ctx.field));
  const ct = Buffer.concat([cipher.update(plaintext, 'utf8'), cipher.final()]);
  const tag = cipher.getAuthTag();
  return [
    VAULT_ENVELOPE_VERSION,
    ring.active.keyId,
    iv.toString('base64url'),
    tag.toString('base64url'),
    ct.toString('base64url'),
  ].join('.');
}

/** 判断字符串是否为本模块生成的密文信封（不校验真伪）。 */
export function isVaultEnvelope(value: unknown): value is string {
  return typeof value === 'string' && value.startsWith(`${VAULT_ENVELOPE_VERSION}.`) && value.split('.').length === 5;
}

/** 解析信封中的 keyId（仅用于排障/轮换，不泄露密钥）。 */
export function envelopeKeyId(envelope: string): string | null {
  const parts = envelope.split('.');
  if (parts.length !== 5 || parts[0] !== VAULT_ENVELOPE_VERSION) return null;
  const kid = parts[1];
  return kid && KEY_ID_RE.test(kid) ? kid : null;
}

/** 解密并校验 AAD；任何篡改/换绑/未知 keyId 都抛 VaultDecryptError，无密钥抛 VaultUnavailableError。 */
export function decryptField(envelope: string, ctx: FieldContext): string {
  const ring = loadKeyRing();
  if (!ring) throw new VaultUnavailableError();
  if (typeof envelope !== 'string') throw new VaultDecryptError();
  const parts = envelope.split('.');
  if (parts.length !== 5 || parts[0] !== VAULT_ENVELOPE_VERSION) throw new VaultDecryptError();
  const [, keyId, ivB64, tagB64, ctB64] = parts;
  if (!keyId || !ivB64 || !tagB64 || ctB64 === undefined || !KEY_ID_RE.test(keyId)) throw new VaultDecryptError();
  const key = ring.all.get(keyId);
  if (!key) throw new VaultDecryptError('密文使用的密钥版本不可用');
  let iv: Buffer;
  let tag: Buffer;
  let ct: Buffer;
  try {
    iv = Buffer.from(ivB64, 'base64url');
    tag = Buffer.from(tagB64, 'base64url');
    ct = Buffer.from(ctB64, 'base64url');
  } catch {
    throw new VaultDecryptError();
  }
  if (iv.length !== IV_BYTES || tag.length !== TAG_BYTES) throw new VaultDecryptError();
  try {
    const decipher = createDecipheriv('aes-256-gcm', key, iv, { authTagLength: TAG_BYTES });
    decipher.setAAD(buildAad(ctx.recordId, ctx.field));
    decipher.setAuthTag(tag);
    const pt = Buffer.concat([decipher.update(ct), decipher.final()]);
    return pt.toString('utf8');
  } catch {
    throw new VaultDecryptError();
  }
}

/** 常量时间字符串比较（给测试/内部校验用，不用于密码哈希）。 */
export function safeEqual(a: string, b: string): boolean {
  const ab = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ab.length !== bb.length) return false;
  return timingSafeEqual(ab, bb);
}
