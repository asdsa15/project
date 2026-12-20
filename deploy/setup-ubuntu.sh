#!/usr/bin/env bash
# LifeOS 阿里云 Ubuntu 22.04 (2核2G) + Tailscale 一键上云初始化脚本
# 用法：将 lifeos 目录上传到 /opt/lifeos（含你本地的 .env），然后在服务器上执行：
#   sudo bash /opt/lifeos/deploy/setup-ubuntu.sh
set -euo pipefail

APP_DIR="${APP_DIR:-/opt/lifeos}"

echo "[1/5] 配置 1G Swap（防止 2核2G 内存波动 OOM）..."
if ! swapon --show | grep -q '/swapfile'; then
  fallocate -l 1G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=1024
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "[2/5] 检查并安装 Docker + Compose 插件..."
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
fi

echo "[3/5] 检测 Tailscale 内网 IP 并锁定 BIND_HOST（业务端口不对公网开放）..."
TS_IP=""
if command -v tailscale >/dev/null 2>&1; then
  TS_IP="$(tailscale ip -4 | head -n 1 || true)"
fi

cd "$APP_DIR"
if [ ! -f .env ]; then
  echo "ERROR: 未找到 $APP_DIR/.env，请先将本地 .env 通过 scp 拷贝到服务器！"
  exit 1
fi

if [ -n "$TS_IP" ]; then
  if grep -q '^BIND_HOST=' .env; then
    sed -i "s/^BIND_HOST=.*/BIND_HOST=$TS_IP/" .env
  else
    echo "BIND_HOST=$TS_IP" >> .env
  fi
  echo "  -> 已将 BIND_HOST 绑定到 Tailscale IP: $TS_IP"
else
  echo "  -> 警告：未检测到 tailscale，保持当前 .env 中的 BIND_HOST，请确认云安全组未放行公网 3000 端口！"
fi

echo "[4/5] 构建并启动 LifeOS 容器..."
docker compose up -d --build

echo "[5/5] 健康检查..."
sleep 4
CHECK_HOST="${TS_IP:-127.0.0.1}"
curl -fsS "http://${CHECK_HOST}:3000/healthz" && echo ""
echo "部署完成！手机 App（已连 Tailscale）请将 Server Base URL 设为：http://${CHECK_HOST}:3000"
