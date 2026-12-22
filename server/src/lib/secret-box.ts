/**
 * 成员敏感配置（LLM API Key）的服务端对称加密盒子。
 *
 * - 算法：AES-256-GCM（12 字节随机 IV，16 字节认证标签，密文格式 `v1:<iv_b64>:<tag_b64>:<cipher_b64>`）。
 * - 主密钥：`env.LIFEOS_SECRET_KEY` 非空 → SHA-256(它)；否则读取/生成
 *   `<dirname(env.DB_PATH) 的绝对路径>/.lifeos-secret.key`（32 随机字节的 base64 文本，chmod 600）。
 *   `DB_PATH=:memory:` 时落到 `process.cwd()/data/.lifeos-secret.key`。
 * - 每次调用按当前 env 解析主密钥（不缓存），便于测试与密钥轮换后立刻生效。
 */
import { createCipheriv, createDecipheriv, createHash, randomBytes } from 'node:crypto';
import {
  chmodSync,
  mkdirSync,
  readFileSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { env } from '../config.js';

const IV_BYTES = 12;
const TAG_BYTES = 16;
const KEY_BYTES = 32;
const VERSION = 'v1';
const KEY_FILE_NAME = '.lifeos-secret.key';

/** 主密钥文件路径：DB 同目录下的绝对路径；内存库落在 cwd/data。 */
export function secretKeyFilePath(): string {
  const dbPath = (process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim();
  if (dbPath === ':memory:') {
    return resolve(join(process.cwd(), 'data', KEY_FILE_NAME));
  }
  return resolve(join(dirname(resolve(dbPath)), KEY_FILE_NAME));
}

function readOrCreateKeyFile(): Buffer {
  const file = secretKeyFilePath();
  try {
    const raw = readFileSync(file, 'utf8').trim();
    const key = Buffer.from(raw, 'base64');
    if (key.length !== KEY_BYTES) {
      throw new Error(`主密钥文件损坏（应为 ${KEY_BYTES} 字节的 base64）：${file}`);
    }
    return key;
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | undefined)?.code;
    if (code !== 'ENOENT') throw err;
  }
  // 不存在：生成 32 随机字节并原子写入（wx 避免并发覆盖），目录不存在先 mkdir -p
  const dir = dirname(file);
  mkdirSync(dir, { recursive: true });
  const key = randomBytes(KEY_BYTES);
  try {
    writeFileSync(file, key.toString('base64'), { encoding: 'utf8', mode: 0o600, flag: 'wx' });
    try {
      chmodSync(file, 0o600);
    } catch {
      // Windows 等平台 chmod 语义有限，忽略
    }
    return key;
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err;
    // 并发创建：读回已存在的那个
    const raw = readFileSync(file, 'utf8').trim();
    const existing = Buffer.from(raw, 'base64');
    if (existing.length !== KEY_BYTES) {
      throw new Error(`主密钥文件损坏（应为 ${KEY_BYTES} 字节的 base64）：${file}`);
    }
    return existing;
  }
}

/** 解析当前主密钥（32 字节）。 */
export function getMasterKey(): Buffer {
  const material = env.LIFEOS_SECRET_KEY;
  if (material && material.trim().length > 0) {
    return createHash('sha256').update(material, 'utf8').digest();
  }
  return readOrCreateKeyFile();
}

/** 加密任意明文字符串，返回 `v1:<iv_b64>:<tag_b64>:<cipher_b64>`。 */
export function sealSecret(plain: string): string {
  const key = getMasterKey();
  const iv = randomBytes(IV_BYTES);
  const cipher = createCipheriv('aes-256-gcm', key, iv, { authTagLength: TAG_BYTES });
  const ciphertext = Buffer.concat([cipher.update(plain, 'utf8'), cipher.final()]);
  const tag = cipher.getAuthTag();
  return [VERSION, iv.toString('base64'), tag.toString('base64'), ciphertext.toString('base64')].join(':');
}

/** 解密 `sealSecret` 产出的密文；格式错误、密钥不对或密文被篡改都会抛错。 */
export function openSecret(cipherText: string): string {
  if (typeof cipherText !== 'string') throw new Error('密文格式无效');
  const parts = cipherText.split(':');
  if (parts.length !== 4 || parts[0] !== VERSION) {
    throw new Error('密文格式无效（需要 v1:<iv>:<tag>:<cipher>）');
  }
  const iv = Buffer.from(parts[1]!, 'base64');
  const tag = Buffer.from(parts[2]!, 'base64');
  const data = Buffer.from(parts[3]!, 'base64');
  if (iv.length !== IV_BYTES || tag.length !== TAG_BYTES) {
    throw new Error('密文格式无效（IV 或认证标签长度不对）');
  }
  const key = getMasterKey();
  try {
    const decipher = createDecipheriv('aes-256-gcm', key, iv, { authTagLength: TAG_BYTES });
    decipher.setAuthTag(tag);
    return Buffer.concat([decipher.update(data), decipher.final()]).toString('utf8');
  } catch {
    throw new Error('密文解密失败：密钥不匹配或数据已被篡改');
  }
}
