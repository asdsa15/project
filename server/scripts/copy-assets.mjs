/**
 * tsc 只转译 .ts，不会复制 schema.sql。
 * 构建后必须把非 TS 资产同步到 dist，否则运行时会找不到建表语句。
 */
import { copyFileSync, existsSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const serverRoot = join(here, '..');

const assets = [['src/db/schema.sql', 'dist/db/schema.sql']];

for (const [from, to] of assets) {
  const src = join(serverRoot, from);
  const dest = join(serverRoot, to);
  if (!existsSync(src)) {
    console.error(`[copy-assets] 源文件不存在：${from}`);
    process.exitCode = 1;
    continue;
  }
  mkdirSync(dirname(dest), { recursive: true });
  copyFileSync(src, dest);
  console.log(`[copy-assets] ${from} -> ${to}`);
}
