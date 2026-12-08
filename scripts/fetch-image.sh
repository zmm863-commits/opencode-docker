#!/usr/bin/env bash
# OpenCode 容器化 · 镜像获取（先测速挑最快的源，再拉、验摘要、打规范名）
#
# 直连 ghcr.io 在国内常见两种病：拉 132MB 大层中途被掐断（unexpected EOF）、
# 或者能拉但只有几十 KB/s。所以这里不写死顺序，而是**每次先量一遍**，
# 从最快的源开始拉，失败自动退到下一个；拉完比对镜像索引摘要，对不上一律拒绝。
#
#   ./scripts/fetch-image.sh                 # 测速 + 拉 + 校验 + 打标签
#   ./scripts/fetch-image.sh 2.4.3           # 指定版本
#   ./scripts/fetch-image.sh --bench         # 只测速，不拉（看看哪个源快）
#   ./scripts/fetch-image.sh --no-bench      # 跳过测速，按列出顺序试
#   OC_MIRRORS="ghcr.nju.edu.cn ghcr.dockerproxy.net" ./scripts/fetch-image.sh
#   OC_PLATFORM=linux/arm64 ./scripts/fetch-image.sh
#
# 安全：镜像是内容寻址的，索引摘要一致即字节一致。已知版本内置官方摘要做硬校验，
# 未知版本会打印实际摘要并要求你自行核对（不静默通过）。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MODE=pull
ARGS=()
for a in "$@"; do
  case "$a" in
    --bench|--benchmark) MODE=bench ;;
    --no-bench)          MODE=pull; NO_BENCH=1 ;;
    -h|--help)           sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                   ARGS+=("$a") ;;
  esac
done
VERSION="${ARGS[0]:-}"
if [ -z "$VERSION" ] && [ -f .env ]; then
  VERSION="$(grep -E '^[[:space:]]*OPENCODE_VERSION=' .env | tail -1 | cut -d= -f2- | tr -d '[:space:]')"
fi
VERSION="${VERSION:-2.4.3}"

REPO="anomalyco/opencode"
CANON="ghcr.io/${REPO}:${VERSION}"
MIRRORS="${OC_MIRRORS:-ghcr.io ghcr.nju.edu.cn ghcr.dockerproxy.net ghcr.m.daocloud.io}"
NO_BENCH="${NO_BENCH:-0}"
PROBE_BYTES="${OC_PROBE_BYTES:-8388608}"   # 每个源测速采样 8 MB
PROBE_SECS="${OC_PROBE_SECS:-12}"

info() { printf '\033[36m· %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || die "宿主机需要 curl（测速与分析镜像源用）"

# ---------- 已知版本的摘要表（用于校验来源，避免第三方源换包） ----------
known_index_digest() {
  case "$1" in
    2.4.3) echo "sha256:e16d98088cf804b7a8f363458b668e9a2c9b9f2a5916750e92fe597b5fda8c01" ;;
    *)     echo "" ;;
  esac
}
known_big_layer() {  # 版本 → 最大层的 digest（测速用）
  case "$1" in
    2.4.3) echo "sha256:e2cb94b31176ae3f686cfe1e25ad1ca660fa2da89362bb1c003bc4dbcf58844a" ;;
    *)     echo "" ;;
  esac
}

# ---------- 带 401 换票的 curl 包装 ----------
# 用法：reg_get <host> <path> [额外 curl 参数...] ；输出响应体
reg_get() {
  local host="$1" path="$2"; shift 2
  local url="https://${host}${path}" hdr tok
  hdr="$(curl -s -o /dev/null -D - -m 15 "$@" "$url" 2>/dev/null || true)"
  case "$hdr" in
    *" 401 "*|*" 401"*)
      local realm service scope
      realm="$(printf '%s' "$hdr" | tr -d '\r' | sed -n 's/.*realm="\([^"]*\)".*/\1/p' | head -1)"
      service="$(printf '%s' "$hdr" | tr -d '\r' | sed -n 's/.*service="\([^"]*\)".*/\1/p' | head -1)"
      scope="$(printf '%s' "$hdr" | tr -d '\r' | sed -n 's/.*scope="\([^"]*\)".*/\1/p' | head -1)"
      [ -n "$realm" ] || { curl -sS -L -m 20 "$@" "$url" 2>/dev/null; return $?; }
      tok="$(curl -sS -m 15 "${realm}?service=${service}&scope=${scope}" 2>/dev/null \
             | sed -n 's/.*"token":"\([^"]*\)".*/\1/p' | head -1)"
      [ -n "$tok" ] && curl -sS -L -m 25 -H "Authorization: Bearer ${tok}" "$@" "$url" 2>/dev/null
      return $?
      ;;
    *) curl -sS -L -m 25 "$@" "$url" 2>/dev/null ;;
  esac
}

blob_digest() {  # 取要测速的目标 blob（优先内置表，其次问 registry）
  local d; d="$(known_big_layer "$VERSION")"
  if [ -n "$d" ]; then echo "$d"; return 0; fi
  command -v python3 >/dev/null 2>&1 || { echo ""; return 0; }
  local host="${1:-ghcr.io}"
  reg_get "$host" "/v2/${REPO}/manifests/${VERSION}" -H 'Accept: application/vnd.oci.image.index.v1+json' \
    | python3 -c '
import sys,json
try:
    idx=json.load(sys.stdin)
    ms=idx.get("manifests") or []
    amd=" ".join(sys.argv[1:])
    tgt=[m for m in ms if (m.get("platform") or {}).get("architecture") in (("arm64",) if "arm64" in amd else ("amd64",))]
    print(tgt[0]["digest"] if tgt else "", end="")
except Exception:
    print("", end="")
' "${OC_PLATFORM:-linux/amd64}"
}

probe_manifest() {  # $1=host → 200/其它（走 reg_get，自动处理需要换票的源）
  reg_get "$1" "/v2/${REPO}/manifests/${VERSION}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    -o /dev/null -w '%{http_code}' | tail -c 3
}

bench_speed() {  # $1=host $2=blob → 输出 MB/s（0 表示不可用）
  local host="$1" blob="$2" out bytes speed
  [ -n "$blob" ] || { echo "0"; return; }
  out="$(reg_get "$host" "/v2/${REPO}/blobs/${blob}" \
          -r "0-$((PROBE_BYTES - 1))" \
          -H 'Accept: application/vnd.oci.image.layer.v1.tar+gzip' \
          --max-time "$PROBE_SECS" \
          -o /dev/null -w '%{size_download} %{speed_download}' 2>/dev/null)"
  bytes="$(echo "$out" | awk '{print $1}')"; speed="$(echo "$out" | awk '{print $2}')"
  # 采样太短（<1MB）视为不可用；否则按字节/秒折算 MB/s
  if [ -z "${bytes:-}" ] || [ "${bytes:-0}" -lt 1048576 ]; then echo "0"; else
    awk -v s="${speed:-0}" 'BEGIN{printf "%.2f", s/1048576}'
  fi
}

echo
info "目标版本：${VERSION}   （平台 ${OC_PLATFORM:-宿主机默认}）"
BLOB="$(blob_digest)"
EXPECTED="$(known_index_digest "$VERSION")"
[ -n "$EXPECTED" ] || warn "版本 ${VERSION} 未内置官方摘要，稍后只打印实际摘要供你核对"

# ---------- 测速 ----------
RANKED=""
if [ "$NO_BENCH" != "1" ]; then
  printf '\n\033[1m== ① 各源测速（每源采样 %s MB）==\033[0m\n' "$(awk -v b="$PROBE_BYTES" 'BEGIN{printf "%.0f", b/1048576}')"
  for m in $MIRRORS; do
    code="$(probe_manifest "$m")"
    if [ "$code" != "200" ]; then
      printf '  %-24s 不可用（manifest=%s）\n' "$m" "$code"
      continue
    fi
    sp="$(bench_speed "$m" "$BLOB")"
    printf '  %-24s %s MB/s\n' "$m" "$sp"
    if awk -v s="$sp" 'BEGIN{exit !(s>0)}'; then
      RANKED="${RANKED}${sp} ${m}"$'\n'
    fi
  done
  if [ "$MODE" = "bench" ]; then
    echo
    [ -n "$RANKED" ] && { echo "按实测速度排序："; printf '%s' "$RANKED" | sort -rn | awk '{printf "  %-24s %s MB/s\n", $2, $1}'; } \
                     || echo "  没有一个源通过测速"
    exit 0
  fi
  [ -n "$RANKED" ] || warn "测速全部失败，退回按列出顺序逐个试"
  ORDER="$(printf '%s' "$RANKED" | sort -rn | awk '{print $2}')"
  [ -n "$ORDER" ] && MIRRORS="$ORDER ${MIRRORS}"
fi

# ---------- 拉取 ----------
command -v docker >/dev/null 2>&1 || die "找不到 docker（本机只做测速用请加 --bench）"
docker info >/dev/null 2>&1 || die "docker 守护进程不可用"

PLATFORM_ARG=()
[ -n "${OC_PLATFORM:-}" ] && PLATFORM_ARG=(--platform "${OC_PLATFORM}")

pulled=""
for reg in $MIRRORS; do
  ref="${reg}/${REPO}:${VERSION}"
  printf '\n\033[1m== ② 拉取 %s ==\033[0m\n' "$ref"
  for i in 1 2; do
    if docker pull "${PLATFORM_ARG[@]}" "$ref" 2>&1 | tail -3; then
      if docker image inspect "$ref" >/dev/null 2>&1; then pulled="$ref"; break 2; fi
    fi
    [ "$i" -lt 2 ] && { warn "失败，8 秒后重试"; sleep 8; }
  done
  warn "该源不可用，换下一个"
done

[ -n "$pulled" ] || {
  cat <<'TIP'
所有源都失败了。剩下的路：
  1) 给 docker 守护进程配代理（Linux：/etc/systemd/system/docker.service.d/proxy.conf → systemctl daemon-reload && restart docker；
     Docker Desktop：Settings → Resources → Proxies）
  2) 借网络好的机器 docker save → 拷 → docker load
  3) 降低 docker 并发再试（大层单文件，并发过高更易被掐断）：
       /etc/docker/daemon.json  {"max-concurrent-downloads": 2}
TIP
  exit 1
}

# ---------- 校验 ----------
printf '\n\033[1m== ③ 校验与打标签 ==\033[0m\n'
D="$(docker image inspect "$pulled" --format '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null \
      | sed -n 's/.*@\(sha256:[0-9a-f]\{64\}\).*/\1/p' | head -1)"
echo "  来源     : $pulled"
echo "  实际摘要 : ${D:-取不到}"
[ -n "$EXPECTED" ] && echo "  官方摘要 : $EXPECTED"
arch="$(docker image inspect "$pulled" --format '{{.Architecture}}/{{.Os}}' 2>/dev/null)"
entry="$(docker image inspect "$pulled" --format '{{json .Config.Entrypoint}}' 2>/dev/null)"
echo "  平台/入口: ${arch}  ${entry}"

if [ -z "$EXPECTED" ]; then
  warn "无内置摘要可比，请自行与官方 registry 的 manifest 摘要核对"
elif [ "$D" = "$EXPECTED" ]; then
  ok "摘要一致：与官方镜像字节相同"
elif [ -z "$D" ]; then
  warn "拿不到本地摘要，跳过硬校验（来源是否可信需你自己判断）"
else
  die "摘要不一致，拒绝打标签！$pulled 可能缓存了旧内容或被篡改"
fi

if [ "$pulled" != "$CANON" ]; then
  docker tag "$pulled" "$CANON" && ok "已打标签：$CANON（compose 不用改）"
else
  ok "本地已是规范名：$CANON"
fi
printf '\n下一步：./scripts/oc up    或    ./scripts/oc build && ./scripts/oc up build\n'
