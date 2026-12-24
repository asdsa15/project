#!/bin/sh
# LifeOS 2.4.0 离线覆盖安装：在 /opt/lifeos 下执行 `sh upgrade-2.4.0/install.sh`。
# 设计目标：从任意旧版本（无覆盖层 / 任意 LifeOS 旧版覆盖层）一步升级；成功后自动删除上传的归档，
# 并清理不再需要的旧 upgrade-* 目录（保留当前目录，以及 previous-override.yml 仍引用的旧覆盖层目录供 rollback 使用）。
set -eu
cd /opt/lifeos

# shellcheck disable=SC2034  # VERSION 由发布工具与 check-rollback-separation.mts 读取核对；路径用展开后的字面量，便于 versions.py 与离线包逐行校验
VERSION=2.5.13
ARCHIVE=LifeOS-server-2.5.13-offline.tar.gz
UPGRADE_DIR=upgrade-2.5.13
patch=$UPGRADE_DIR/compose.patch.yml
override=docker-compose.override.yml
previous=$UPGRADE_DIR/previous-override.yml

# 安装成功后清理历史残留：当前版本的解压目录必须保留（rollback.sh 依赖它）；
# 若 previous-override.yml 仍引用某个旧覆盖层目录，也必须保留，否则 rollback 恢复旧覆盖层后挂载不到 dist。
# 其余 LifeOS 离线包创建的 upgrade-X.Y.Z 旧目录与旧归档一并清理（严格匹配目录名，其它目录一律不碰）。
#
# §13.1 V8 程序与数据回退约定：
#   - 升级前在 /data 下生成的 `pre-2.4.0-*.db` 快照**只含数据库**（已含 WAL 中已提交内容），**不含 uploads 附件**；
#     附件需依赖 ./backups 的批次备份或另行归档；恢复/退数据请用 upgrade-2.4.0/rollback.sh 的显式选项。
#   - 切换覆盖层前先用新 dist 对「当前数据库的副本」做一次迁移+健康预检（不触碰线上库），
#     若 schema user_version 变化会打印兼容性警告：旧程序可能读不了迁移后的新库，程序回滚不会自动退数据。
cleanup_old() {
  keep=
  if [ -f "$previous" ]; then
    keep=$(sed -n 's#^[[:space:]]*-[[:space:]]*\./\(upgrade-[^/]*\)/dist:.*#\1#p' "$previous" | head -n 1)
  fi
  for d in upgrade-*; do
    [ -d "$d" ] || continue
    if [ "$d" = "$UPGRADE_DIR" ] || [ "$d" = "$keep" ]; then
      continue
    fi
    # 只删除 LifeOS 离线包自己创建的 upgrade-X.Y.Z 目录（严格三段数字）；当前版本与 previous-override.yml
    # 仍引用的回滚目标已在上方跳过。手工目录、其它命名或带后缀的目录一律不碰。
    if printf '%s\n' "$d" | grep -Eq '^upgrade-[0-9]+\.[0-9]+\.[0-9]+$'; then
      rm -rf -- "$d"
    fi
  done
  for f in LifeOS-server-*-offline.tar.gz; do
    if [ "$f" != "$ARCHIVE" ] && [ -f "$f" ]; then
      rm -f -- "$f"
    fi
  done
}

test -f .env && test -f docker-compose.yml
test -f "$UPGRADE_DIR/dist/db/schema.sql"
test -f "$patch"

# 临时空库冒烟：先确认这份 dist 能启动且健康检查 ok、版本接口报告 2.4.0
# （§13.4 V7：/healthz 只返回最小状态 status/time，版本从公开的 /api/app/version 读取）
image=$(docker inspect lifeos-api --format '{{.Image}}')
test "$image" = "$(docker image inspect lifeos-api:0.1.0 --format '{{.Id}}')"
test "$(docker compose ps -q api)" = "$(docker inspect lifeos-api --format '{{.Id}}')"
docker compose -f docker-compose.yml -f "$patch" config -q
docker run --rm --pull never --network none --memory 256m --entrypoint node \
  -v "$PWD/$UPGRADE_DIR/dist:/app/dist:ro" -e DB_PATH=/tmp/check.db \
  "$image" --input-type=module -e '
    import {buildApp} from "./dist/app.js";
    const app=await buildApp();
    const h=await app.inject({url:"/healthz"});
    const v=await app.inject({url:"/api/app/version"});
    if(h.statusCode!==200 || h.json().status!=="ok") process.exit(1);
    if(v.statusCode!==200 || v.json().version!=="2.5.13") process.exit(1);
    await app.close();'

# 处理旧的覆盖层：同版本且已运行时直接成功；旧版 LifeOS 覆盖层自动备份后替换；其它 override 不碰。
same_override=0
had_override=0
if [ -e "$override" ] || [ -L "$override" ]; then
  had_override=1
  if cmp -s "$patch" "$override"; then
    same_override=1
    if docker exec lifeos-api node -e 'Promise.all([fetch("http://127.0.0.1:3000/healthz").then(r=>r.json()),fetch("http://127.0.0.1:3000/api/app/version").then(r=>r.json())]).then(([h,v])=>{if(h.status!=="ok"||v.version!=="2.5.13")process.exit(1)}).catch(()=>process.exit(1))' 2>/dev/null; then
      echo "LifeOS 2.5.13 already running."
      rm -f "$ARCHIVE"
      cleanup_old
      exit 0
    fi
  elif grep -Eq 'upgrade-[0-9]+\.[0-9]+\.[0-9]+/dist:/app/dist:ro' "$override"; then
    # 匹配任意 LifeOS 离线包的 dist 挂载路径（upgrade-X.Y.Z），旧覆盖层统一备份到 previous-override.yml。
    cp "$override" "$previous"
    echo "Previous LifeOS override backed up: $previous"
  else
    echo "Existing docker-compose.override.yml is not a LifeOS offline upgrade override; no changes made." >&2
    exit 1
  fi
fi

# 先做一致性备份并验证，再替换覆盖层。
# 注意：该快照只包含数据库（better-sqlite3 在线备份，含 WAL 已提交内容），不含 uploads 附件；
# 附件恢复依赖 ./backups 中的批次备份/归档。回退数据需显式执行 rollback.sh --restore-data <快照>。
backup=$(docker exec lifeos-api node --input-type=module -e '
  import Database from "better-sqlite3";
  const db=new Database(process.env.DB_PATH,{fileMustExist:true});
  const file="/data/pre-2.5.13-"+Date.now()+".db";
  await db.backup(file);
  const snapshot=new Database(file,{readonly:true});
  if(snapshot.pragma("quick_check",{simple:true})!=="ok") process.exit(1);
  console.log(file);')
echo "Database backup verified (database only; uploads attachments are NOT included): $backup"
echo "$backup" > "$UPGRADE_DIR/.last-backup"

# 预检（§13.1 V8）：用新 dist 对「当前数据库的副本」跑一次迁移 + 健康检查，不触碰线上库；
# 若 schema user_version 变化则明确警告旧程序可能无法读取迁移后的新库（先证明兼容再切版本）。
preflight=$(docker compose -f docker-compose.yml -f "$patch" run --rm --no-deps \
  -e PREFLIGHT_SRC="$backup" --entrypoint node api --input-type=module -e '
    import { copyFileSync } from "node:fs";
    import Database from "better-sqlite3";
    copyFileSync(process.env.PREFLIGHT_SRC, "/tmp/preflight.db");
    const before = new Database("/tmp/preflight.db", { readonly: true }).pragma("user_version", { simple: true });
    process.env.DB_PATH = "/tmp/preflight.db";
    const { getDb, closeDb } = await import("./dist/db/index.js");
    const db = getDb();
    const after = db.pragma("user_version", { simple: true });
    closeDb();
    const { buildApp } = await import("./dist/app.js");
    const app = await buildApp();
    const h = await app.inject({ url: "/healthz" });
    const v = await app.inject({ url: "/api/app/version" });
    if (h.statusCode !== 200 || h.json().status !== "ok") process.exit(2);
    if (v.statusCode !== 200 || v.json().version !== "2.5.13") process.exit(3);
    await app.close();
    console.log(JSON.stringify({ schema_before: before, schema_after: after }));') || {
  echo "Preflight failed: new dist cannot open/migrate a copy of the current database; aborting before switching version." >&2
  exit 1
}
echo "Preflight on database copy OK: $preflight"
echo "$preflight" > "$UPGRADE_DIR/.preflight"
schema_before=$(printf '%s' "$preflight" | sed -n 's/.*"schema_before":\([0-9][0-9]*\).*/\1/p')
schema_after=$(printf '%s' "$preflight" | sed -n 's/.*"schema_after":\([0-9][0-9]*\).*/\1/p')
if [ -n "$schema_before" ] && [ -n "$schema_after" ] && [ "$schema_before" != "$schema_after" ]; then
  echo "WARNING: schema user_version changed ($schema_before -> $schema_after) while testing a copy." >&2
  echo "WARNING: the previous program may not read the migrated database. Program rollback does NOT restore data;" >&2
  echo "WARNING: if data rollback is required, use rollback.sh --restore-data <snapshot> (database only, uploads not included)." >&2
fi

# 备份目录挂载到宿主机：覆盖层把 ./backups 绑定到容器 /data/backups。容器内以 node(uid 1000) 运行，
# 必须先在宿主机建好目录并授权，避免 docker 自动创建的 root 目录导致备份写入失败。
mkdir -p backups
chown 1000:1000 backups 2>/dev/null || true

cp "$patch" "$override"
if docker compose up -d --no-build --pull never --no-deps --wait --wait-timeout 100 api &&
   docker exec lifeos-api node -e 'Promise.all([fetch("http://127.0.0.1:3000/healthz").then(r=>r.json()),fetch("http://127.0.0.1:3000/api/app/version").then(r=>r.json())]).then(([h,v])=>{if(h.status!=="ok"||v.version!=="2.5.13")process.exit(1);console.log("healthz ok, version "+v.version)}).catch(()=>process.exit(1))'
then
  # 成功后删除上传的归档，并清理旧版本目录与旧归档（当前 upgrade-2.4.0 与备份覆盖层引用的旧目录保留，供 rollback.sh 使用）。
  rm -f "$ARCHIVE"
  cleanup_old
  echo "LifeOS 2.5.13 ready. Archive removed; backup: $backup"
else
  echo "Upgrade failed. Returning to previous application code..." >&2
  if [ -f "$previous" ]; then
    cp "$previous" "$override"
  elif [ "$had_override" = "0" ] || [ "$same_override" = "0" ]; then
    rm -f "$override"
  fi
  docker compose up -d --no-build --pull never --no-deps --wait --wait-timeout 100 api || true
  echo "Rolled back. Database backup kept at: $backup" >&2
  exit 1
fi
