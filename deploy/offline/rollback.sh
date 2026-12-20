#!/bin/sh
# 回滚 LifeOS 1.5.2 覆盖层：若存在 upgrade-1.5.2/previous-override.yml 则恢复上一版覆盖层，
# 否则撤掉覆盖层回到镜像内置代码。数据库备份不会被删除。
set -eu
cd /opt/lifeos
VERSION=1.5.2
UPGRADE_DIR=upgrade-1.5.2
patch=$UPGRADE_DIR/compose.patch.yml
override=docker-compose.override.yml
previous=$UPGRADE_DIR/previous-override.yml
cmp -s "$patch" "$override"
if [ -f "$previous" ]; then
  cp "$previous" "$override"
  mv "$previous" "$UPGRADE_DIR/restored-$(date +%s).yml"
  # 1.5.2：安装脚本会清理旧的 upgrade-1.4.x/ 目录；若备份的旧覆盖层引用的目录已不存在，
  # 恢复它只会挂一个空 dist 导致容器起不来，此时直接撤掉覆盖层回到镜像内置代码。
  old_ref=$(sed -n 's#^[[:space:]]*-[[:space:]]*\./\(upgrade-[^/]*\)/dist:.*#\1#p' "$override" | head -n 1)
  if [ -n "$old_ref" ] && [ ! -d "$old_ref" ]; then
    mv "$override" "$UPGRADE_DIR/disabled-$(date +%s).yml"
    echo "Previous override referenced missing $old_ref/dist; falling back to built-in image code."
  fi
else
  mv "$override" "$UPGRADE_DIR/disabled-$(date +%s).yml"
fi
docker compose up -d --no-build --pull never --no-deps --wait --wait-timeout 100 api
echo "LifeOS rolled back; data untouched."
