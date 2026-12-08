#!/bin/sh
# OpenCode 容器内探活。
#
# 判定标准：serve 在监听且能返回 HTTP 响应。
# 不带密码访问 /api/info 会得到 401（www-authenticate: Basic realm="Secure Area"），
# 那同样说明服务活着；只有连接被拒才是真不健康。
#
# 官方镜像底座是 Alpine/busybox：没有 curl，只有 busybox wget；自建镜像有 curl。
# 两条分支都实现，同一份脚本通吃两种镜像。
set -u

PORT="${OPENCODE_CONTAINER_PORT:-4096}"
URL="http://127.0.0.1:${PORT}/api/info"

alive_code() {
  case "$1" in
    200|204|301|302|401|403) return 0 ;;
    *) return 1 ;;
  esac
}

if command -v curl >/dev/null 2>&1; then
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 "$URL" 2>/dev/null || true)
  if alive_code "$code"; then
    exit 0
  fi
  echo "unhealthy: curl got code=${code:-none} from ${URL}"
  exit 1
fi

if command -v wget >/dev/null 2>&1; then
  # busybox wget：-S 把响应头打到 stderr，能拿到状态行即视为存活
  if wget -S -O /dev/null -T 4 "$URL" 2>&1 | grep -q 'HTTP/'; then
    exit 0
  fi
  echo "unhealthy: wget could not reach ${URL}"
  exit 1
fi

echo "unhealthy: neither curl nor wget is available in this image"
exit 1
