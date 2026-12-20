/**
 * 开发/测试用：创建若干测试成员并打印明文 Key。
 * 用法：npm run db:seed
 */
import { randomUUID } from 'node:crypto';
import { getDb, nowIso } from './index.js';
import { generateApiKey, hashKey } from '../auth/index.js';

function main(): void {
  const db = getDb();
  const ts = nowIso();

  const existing = db.prepare(`SELECT COUNT(*) AS c FROM members`).get() as { c: number };
  if (existing.c > 0) {
    console.log(`members 表已有 ${existing.c} 条记录，跳过 seed（避免污染现有数据）。`);
    return;
  }

  const seed = [
    { name: '我', role: 'admin' as const },
    { name: '家人A', role: 'member' as const },
  ];

  const insert = db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, 1, ?, ?)`,
  );

  console.log('\n===== 成员 API Key（仅显示一次，请保存）=====');
  for (const s of seed) {
    const key = generateApiKey();
    const id = randomUUID();
    insert.run(id, s.name, hashKey(key), s.role, ts, ts, ts);
    console.log(`${s.role.padEnd(6)} ${s.name.padEnd(8)} id=${id}`);
    console.log(`       X-API-Key: ${key}`);
  }
  console.log('==========================================\n');
}

main();
