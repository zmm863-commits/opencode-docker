#!/usr/bin/env bash
# 在目标机装载离线镜像包（不联网、不碰任何 registry）
#
#   ./scripts/load-bundle.sh                          # 默认找 dist 里的包
#   ./scripts/load-bundle.sh /path/opencode-2.4.3-docker.tar.gz
#
# 做的事：校验文件完整性（sha256 + gzip）→ docker load → 校验镜像 → 打印下一步
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FILE="${1:-}"
if [ -z "$FILE" ]; then
  FILE="$(ls -1t dist/opencode-*-docker.tar.gz 2>/dev/null | head -1)"
fi
[ -n "$FILE" ] && [ -f "$FILE" ] || { echo "找不到离线包：请把 dist/opencode-*-docker.tar.gz 拷到本机后指定路径" >&2; exit 1; }

EXPECT="${OC_BUNDLE_SHA256:-375ced5144aac21163d7fe1a721e929ab83813488192ac9449b484f5aeb584b5}"

info() { printf '\033[36m· %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "找不到 docker"
docker info >/dev/null 2>&1 || die "docker 守护进程不可用"

info "文件：$FILE  ($(du -h "$FILE" | cut -f1))"

if command -v sha256sum >/dev/null 2>&1; then
  SUM="$(sha256sum "$FILE" | cut -d' ' -f1)"
elif command -v shasum >/dev/null 2>&1; then
  SUM="$(shasum -a 256 "$FILE" | cut -d' ' -f1)"
else
  SUM=""; warn "没有 sha256sum/shasum，跳过校验"
fi
if [ -n "$SUM" ]; then
  echo "  sha256: $SUM"
  if [ "$SUM" != "$EXPECT" ]; then
    if [ "${OC_SKIP_SHA:-0}" = "1" ]; then
      warn "摘要与内置值不同（已按 OC_SKIP_SHA=1 继续）"
    else
      die "摘要不一致：文件在传输中损坏或被替换。重传一遍，确认真的是这个包"
    fi
  else
    ok "摘要一致"
  fi
fi

if command -v gzip >/dev/null 2>&1; then
  gzip -t "$FILE" 2>/dev/null && ok "gzip 完整性通过" || die "gzip 校验失败：文件不完整"
fi

info "装载镜像（docker load，约 10~30 秒）"
docker load -i "$FILE" || die "docker load 失败：看上面的报错；若是 'invalid tar header'，先解压再装：tar -xzf \"$FILE\" 得到 image.tar 后 docker load -i image.tar"

echo
docker image inspect ghcr.io/anomalyco/opencode:2.4.3 \
  --format '  镜像: {{.RepoTags}}  平台: {{.Architecture}}/{{.Os}}  入口: {{json .Config.Entrypoint}}' 2>/dev/null \
  || warn "没找到 ghcr.io/anomalyco/opencode:2.4.3，看 docker images 里实际名字"

if docker run --rm ghcr.io/anomalyco/opencode:2.4.3 --version >/dev/null 2>&1; then
  ok "镜像可执行：$(docker run --rm ghcr.io/anomalyco/opencode:2.4.3 --version 2>/dev/null | head -1)"
else
  warn "镜像装载了但执行自检失败（可能是跨架构：本机架构与包不一致）"
fi

# 离线包装的是 ghcr.io 官方名。若 .env 把源改成了镜像站，自建镜像的 FROM 会去镜像站拉，
# 等于绕开这份离线镜像 —— 这里提前拦一句。
if [ -f .env ]; then
  REG="$(grep -E '^[[:space:]]*OPENCODE_REGISTRY=' .env | tail -1 | cut -d= -f2- | tr -d '[:space:]')"
  if [ -n "$REG" ] && [ "$REG" != "ghcr.io" ]; then
    warn ".env 里 OPENCODE_REGISTRY=${REG}：自建镜像构建会去 ${REG} 拉基础镜像，绕开离线包"
    warn "想全程离线就改回 ghcr.io：sed -i 's/^OPENCODE_REGISTRY=.*/OPENCODE_REGISTRY=ghcr.io/' .env"
  fi
fi

cat <<EOF

下一步：
  ./scripts/oc up build      # 用自建镜像启动；构建时 FROM 命中本地镜像，全程不联网
  # 或在你的面板里直接点「构建」——只要它不带 --pull，也不会再拉取
  docker compose exec opencode opencode --version     # 起来后自检
EOF
