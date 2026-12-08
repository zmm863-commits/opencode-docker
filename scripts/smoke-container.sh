#!/usr/bin/env bash
# 绕开 compose，直接用 docker run 起一份最小服务 —— 用来分清「镜像/服务本身不行」还是「compose 接线不行」
#
#   ./scripts/smoke-container.sh
#
# 成功标志：打印 401 后自动打印 /api/info 内容，并提示地址。失败时把容器日志打出来。
# 用的端口是 4097（避开正式的 4096，不影响正在跑的容器）。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VER="$(grep -E '^OPENCODE_VERSION=' .env 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
VER="${VER:-2.4.3}"
IMG="${OC_SMOKE_IMAGE:-ghcr.io/anomalyco/opencode:${VER}}"
PORT="${OC_SMOKE_PORT:-4097}"
NAME="oc-smoke-$$"
PW="smoke-$$-pass"

info() { printf '\033[36m· %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "找不到 docker"
docker info >/dev/null 2>&1 || die "docker 守护进程不可用"
docker image inspect "$IMG" >/dev/null 2>&1 || die "本地没有镜像 $IMG（先 ./scripts/load-bundle.sh 或 ./scripts/oc pull）"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

info "直接跑镜像（不经过 compose）：$IMG"
docker run -d --name "$NAME" \
  -e OPENCODE_PASSWORD="$PW" \
  -p "127.0.0.1:${PORT}:4096" \
  "$IMG" serve --hostname 0.0.0.0 --port 4096 >/dev/null || die "docker run 失败"

ready=0
for _ in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${PORT}/api/info" 2>/dev/null)"
  if [ "$code" = "401" ] || [ "$code" = "200" ]; then ready=1; break; fi
  sleep 1
done

if [ "$ready" != 1 ]; then
  bad_hint() { :; }
  warn "30 秒内没起来，容器日志："
  docker logs --tail 30 "$NAME" 2>&1 | sed 's/^/    /'
  die "镜像本身起不来 → 大概率是架构不匹配或镜像损坏（见 docker run 报错）"
fi

ok "服务已起（HTTP $code）"
echo "  带认证自检："
curl -s --max-time 5 -u "opencode:${PW}" "http://127.0.0.1:${PORT}/api/info" | sed 's/^/    /'
echo
ok "镜像与 serve 都正常 —— 问题在 compose/env/挂载这一层，跑 ./scripts/doctor.sh 继续查"
echo "  容器会在脚本退出时自动清掉；想留着看界面就手动 docker run（参数见本脚本）"
