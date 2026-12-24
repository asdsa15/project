#!/bin/sh
# LifeOS 程序回滚（与数据恢复分离，§13.1 V8）
# ---------------------------------------------------------------------------
# 默认：只回滚程序（恢复上一版覆盖层，或撤掉覆盖层回到镜像内置代码），数据库与 uploads 一律不动。
# 升级前 install.sh 生成的 /data/pre-2.4.0-*.db 快照只包含数据库、不含 uploads 附件；
# 程序回滚不会回退数据；先证明旧程序能读取当前库再决定是否需要回退数据。
#
# 若必须退回数据：必须显式传入 --restore-data <快照文件>（仅恢复数据库，附件保持现状）：
#   - 执行时自动先暂停 api（docker compose stop api），保存当前数据库副本
#     /data/backups/pre-data-rollback-<时间戳>.db，再用新 dist 中的 restore.js 仅恢复数据库（--skip-uploads）；
#   - 快照之后新增的数据不会自动合并，恢复后需人工对账（消息/记账/附件等）；
#   - 快照路径仅接受容器内 /data/...（如 /data/pre-2.4.0-*.db）或宿主机 ./backups/...（容器内 /data/backups/...）。
# 用法：sh upgrade-2.4.0/rollback.sh [--restore-data <快照文件>] [--dry-run]
# 环境：LIFEOS_DIR 可覆盖安装目录（默认 /opt/lifeos；测试用）。
set -eu
LIFEOS_DIR=${LIFEOS_DIR:-/opt/lifeos}

VERSION=2.5.10
UPGRADE_DIR=upgrade-2.5.10
patch=$UPGRADE_DIR/compose.patch.yml
override=docker-compose.override.yml
previous=$UPGRADE_DIR/previous-override.yml

usage() {
  cat <<'EOF'
用法: sh upgrade-2.5.10/rollback.sh [选项]
  (默认)                    只回滚程序代码，数据库与 uploads 保持不变
  --restore-data <file>     程序回滚后额外恢复数据库（仅数据库，不含 uploads 附件）
                            文件需为容器内 /data/... 或宿主机 ./backups/... 下的快照
  --dry-run                 只打印将执行的动作，不改文件、不调用 docker
  -h, --help                显示本帮助
EOF
}

restore_data=
dry_run=0
while [ $# -gt 0 ]; do
  case "$1" in
    --restore-data)
      [ $# -ge 2 ] || { echo "--restore-data 需要一个数据库快照文件" >&2; exit 2; }
      restore_data=$2
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数：$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

cd "$LIFEOS_DIR" || { echo "安装目录不存在：$LIFEOS_DIR" >&2; exit 1; }
test -f docker-compose.yml || { echo "当前目录缺少 docker-compose.yml：$LIFEOS_DIR" >&2; exit 1; }

# 将快照路径映射为容器内路径（仅 /data/... 或 ./backups/...）
container_snapshot=
if [ -n "$restore_data" ]; then
  case "$restore_data" in
    /data/*)
      container_snapshot=$restore_data
      ;;
    ./backups/*|backups/*)
      rel=${restore_data#./}
      container_snapshot=/data/$rel
      host_file=$LIFEOS_DIR/$rel
      [ -f "$host_file" ] || { echo "数据库快照文件不存在：$host_file" >&2; exit 1; }
      ;;
    "$LIFEOS_DIR"/backups/*)
      rel=${restore_data#"$LIFEOS_DIR"/}
      container_snapshot=/data/$rel
      [ -f "$restore_data" ] || { echo "数据库快照文件不存在：$restore_data" >&2; exit 1; }
      ;;
    *)
      echo "--restore-data 仅接受容器内 /data/... 或宿主机 ./backups/... 下的快照文件：$restore_data" >&2
      exit 2
      ;;
  esac
fi

echo "LifeOS 程序回滚（$VERSION 覆盖层）：默认不改动数据库与 uploads。"
if [ -n "$restore_data" ]; then
  echo "额外请求：回滚后恢复数据库快照 $container_snapshot（仅数据库；uploads 附件保持现状）。"
fi

if [ "$dry_run" = "1" ]; then
  echo "[dry-run] 程序回滚：恢复上一版覆盖层（或撤掉覆盖层回内置代码），然后 docker compose up -d api。"
  echo "[dry-run] 数据库与 uploads：保持不动。"
  if [ -n "$restore_data" ]; then
    echo "[dry-run] 数据回退（显式 --restore-data）：停止 api → 保存当前库副本 /data/backups/pre-data-rollback-<时间戳>.db →"
    echo "[dry-run]   仅恢复数据库 $container_snapshot（--skip-uploads，附件不动）→ 重启 api → 人工对账新增差异。"
  fi
  exit 0
fi

[ -f "$patch" ] || { echo "缺少 $patch（需要保留 $UPGRADE_DIR 目录）" >&2; exit 1; }

# ---- 1. 程序回滚（只动覆盖层，不动数据） ----
if [ ! -f "$override" ]; then
  echo "未找到 $override：可能已是镜像内置代码或安装未完成，无法判断当前版本，已中止。" >&2
  exit 1
fi
if ! cmp -s "$patch" "$override"; then
  echo "当前 $override 与 $patch 不一致（不是 $VERSION 的覆盖层），拒绝回滚以免误改其他配置。" >&2
  exit 1
fi

if [ -f "$previous" ]; then
  cp "$previous" "$override"
  mv "$previous" "$UPGRADE_DIR/restored-$(date +%s).yml"
  # 安装脚本清理旧目录时会保留这里引用且仍存在的目录；若备份的旧覆盖层引用的目录本就不存在
  # （例如从已被清理的 1.4.x 覆盖层直接升级），恢复它只会挂一个空 dist 导致容器起不来，
  # 此时直接撤掉覆盖层回到镜像内置代码。
  old_ref=$(sed -n 's#^[[:space:]]*-[[:space:]]*\./\(upgrade-[^/]*\)/dist:.*#\1#p' "$override" | head -n 1)
  if [ -n "$old_ref" ] && [ ! -d "$old_ref" ]; then
    mv "$override" "$UPGRADE_DIR/disabled-$(date +%s).yml"
    echo "Previous override referenced missing $old_ref/dist; falling back to built-in image code."
  fi
else
  mv "$override" "$UPGRADE_DIR/disabled-$(date +%s).yml"
fi
docker compose up -d --no-build --pull never --no-deps --wait --wait-timeout 100 api
echo "LifeOS rolled back (program only); data untouched."
echo "说明：升级前的数据库快照只含数据库、不含 uploads 附件；程序回滚不会回退数据。"

if [ -z "$restore_data" ]; then
  echo "若必须退回数据：先暂停相关写入并保存当前副本，再显式执行 sh $UPGRADE_DIR/rollback.sh --restore-data <快照文件>。"
  echo "数据回退只恢复数据库（--skip-uploads），执行时会自动保存当前库副本；恢复后需对账快照之后的新增差异。"
  exit 0
fi

# ---- 2. 可选数据回退（只有显式 --restore-data 才执行，且只恢复数据库） ----
echo "即将回退数据（仅数据库；uploads 附件保持现状）：$container_snapshot"
docker compose stop api
ts=$(date +%Y%m%d-%H%M%S)
pre_copy=/data/backups/pre-data-rollback-$ts.db
if ! docker compose run --rm --no-deps --entrypoint node api --input-type=module -e '
  import Database from "better-sqlite3";
  const db = new Database("/data/lifeos.db", { fileMustExist: true });
  await db.backup("/data/backups/pre-data-rollback-'"$ts"'.db");
  const snap = new Database("/data/backups/pre-data-rollback-'"$ts"'.db", { readonly: true });
  if (snap.pragma("quick_check", { simple: true }) !== "ok") process.exit(1);
  console.log("/data/backups/pre-data-rollback-'"$ts"'.db");'
then
  echo "保存当前数据库副本失败，已中止数据回退（数据库未被修改，api 处于停止状态，请人工检查后 docker compose up -d api）。" >&2
  exit 1
fi
echo "当前数据库副本已保存：$pre_copy"

if ! docker compose run --rm --no-deps -v "$PWD/$UPGRADE_DIR/dist:/app/restore-dist:ro" --entrypoint node api \
  /app/restore-dist/restore.js --backup "$container_snapshot" --db /data/lifeos.db --force --skip-uploads
then
  echo "数据回退失败（restore 已自动回滚，数据库保持原状）；请人工检查后执行 docker compose up -d api。" >&2
  exit 1
fi

docker compose up -d --no-build --pull never --no-deps --wait --wait-timeout 100 api
echo "数据回退完成（仅数据库，uploads 未改动）。当前副本：$pre_copy"
echo "请核对登录、最近记账、附件与成员隔离，并对账快照之后新增的数据差异，记录丢失窗口。"
