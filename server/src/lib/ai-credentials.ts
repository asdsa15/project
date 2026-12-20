/**
 * 成员级大模型凭据（BYOK：Bring Your Own Key）。
 *
 * 优先级：
 *   1. 成员行有可解密的 api_key_cipher → source='member'，base_url/model 取成员值，空则回退 env 默认；
 *   2. 否则 env.LLM_API_KEY / LLM_BASE_URL / LLM_MODEL 三者齐全 → source='server'；
 *   3. 否则 source='none'。
 * 任何返回给客户端的视图都不含明文 apiKey（只给 key_masked）。
 */
import type Database from 'better-sqlite3';
import { env } from '../config.js';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import { openSecret, sealSecret } from './secret-box.js';

export type Db = Database.Database;

export type LlmSource = 'member' | 'server' | 'none';

export type LlmConfig = {
  configured: boolean;
  source: LlmSource;
  apiKey: string;
  baseUrl: string;
  model: string;
};

export type LlmSettingsView = {
  configured: boolean;
  source: LlmSource;
  base_url: string;
  model: string;
  key_masked: string;
  has_own_key: boolean;
  server_configured: boolean;
  defaults: { base_url: string; model: string };
};

export type LlmSettingsInput = {
  api_key?: string;
  base_url?: string;
  model?: string;
  clear_api_key?: boolean;
};

type MemberConfigRow = {
  member_id: string;
  api_key_cipher: string | null;
  base_url: string | null;
  model: string | null;
  created_at: string;
  updated_at: string;
};

/** 防御性建表：每次访问成员配置前调用（旧库/最小库即便没跑迁移也能用）。 */
export function ensureMemberLlmConfigsTable(db: Db): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS member_llm_configs (
      member_id      TEXT PRIMARY KEY REFERENCES members(id),
      api_key_cipher TEXT,
      base_url       TEXT,
      model          TEXT,
      created_at     TEXT NOT NULL,
      updated_at     TEXT NOT NULL
    );
  `);
}

function readMemberRow(db: Db, memberId: string): MemberConfigRow | null {
  ensureMemberLlmConfigsTable(db);
  const row = db
    .prepare(
      `SELECT member_id, api_key_cipher, base_url, model, created_at, updated_at
         FROM member_llm_configs WHERE member_id = ?`,
    )
    .get(memberId) as MemberConfigRow | undefined;
  return row ?? null;
}

/** 尝试解出成员自己的 Key；没有行/没有密文/解密失败返回 null。 */
function decryptMemberKey(row: MemberConfigRow | null): string | null {
  const cipher = row?.api_key_cipher;
  if (!cipher) return null;
  try {
    const plain = openSecret(cipher);
    return plain.length > 0 ? plain : null;
  } catch {
    // 主密钥轮换/损坏或密文被篡改：不让整个设置页崩掉，回退服务端配置
    console.warn('[ai-credentials] 成员个人 LLM Key 解密失败，已回退服务端配置');
    return null;
  }
}

function serverConfigured(): boolean {
  return Boolean(env.LLM_API_KEY && env.LLM_BASE_URL && env.LLM_MODEL);
}

/** 解析成员当前生效的大模型配置（含明文 Key，仅供服务端内部调用，绝不直接返回给客户端）。 */
export function resolveLlmConfig(db: Db, memberId: string): LlmConfig {
  const row = readMemberRow(db, memberId);
  const memberKey = decryptMemberKey(row);
  if (memberKey) {
    return {
      configured: true,
      source: 'member',
      apiKey: memberKey,
      baseUrl: row?.base_url || env.LLM_BASE_URL || '',
      model: row?.model || env.LLM_MODEL || '',
    };
  }
  if (serverConfigured()) {
    return {
      configured: true,
      source: 'server',
      apiKey: env.LLM_API_KEY!,
      baseUrl: env.LLM_BASE_URL!,
      model: env.LLM_MODEL!,
    };
  }
  return {
    configured: false,
    source: 'none',
    apiKey: '',
    baseUrl: env.LLM_BASE_URL || '',
    model: env.LLM_MODEL || '',
  };
}

function maskKey(key: string): string {
  // 标准 sk- Key 显示 `sk-****` + 后 4 位；太短或不以 sk- 开头的用 `****` + 后 4 位
  if (key.startsWith('sk-') && key.length >= 12) return `sk-****${key.slice(-4)}`;
  return `****${key.slice(-4)}`;
}

/** 设置页视图：永不含明文 Key。 */
export function getLlmSettingsView(db: Db, memberId: string): LlmSettingsView {
  const row = readMemberRow(db, memberId);
  const memberKey = decryptMemberKey(row);
  const serverOk = serverConfigured();
  const defaults = { base_url: env.LLM_BASE_URL || '', model: env.LLM_MODEL || '' };

  if (memberKey) {
    return {
      configured: true,
      source: 'member',
      base_url: row?.base_url || defaults.base_url,
      model: row?.model || defaults.model,
      key_masked: maskKey(memberKey),
      has_own_key: true,
      server_configured: serverOk,
      defaults,
    };
  }
  if (serverOk) {
    return {
      configured: true,
      source: 'server',
      base_url: defaults.base_url,
      model: defaults.model,
      key_masked: '服务端 Key',
      has_own_key: false,
      server_configured: true,
      defaults,
    };
  }
  return {
    configured: false,
    source: 'none',
    base_url: defaults.base_url,
    model: defaults.model,
    key_masked: '',
    has_own_key: false,
    server_configured: false,
    defaults,
  };
}

/** base_url 校验并规范化：空串 → null（回退默认）；非空必须 http(s)、≤300 字、去尾斜杠。 */
function normalizeBaseUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (trimmed === '') return null;
  if (trimmed.length > 300) {
    throw new HttpError(400, 'invalid_base_url', 'Base URL 不能超过 300 个字符');
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new HttpError(400, 'invalid_base_url', 'Base URL 必须以 http:// 或 https:// 开头');
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new HttpError(400, 'invalid_base_url', 'Base URL 必须以 http:// 或 https:// 开头');
  }
  const cleaned = trimmed.replace(/\/+$/, '');
  if (cleaned.length > 300) {
    throw new HttpError(400, 'invalid_base_url', 'Base URL 不能超过 300 个字符');
  }
  return cleaned;
}

function normalizeModel(raw: string): string | null {
  const trimmed = raw.trim();
  if (trimmed === '') return null;
  if (trimmed.length > 120) {
    throw new HttpError(400, 'invalid_model', '模型名不能超过 120 个字符');
  }
  return trimmed;
}

/**
 * 保存成员个人配置：仅更新本次提供的列。
 * - api_key 非空(trim) 才加密覆盖；空/undefined 保留；clear_api_key=true 清空；
 * - base_url 空串 = 置 null 回退默认；model 空串 = 置 null。
 */
export function saveLlmSettings(db: Db, memberId: string, input: LlmSettingsInput): LlmSettingsView {
  const existing = readMemberRow(db, memberId);
  let cipher = existing?.api_key_cipher ?? null;
  let baseUrl = existing?.base_url ?? null;
  let model = existing?.model ?? null;
  let touched = false;

  if (input.clear_api_key === true) {
    cipher = null;
    touched = true;
  } else if (typeof input.api_key === 'string') {
    const trimmedKey = input.api_key.trim();
    if (trimmedKey.length > 0) {
      if (trimmedKey.length > 512) {
        throw new HttpError(400, 'invalid_api_key', 'API Key 不能超过 512 个字符');
      }
      cipher = sealSecret(trimmedKey);
      touched = true;
    }
  }
  if (input.base_url !== undefined) {
    baseUrl = normalizeBaseUrl(input.base_url);
    touched = true;
  }
  if (input.model !== undefined) {
    model = normalizeModel(input.model);
    touched = true;
  }

  if (touched) {
    const ts = nowIso();
    db.prepare(
      `INSERT INTO member_llm_configs (member_id, api_key_cipher, base_url, model, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?)
       ON CONFLICT(member_id) DO UPDATE SET
         api_key_cipher = excluded.api_key_cipher,
         base_url       = excluded.base_url,
         model          = excluded.model,
         updated_at     = excluded.updated_at`,
    ).run(memberId, cipher, baseUrl, model, ts, ts);
  }
  return getLlmSettingsView(db, memberId);
}

/** 清除成员个人配置（回到服务端默认 Key 或未配置）。 */
export function clearLlmSettings(db: Db, memberId: string): LlmSettingsView {
  ensureMemberLlmConfigsTable(db);
  db.prepare(`DELETE FROM member_llm_configs WHERE member_id = ?`).run(memberId);
  return getLlmSettingsView(db, memberId);
}
