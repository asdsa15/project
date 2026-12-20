#!/bin/sh
# LifeOS 1.5.2 离线覆盖安装：在 /opt/lifeos 下执行 `sh upgrade-1.5.2/install.sh`。
# 设计目标：从任意旧版本（无覆盖层 / 任意 LifeOS 旧版覆盖层）一步升级；成功后自动删除上传的归档并清理更早的 upgrade-1.4.x。
set -eu
cd /opt/lifeos

VERSION=1.5.2
ARCHIVE=LifeOS-server-1.5.2-offline.tar.gz
UPGRADE_DIR=upgrade-1.5.2
patch=$UPGRADE_DIR/compose.patch.yml
override=docker-compose.override.yml
previous=$UPGRADE_DIR/previous-override.yml

# 安装成功后清理历史残留，只保留当前版本的解压目录（rollback.sh 依赖它）。
cleanup_old() {
  for d in upgrade-*; do
    if [ "$d" != "$UPGRADE_DIR" ]; then
      case "$d" in
        upgrade-1.4.*) rm -rf -- "$d" ;;
      esac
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

# 临时空库冒烟：先确认这份 dist 能启动且健康检查报告 1.5.2
image=$(docker inspect lifeos-api --format '{{.Image}}')
test "$image" = "$(docker image inspect lifeos-api:0.1.0 --format '{{.Id}}')"
test "$(docker compose ps -q api)" = "$(docker inspect lifeos-api --format '{{.Id}}')"
docker compose -f docker-compose.yml -f "$patch" config -q
docker run --rm --pull never --network none --memory 256m --entrypoint node \
  -v "$PWD/$UPGRADE_DIR/dist:/app/dist:ro" -e DB_PATH=/tmp/check.db \
  "$image" --input-type=module -e '
    import {buildApp} from "./dist/app.js";
    const app=await buildApp();
    const r=await app.inject({url:"/healthz"});
    if(r.statusCode!==200 || r.json().version!=="1.5.2") process.exit(1);
    await app.close();'

# 处理旧的覆盖层：同版本且已运行时直接成功；旧版 LifeOS 覆盖层自动备份后替换；其它 override 不碰。
same_override=0
had_override=0
if [ -e "$override" ] || [ -L "$override" ]; then
  had_override=1
  if cmp -s "$patch" "$override"; then
    same_override=1
    if docker exec lifeos-api node -e 'fetch("http://127.0.0.1:3000/healthz").then(r=>r.json()).then(x=>{if(x.version!=="1.5.2")process.exit(1)}).catch(()=>process.exit(1))' 2>/dev/null; then
      echo "LifeOS 1.5.2 already running."
      rm -f "$ARCHIVE"
      cleanup_old
      exit 0
    fi
  elif grep -Eq 'upgrade-[0-9]+\.[0-9]+\.[0-9]+/dist:/app/dist:ro' "$override"; then
    # 1.5.2 修订：旧版判断只认 upgrade-1.4.，导致已装 1.5.1 覆盖层的机器升级时被误判为“非 LifeOS override”。
    # 改为匹配任意 LifeOS 离线包的 dist 挂载路径，上一版覆盖层统一备份到 previous-override.yml。
    cp "$override" "$previous"
    echo "Previous LifeOS override backed up: $previous"
  else
    echo "Existing docker-compose.override.yml is not a LifeOS offline upgrade override; no changes made." >&2
    exit 1
  fi
fi

# 先做一致性备份并验证，再替换覆盖层。
backup=$(docker exec lifeos-api node --input-type=module -e '
  import Database from "better-sqlite3";
  const db=new Database(process.env.DB_PATH,{fileMustExist:true});
  const file="/data/pre-1.5.2-"+Date.now()+".db";
  await db.backup(file);
  const snapshot=new Database(file,{readonly:true});
  if(snapshot.pragma("quick_check",{simple:true})!=="ok") process.exit(1);
  console.log(file);')
echo "Database backup verified: $backup"
echo "$backup" > "$UPGRADE_DIR/.last-backup"

# 备份目录挂载到宿主机：覆盖层把 ./backups 绑定到容器 /data/backups。容器内以 node(uid 1000) 运行，
# 必须先在宿主机建好目录并授权，避免 docker 自动创建的 root 目录导致备份写入失败。
mkdir -p backups
chown 1000:1000 backups 2>/dev/null || true

cp "$patch" "$override"
if docker compose up -d --no-build --pull never --no-deps --wait --wait-timeout 100 api &&
   docker exec lifeos-api node -e 'fetch("http://127.0.0.1:3000/healthz").then(r=>r.json()).then(x=>{if(x.version!=="1.5.2")process.exit(1);console.log("healthz version "+x.version)}).catch(()=>process.exit(1))'
then
  # 成功后删除上传的归档，并清掉更早版本的 upgrade-1.4.x 目录与旧归档（当前 upgrade-1.5.2 保留，供 rollback.sh 使用）。
  rm -f "$ARCHIVE"
  cleanup_old
  echo "LifeOS 1.5.2 ready. Archive removed; backup: $backup"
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
