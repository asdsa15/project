// O4 版本号一致性校验：客户端 pubspec / app_version.dart 与服务端 app.ts 三处必须一致。
// 运行：cd server && npx tsx scripts/check-version-align.mts
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const pubspec = readFileSync(resolve(root, 'app/pubspec.yaml'), 'utf8');
const appVersionDart = readFileSync(resolve(root, 'app/lib/utils/app_version.dart'), 'utf8');
const serverApp = readFileSync(resolve(root, 'server/src/app.ts'), 'utf8');

const pubMatch = /^version:\s*(\d+\.\d+\.\d+)(?:\+\d+)?/m.exec(pubspec);
const pubVersion = pubMatch?.[1] ?? '';
const dartMatch = /kAppVersion\s*=\s*'(\d+\.\d+\.\d+)'/.exec(appVersionDart);
const dartVersion = dartMatch?.[1] ?? '';
const failures: string[] = [];
const serverVersions = new Set<string>();
for (const m of serverApp.matchAll(/\bversion:\s*'(\d+\.\d+\.\d+)'/g)) {
  serverVersions.add(m[1]!);
}
for (const m of serverApp.matchAll(/^const APP_VERSION\s*=\s*'(\d+\.\d+\.\d+)'/gm)) {
  serverVersions.add(m[1]!);
  const refs = serverApp.match(/\bversion:\s*APP_VERSION\b/g)?.length ?? 0;
  if (refs < 4) {
    failures.push(`server/src/app.ts 中 version: APP_VERSION 引用应不少于 4 处，实际 ${refs} 处`);
  }
}

if (!pubVersion) failures.push('app/pubspec.yaml 未找到 version');
if (!dartVersion) failures.push('app/lib/utils/app_version.dart 未找到 kAppVersion');
if (serverVersions.size === 0) failures.push('server/src/app.ts 未找到 version 常量');
for (const v of serverVersions) {
  if (v !== pubVersion) failures.push(`server/src/app.ts version=${v} 与客户端 ${pubVersion} 不一致`);
}
if (dartVersion && pubVersion && dartVersion !== pubVersion) {
  failures.push(`app_version.dart=${dartVersion} 与 pubspec=${pubVersion} 不一致`);
}

console.log(`[version-align] pubspec=${pubVersion} dart=${dartVersion} server=${[...serverVersions].join(',')}`);
if (failures.length > 0) {
  for (const f of failures) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log('PASS: 前后端版本号一致');
