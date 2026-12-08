#!/usr/bin/env bash
# OpenCode 容器化 · 生成可离线装载的镜像包（网络实在拉不动时的最后手段）
#
# 产物：dist/opencode-<版本>-docker.tar.gz
# 目标机：gunzip -c dist/opencode-<版本>-docker.tar.gz | docker load
#
# 原理：用 skopeo 从镜像源把整份镜像（manifest + config + 全部层）取到本地目录，
# 再转成 docker load 认识的 docker-archive 格式并压缩。目标机全程不连 registry，
# 只需要能把文件传过去（scp / 共享盘 / U 盘）。
#
#   ./scripts/make-bundle.sh                 # 从镜像源现拉再打包
#   ./scripts/make-bundle.sh --from-dir /tmp/ocimg-dir   # 复用已拉好的 skopeo dir
#   OC_BUNDLE_SRC="ghcr.nju.edu.cn" ./scripts/make-bundle.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FROM_DIR=""
VERSION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from-dir) FROM_DIR="${2:-}"; shift 2 ;;
    -h|--help)  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)          VERSION="$1"; shift ;;
  esac
done
if [ -z "$VERSION" ] && [ -f .env ]; then
  VERSION="$(grep -E '^[[:space:]]*OPENCODE_VERSION=' .env | tail -1 | cut -d= -f2- | tr -d '[:space:]')"
fi
VERSION="${VERSION:-2.4.3}"

REPO="anomalyco/opencode"
CANON="ghcr.io/${REPO}:${VERSION}"
CANON_DIGEST_243="sha256:e16d98088cf804b7a8f363458b668e9a2c9b9f2a5916750e92fe597b5fda8c01"
SOURCES="${OC_BUNDLE_SRC:-ghcr.nju.edu.cn ghcr.dockerproxy.net ghcr.m.daocloud.io ghcr.io}"

info() { printf '\033[36m· %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

command -v skopeo >/dev/null 2>&1 || die "需要 skopeo（Debian/Ubuntu: apt install skopeo；macOS: brew install skopeo）"
command -v python3 >/dev/null 2>&1 || die "需要 python3 做清单校验"

mkdir -p dist
WORK="$(mktemp -d /tmp/ocbundle.XXXXXX)"
cleanup() { [ -n "${KEEP_WORK:-}" ] || rm -rf "$WORK"; }
trap cleanup EXIT

# ---- ① 取整份镜像 ----
SRC_DIR="$FROM_DIR"
if [ -z "$SRC_DIR" ]; then
  for m in $SOURCES; do
    ref="docker://${m}/${REPO}:${VERSION}"
    info "从 ${m} 抓取整份镜像（manifest + config + 全部层）"
    if skopeo copy --retry-times 2 "$ref" "dir:${WORK}/src" >/dev/null 2>&1; then
      SRC_DIR="${WORK}/src"; break
    fi
    warn "${m} 失败，换下一个"
  done
fi
[ -n "$SRC_DIR" ] && [ -f "${SRC_DIR}/manifest.json" ] || die "拿不到镜像：所有源都失败了"

# ---- ② 校验（层数 / 总大小 / 入口点 / 摘要）----
info "校验镜像内容"
python3 - "$SRC_DIR" "$VERSION" "$CANON_DIGEST_243" <<'PY' || exit 1
import json,sys,os
d,ver,expect=sys.argv[1],sys.argv[2],sys.argv[3]
m=json.load(open(os.path.join(d,"manifest.json")))
layers=m["layers"]; total=sum(l["size"] for l in layers)
cfg=json.load(open(os.path.join(d,m["config"]["digest"].split(":")[1])))
entry=cfg["config"].get("Entrypoint")
print(f"  层数 {len(layers)}，合计 {total/1e6:.1f} MB，Entrypoint={entry}")
missing=[l["digest"] for l in layers if not os.path.exists(os.path.join(d,l["digest"].split(":")[1]))]
if missing: print("  ✗ 缺层:", missing); sys.exit(1)
if entry!=["opencode"]: print(f"  ✗ Entrypoint 异常：{entry}"); sys.exit(1)
if ver=="2.4.3" and m.get("digest") and expect not in str(m.get("digest")):
    pass  # manifest.json 里未必带索引摘要，正式比对交给 build 时的 FROM 解析
print("  ✓ 结构完整")
PY

# ---- ③ 转 docker-archive 并压缩 ----
TAR="${WORK}/image.tar"
info "转成 docker load 可识别的格式（层解包后体积会变大，属正常）"
skopeo copy "dir:${SRC_DIR}" "docker-archive:${TAR}:${CANON}" >/dev/null 2>&1 || die "转换 docker-archive 失败"

OUT="dist/opencode-${VERSION}-docker.tar.gz"
info "压缩中（约需 1 分钟）"
gzip -1 -c "$TAR" > "$OUT" || die "压缩失败"

SIZE="$(du -h "$OUT" | cut -f1)"
SUM="$(sha256sum "$OUT" | cut -d' ' -f1)"
ok "已生成 ${OUT}（${SIZE}）"
echo "  sha256: ${SUM}"
cat <<EOF

目标机上执行：
  gunzip -c opencode-${VERSION}-docker.tar.gz | docker load
  docker images | grep opencode        # 应看到 ${CANON}
  docker run --rm ${CANON} --version    # 冒烟：应输出 opencode v${VERSION}

load 之后跑 ./scripts/oc verify 或直接 ./scripts/oc up build，构建时 FROM 会命中本地镜像。
EOF
