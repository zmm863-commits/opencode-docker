#!/usr/bin/env bash
# OpenCode 容器化 · 端到端验收脚本
# 在一台装了 Docker 的机器上跑，会真的起容器、真的探接口、真的重启一次。
#
#   ./scripts/verify.sh              # 验官方镜像方案
#   ./scripts/verify.sh build        # 验自建镜像方案（会先 build）
#   OC_SKIP_SMOKE=1 ./scripts/verify.sh   # 跳过免费模型冒烟（离线/无外网时用）
#
# 退出码：0 = 全部通过（允许有 WARN）；1 = 有 FAIL
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VARIANT="${1:-${OC_VARIANT:-official}}"
case "$VARIANT" in
  build) COMPOSE_FILE="$ROOT/docker-compose.build.yml" ;;
  *)     VARIANT=official; COMPOSE_FILE="$ROOT/docker-compose.yml" ;;
esac

PASS=0; FAIL=0; WARN=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
warn() { WARN=$((WARN+1)); printf '  \033[33mWARN\033[0m %s\n' "$*"; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

dc() { docker compose -f "$COMPOSE_FILE" "$@"; }
env_get() { [ -f .env ] && grep -E "^[[:space:]]*$1=" .env | tail -1 | cut -d= -f2- | sed 's/[[:space:]]*$//' || true; }

PORT="$(env_get OPENCODE_PORT)"; PORT="${PORT:-4096}"
BIND="$(env_get OPENCODE_BIND)"; BIND="${BIND:-127.0.0.1}"
case "$BIND" in 0.0.0.0|"") PROBE_HOST=127.0.0.1 ;; *) PROBE_HOST="$BIND" ;; esac
PASSWD="$(env_get OPENCODE_PASSWORD)"
BASE="http://${PROBE_HOST}:${PORT}"

step "0. 环境"
command -v docker >/dev/null 2>&1 && ok "docker: $(docker --version)" || { bad "找不到 docker"; exit 1; }
docker info >/dev/null 2>&1 && ok "docker 守护进程可用" || { bad "docker 守护进程不可用"; exit 1; }
dc version >/dev/null 2>&1 && ok "compose: $(docker compose version --short 2>/dev/null)" || { bad "缺少 docker compose v2"; exit 1; }
command -v curl >/dev/null 2>&1 && ok "curl 可用" || { bad "宿主机需要 curl 做接口探活"; exit 1; }
[ -f .env ] && ok ".env 存在" || { bad "缺少 .env，先跑 ./scripts/oc init"; exit 1; }
[ -n "$PASSWD" ] && ok "OPENCODE_PASSWORD 已设置" || { bad ".env 里 OPENCODE_PASSWORD 为空"; exit 1; }
echo "  方案：$VARIANT ($COMPOSE_FILE)"

step "1. compose 配置解析"
if dc config -q >/dev/null 2>&1; then ok "compose 文件语法/变量替换通过"
else bad "compose 配置解析失败：$(dc config 2>&1 | tail -3)"; fi

step "2. 拉起服务"
if [ "$VARIANT" = build ]; then
  if dc build >/dev/null 2>&1; then ok "自建镜像构建成功"; else bad "镜像构建失败（看 ./scripts/oc build 的输出）"; fi
fi
if dc up -d >/dev/null 2>&1; then ok "容器已启动"; else bad "容器启动失败"; fi

step "3. 等待就绪（最多 180 秒）"
ready=0
for _ in $(seq 1 60); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$BASE/api/info" 2>/dev/null || true)"
  if [ "$code" = "401" ] || [ "$code" = "200" ]; then ready=1; break; fi
  sleep 3
done
[ "$ready" = 1 ] && ok "端口 ${PORT} 已响应（HTTP $code）" || bad "端口 ${PORT} 180 秒内无响应"

step "4. 认证与接口"
code_no="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$BASE/api/info" || true)"
[ "$code_no" = "401" ] && ok "无密码访问 = 401（认证生效）" || bad "无密码访问返回 $code_no，期望 401"
hdr="$(curl -s -D - -o /dev/null --max-time 5 "$BASE/api/info" 2>/dev/null | tr -d '\r' | grep -i '^www-authenticate:' || true)"
case "$hdr" in *[Bb]asic*) ok "返回 WWW-Authenticate: Basic（浏览器会弹登录框）" ;; *) warn "没看到 Basic 认证头：$hdr" ;; esac
body="$(curl -s --max-time 5 -u "opencode:${PASSWD}" "$BASE/api/info" 2>/dev/null || true)"
if printf '%s' "$body" | grep -q '"version"'; then
  ver="$(printf '%s' "$body" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
  want="$(env_get OPENCODE_VERSION)"; want="${want:-2.4.3}"
  [ "$ver" = "$want" ] && ok "带密码访问 = 200，version=$ver（与 .env 一致）" \
                       || warn "带密码访问 = 200，但 version=$ver ≠ .env 的 $want"
else
  bad "带密码访问失败：$(printf '%s' "$body" | head -c 200)"
fi
code_root="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u "opencode:${PASSWD}" "$BASE/" || true)"
[ "$code_root" = "200" ] && ok "Web UI 首页可访问（HTTP 200）" || bad "Web UI 首页返回 $code_root"

# 4.5 一次性登录链接（浏览器真正走的那条路）
pcode="$(curl -s -X POST --max-time 6 -u "opencode:${PASSWD}" "$BASE/api/pair" 2>/dev/null | sed -n 's/.*"code":"\([^"]*\)".*/\1/p')"
if [ -n "$pcode" ]; then
  ok "能签发配对码（POST /api/pair）"
  hdrs="$(curl -s -D - -o /dev/null --max-time 6 -H 'Accept: text/html' "$BASE/auth/connect/$pcode" 2>/dev/null | tr -d '\r')"
  printf '%s' "$hdrs" | grep -q '^HTTP/.* 302' && ok "配对链接跳转 302 → /" || warn "配对链接没有 302"
  printf '%s' "$hdrs" | grep -qi '^set-cookie:.*opencode_session' && ok "配对后写入会话 cookie（浏览器点开即登录）" || warn "没看到 opencode_session cookie"
  printf '%s' "$hdrs" | grep -qi 'Max-Age=2592000' && ok "会话 cookie 有效期 30 天" || warn "cookie 有效期与预期不同"
  again="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "$BASE/auth/connect/$pcode" || true)"
  [ "$again" = "401" ] && ok "配对码一次性（重复兑换 = 401）" || warn "配对码重复兑换返回 $again，期望 401"
else
  bad "无法签发配对码（POST /api/pair）"
fi

step "5. 容器内部与挂载"
paths="$(dc exec -T opencode opencode debug paths 2>/dev/null || true)"
if [ -n "$paths" ]; then
  ok "容器内 opencode 可执行"
  printf '%s\n' "$paths" | sed 's/^/    /'
  if [ "$VARIANT" = build ]; then
    printf '%s' "$paths" | grep -q '/home/opencode' && ok "家目录 = /home/opencode（非 root 方案）" || bad "家目录不是 /home/opencode"
  else
    printf '%s' "$paths" | grep -q '/root' && ok "家目录 = /root（官方镜像方案）" || bad "家目录不是 /root"
  fi
else
  bad "容器内 opencode debug paths 无输出"
fi

marker=".oc-verify-$$"
if dc exec -T opencode sh -c "touch /workspace/$marker" >/dev/null 2>&1; then
  if [ -f "$ROOT/$(env_get WORKSPACE_DIR || echo ./workspace)/$marker" ] || [ -f "./workspace/$marker" ]; then
    ok "工作区双向可写（容器内建文件，宿主机可见）"
  else
    warn "容器内写入成功，但宿主机看不到（检查 WORKSPACE_DIR 绑定路径）"
  fi
else
  bad "容器内无法写 /workspace"
fi
rm -f "./workspace/$marker" 2>/dev/null || true

if [ "$VARIANT" = build ]; then
  uc="$(dc exec -T opencode id -u 2>/dev/null | tr -d '\r')"
  [ "${uc:-0}" != "0" ] && ok "容器内以非 root 运行（uid=$uc）" || bad "容器内仍是 root"
  gv="$(dc exec -T opencode git --version 2>/dev/null | tr -d '\r')"
  [ -n "$gv" ] && ok "$gv" || bad "容器内没有 git"
  bv="$(dc exec -T opencode bash -c 'echo bash-ok' 2>/dev/null | tr -d '\r')"
  [ "$bv" = "bash-ok" ] && ok "容器内有 bash" || bad "容器内没有 bash"
  cv="$(dc exec -T opencode curl --version 2>/dev/null | head -1 | tr -d '\r')"
  [ -n "$cv" ] && ok "$cv" || bad "容器内没有 curl"
else
  warn "官方镜像底座是 Alpine/busybox：无 git/bash/curl（要这些能力请用自建镜像方案）"
fi

step "6. 持久化（重启后数据还在）"
db1="$(find ./data -name 'opencode.db' -printf '%s %p\n' 2>/dev/null | head -1 || true)"
dc restart >/dev/null 2>&1 || true
sleep 8
db2="$(find ./data -name 'opencode.db' -printf '%s %p\n' 2>/dev/null | head -1 || true)"
if [ -n "$db2" ]; then ok "重启后会话库仍在：$db2"; else bad "重启后找不到 opencode.db（数据卷没挂对？）"; fi
[ -n "$db1" ] && [ -n "$db2" ] && warn "重启前大小: ${db1%% *}B → 重启后: ${db2%% *}B"
code_after="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -u "opencode:${PASSWD}" "$BASE/api/info" || true)"
[ "$code_after" = "200" ] && ok "重启后接口恢复正常" || bad "重启后接口异常（HTTP $code_after）"

step "7. 零密钥冒烟（真实跑一次 agent 任务）"
if [ "${OC_SKIP_SMOKE:-0}" = "1" ]; then
  warn "OC_SKIP_SMOKE=1，跳过"
else
  out="$(timeout 180 docker compose -f "$COMPOSE_FILE" exec -T opencode opencode --server http://127.0.0.1:4096 \
        run --model opencode/big-pickle "用 shell 执行 echo oc-smoke-ok，只回复命令输出" 2>&1 | tail -20 || true)"
  if printf '%s' "$out" | grep -q 'oc-smoke-ok'; then
    ok "免费模型任务成功，shell 工具输出被 agent 读到"
  else
    warn "冒烟未通过（可能是外网/免费模型不可用，不影响容器本身）：$(printf '%s' "$out" | tail -2 | tr '\n' ' ')"
  fi
fi

step "结果"
printf '  PASS %s / FAIL %s / WARN %s\n' "$PASS" "$FAIL" "$WARN"
if [ "$FAIL" -gt 0 ]; then
  echo "  ✗ 有失败项，看日志：docker compose -f $COMPOSE_FILE logs --tail 100"
  exit 1
fi
echo "  ✓ 验收通过。地址 $BASE （用户 opencode）"
exit 0
