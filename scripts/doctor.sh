#!/usr/bin/env bash
# OpenCode 容器化 · 自诊断
#
# 一条命令查完「装没装上、跑没跑起来、为什么没跑起来」，最后把容器日志贴出来。
# 出问题时把它整段输出发给维护者，基本能一次定位。
#
#   ./scripts/doctor.sh              # 诊断当前 .env 指向的方案（官方镜像）
#   ./scripts/doctor.sh build        # 诊断自建镜像方案
#   ./scripts/oc doctor build
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VARIANT="${1:-${OC_VARIANT:-official}}"
case "$VARIANT" in
  build) COMPOSE_FILE="$ROOT/docker-compose.build.yml"; IMAGE_TAG="opencode-local:$(grep -E '^OPENCODE_VERSION=' .env 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')"; IMAGE_TAG="${IMAGE_TAG:-opencode-local:2.4.3}" ;;
  *)     VARIANT=official; COMPOSE_FILE="$ROOT/docker-compose.yml"; IMAGE_TAG="ghcr.io/anomalyco/opencode:$(grep -E '^OPENCODE_VERSION=' .env 2>/dev/null | cut -d= -f2 | tr -d '[:space:]')"; IMAGE_TAG="${IMAGE_TAG:-ghcr.io/anomalyco/opencode:2.4.3}" ;;
esac

PASS=0; WARN=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { WARN=$((WARN+1)); printf '  \033[33m!\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31m✗\033[0m %s\n' "$*"; }
sec()  { printf '\n\033[1m── %s\033[0m\n' "$*"; }
hint() { printf '      → %s\n' "$*"; }
env_get() { [ -f .env ] && grep -E "^[[:space:]]*$1=" .env | tail -1 | cut -d= -f2- | sed 's/[[:space:]]*$//' || true; }
dc() { docker compose -f "$COMPOSE_FILE" "$@"; }

printf '\033[1mOpenCode 容器化自诊断\033[0m  方案=%s  目录=%s\n' "$VARIANT" "$ROOT"

sec "1. 运行环境"
if command -v docker >/dev/null 2>&1; then ok "docker CLI: $(docker --version 2>&1 | head -1)"
else bad "没有 docker CLI"; hint "先把 Docker 装好（或确认 PATH 里有 /usr/bin/docker）"; fi
if docker info >/dev/null 2>&1; then
  ok "docker 守护进程可用"
  SRV_ARCH="$(docker info --format '{{.Architecture}}' 2>/dev/null)"
  SRV_OS="$(docker info --format '{{.OSType}}' 2>/dev/null)"
  ok "守护进程架构: ${SRV_ARCH:-?}/${SRV_OS:-?}"
  case "$SRV_OS" in windows) warn "Docker 处于 Windows 容器模式：本镜像是 Linux 镜像，装不上也跑不了"; hint "Docker Desktop 右下角切到 Linux containers";; esac
else
  bad "docker 守护进程不可用"; hint "Docker Desktop 没启动，或当前用户不在 docker 组"
fi
command -v docker >/dev/null 2>&1 && { docker compose version >/dev/null 2>&1 && ok "compose v2: $(docker compose version --short 2>/dev/null)" || bad "缺少 docker compose v2 插件"; }
command -v curl >/dev/null 2>&1 && ok "curl 可用" || warn "没有 curl，后面的接口探活会跳过"

sec "2. 配置文件"
if [ -f .env ]; then ok ".env 存在"; else bad "没有 .env"; hint "./scripts/oc init"; fi
PASSWD="$(env_get OPENCODE_PASSWORD)"
[ -n "$PASSWD" ] && ok "OPENCODE_PASSWORD 已设置（长度 ${#PASSWD}）" || { bad "OPENCODE_PASSWORD 为空"; hint "./scripts/oc init 或手动填 .env"; }
VER="$(env_get OPENCODE_VERSION)"; VER="${VER:-2.4.3}"
REG="$(env_get OPENCODE_REGISTRY)"; REG="${REG:-ghcr.io}"
PORT="$(env_get OPENCODE_PORT)"; PORT="${PORT:-4096}"
BIND="$(env_get OPENCODE_BIND)"; BIND="${BIND:-127.0.0.1}"
ok "版本=${VER}  源=${REG}  监听=${BIND}:${PORT}"
CFG="$(env_get OPENCODE_CONFIG_DIR)"; CFG="${CFG:-./data/config}"
[ -f "$CFG/opencode.jsonc" ] && ok "全局配置模板在位：$CFG/opencode.jsonc" || warn "没有全局配置：$CFG/opencode.jsonc（$PWD）"
CONTAINER="$(dc ps -a --format '{{.Name}}' 2>/dev/null | head -1)"

sec "3. 换行符（Windows 转手过最容易坏在这）"
CRLF=0
while IFS= read -r f; do
  if grep -q $'\r' "$f" 2>/dev/null; then bad "CRLF 换行：$f"; CRLF=1; fi
done < <(find . -maxdepth 2 -type f \( -name '*.sh' -o -name '*.yml' -o -name '*.ps1' -o -name 'Dockerfile' \) -not -path './data/*' 2>/dev/null)
if [ "$CRLF" = 1 ]; then
  hint "在容器里这些文件会报 'no such file or directory' 或语法错"
  hint "修复： sed -i 's/\r\$//' scripts/*.sh scripts/oc docker-compose*.yml Dockerfile"
else
  ok "脚本与 compose 都是 LF 换行"
fi

DOCKER_OK=0
command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && DOCKER_OK=1
if [ "$DOCKER_OK" != 1 ]; then
  sec "4-7. 跳过（docker 不可用）"
  warn "没有可用的 docker 守护进程，镜像/容器/端口/日志这几节查不了"
  hint "装好或启动 Docker 后重跑本脚本；Windows 请切到 Linux containers 模式"
  sec "结论"
  printf '  通过 %s / 警告 %s / 失败 %s\n' "$PASS" "$WARN" "$FAIL"
  exit 1
fi

sec "4. 镜像"
if docker image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
  IARCH="$(docker image inspect "$IMAGE_TAG" --format '{{.Architecture}}' 2>/dev/null)"
  ok "镜像已在本地：$IMAGE_TAG（${IARCH}）"
  if [ -n "${SRV_ARCH:-}" ] && [ "$IARCH" != "$SRV_ARCH" ]; then
    bad "架构不匹配：镜像 ${IARCH} / 守护进程 ${SRV_ARCH}"
    hint "arm 机器（M 系列 Mac）跑 amd64 镜像会 exec format error"
    hint "解决：换 arm64 包，或 Docker Desktop 勾选「Use Rosetta for x86_64/amd64 emulation」"
  else
    ok "架构与守护进程一致"
  fi
  if docker run --rm "$IMAGE_TAG" --version >/dev/null 2>&1; then
    ok "镜像可执行：$(docker run --rm "$IMAGE_TAG" --version 2>/dev/null | head -1)"
  else
    bad "镜像在本地但跑不起来（exec format error / 损坏）"
    hint "试： docker run --rm $IMAGE_TAG --version  看具体报错"
  fi
else
  bad "本地没有镜像 $IMAGE_TAG"
  if [ "$VARIANT" = build ]; then
    hint "自建方案要基于基础镜像构建：基础镜像缺失说明 FROM 没命中本地"
    hint "先装离线包： ./scripts/load-bundle.sh dist/opencode-${VER}-docker.tar.gz"
    hint "或在线拉取： ./scripts/oc fetch-image"
  else
    hint "装离线包： ./scripts/load-bundle.sh   或在线拉取： ./scripts/oc pull"
  fi
fi

sec "5. compose 与容器"
if docker compose -f "$COMPOSE_FILE" config -q >/dev/null 2>&1; then ok "compose 解析通过：$(basename "$COMPOSE_FILE")"
else bad "compose 解析失败：$(dc config 2>&1 | tail -3 | tr '\n' ' ')"; fi
if docker info >/dev/null 2>&1; then
  NAME="$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -x opencode || true)"
  if [ -n "$NAME" ]; then
    STATUS="$(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}}' opencode 2>/dev/null)"
    HEALTH="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' opencode 2>/dev/null)"
    ok "容器存在：$STATUS  health=$HEALTH"
    case "$STATUS" in
      *restarting*|*exited*) bad "容器没在稳定运行 → 看下面第 7 节日志";;
    esac
    [ "$HEALTH" = "unhealthy" ] && warn "健康检查失败：多半是容器内端口没起或探活脚本缺失"
  else
    warn "没有名为 opencode 的容器（还没起过，或已经 down）"
  fi
fi
if [ "$BIND" = "0.0.0.0" ]; then warn "监听 0.0.0.0：局域网可直连，确认密码强度与防火墙"
else ok "监听 ${BIND}（推荐，走 SSH 隧道或反代）"; fi

sec "6. 接口"
BASE="http://127.0.0.1:${PORT}"
if command -v curl >/dev/null 2>&1; then
  C="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$BASE/api/info" 2>/dev/null)"
  case "$C" in
    401) ok "端口通，需要认证（HTTP 401）= 服务正常";;
    200) ok "端口通且免认证（HTTP 200）";;
    000) bad "端口 $PORT 无响应"; hint "容器没起来就 ./scripts/oc logs ；端口被别的程序占了就改 .env 的 OPENCODE_PORT";;
    *)   warn "返回 HTTP $C";;
  esac
  if [ -n "$PASSWD" ]; then
    C2="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u "opencode:$PASSWD" "$BASE/api/info" 2>/dev/null)"
    [ "$C2" = "200" ] && ok "密码校验通过（200）" || bad "带密码访问返回 HTTP $C2（密码不对？）"
  fi
else warn "没有 curl，跳过"; fi

sec "7. 容器日志（最后 30 行，报错通常就在这里）"
if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx opencode; then
  docker logs --tail 30 opencode 2>&1 | sed 's/^/      /'
  echo
  # 常见错误指纹
  LOGS="$(docker logs --tail 200 opencode 2>&1)"
  case "$LOGS" in
    *EACCES*|*"permission denied"*) bad "权限问题：容器内用户写不了挂载目录"
      hint "Linux： sudo chown -R $(env_get PUID || echo 1000):$(env_get PGID || echo 1000) data workspace"
      hint "或改用官方镜像方案（./scripts/oc up，容器内是 root）";;
  esac
  case "$LOGS" in
    *"exec format error"*) bad "架构不匹配（exec format error）"; hint "换 arm64 包 或 开 Rosetta";;
  esac
  case "$LOGS" in
    *"address already in use"*) bad "端口被占用"; hint "改 .env 的 OPENCODE_PORT，或停掉占用 $PORT 的进程";;
  esac
  case "$LOGS" in
    *"no such file or directory"*|*"not found"*) warn "有 not found / no such file：可能是 CRLF 或探活脚本没挂上";;
  esac
else
  echo "      （没有容器，无从取日志）"
fi

sec "结论"
printf '  通过 %s / 警告 %s / 失败 %s\n' "$PASS" "$WARN" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo "  有失败项：按上面的 → 提示逐条处理；处理不动就把整段输出贴给维护者。"
  exit 1
fi
if [ "$WARN" -gt 0 ]; then echo "  能跑，但有警告需要留意。"; exit 0; fi
echo "  一切正常。地址 http://127.0.0.1:${PORT}（用户 opencode，密码 ./scripts/oc password）"
