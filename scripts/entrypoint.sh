#!/bin/sh
# OpenCode 自建镜像入口：先修挂载目录属主，再降权到 opencode 运行。
#
# 为什么需要：NAS（极空间 / 群晖 / TrueNAS）的 GUI 建容器时，挂载目录常由 root 创建，
# 或者在界面上被设成「只读」；而镜像里的 opencode 用户是 UID 1000 —— 直接启动就是：
#   EACCES: permission denied, mkdir '/home/opencode/.local/share/opencode/log'
# 本脚本以 root 起手：修属主 → 用目标用户探一次写权限 → 通过则 su-exec 降权执行，
# 不通过就打印人话报错直接退出（避免每分钟重启刷栈）。
set -u

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"
HOME_DIR="${HOME:-/home/opencode}"
DATA_DIR="$HOME_DIR/.local/share/opencode"
DIRS="$DATA_DIR $HOME_DIR/.config/opencode $HOME_DIR/.local/state/opencode"

say_err() { echo "$*" >&2; }

explain_and_die() {
  say_err ""
  say_err "✗ OpenCode 启动失败：$DATA_DIR 写不进去（EACCES）"
  say_err "  三种常见原因，按顺序试："
  say_err "   1) NAS 界面上把这个挂载设成了『只读』→ 改成『读写』再启动"
  say_err "   2) 挂载目录属主是 root，而容器内用户是 UID ${PUID} → 在宿主机执行："
  say_err "        chown -R ${PUID}:${PGID} <你挂进来的那个目录>"
  say_err "   3) 不想改属主 → 在 NAS 的容器设置里把用户改成 0:0（以 root 运行）"
  say_err "  只想先验证能不能起来：把这个挂载删掉（数据不持久，但能启动）。"
  exit 1
}

# 以目标用户身份探测：能建目录、能写文件
probe_write() {
  su-exec "${PUID}:${PGID}" sh -c '
    d="$1"
    mkdir -p "$d/log" 2>/dev/null || exit 1
    : > "$d/.oc-write-test" 2>/dev/null || exit 1
    rm -f "$d/.oc-write-test" 2>/dev/null
    exit 0
  ' _ "$DATA_DIR"
}

probe_write_self() {
  mkdir -p "$DATA_DIR/log" 2>/dev/null || return 1
  : > "$DATA_DIR/.oc-write-test" 2>/dev/null || return 1
  rm -f "$DATA_DIR/.oc-write-test" 2>/dev/null
  return 0
}

# PUID=0 = 明确要求以 root 运行（NAS 上挂载目录归 root 时的省事模式）
if [ "$PUID" = "0" ]; then
  explain_root() { say_err "· 以 root 运行（PUID=0），不做降权；数据目录属主将保持 root"; }
  explain_root
  exec "${OC_BIN:-opencode}" "$@"
fi

if [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
  # 1) 尽量把数据目录交给目标用户（只读挂载会失败，跳过即可）
  for d in $DIRS; do
    [ -d "$d" ] || continue
    if chown "${PUID}:${PGID}" "$d" 2>/dev/null; then
      chown -R "${PUID}:${PGID}" "$d" 2>/dev/null || true
    else
      say_err "· ${d} 属主改不动（可能是只读挂载），继续尝试"
    fi
  done
  # 工作区可能很大，只对齐顶层目录，别递归拖慢启动
  [ -d /workspace ] && chown "${PUID}:${PGID}" /workspace 2>/dev/null || true
  # 2) 目标用户可用就探写并降权
  if su-exec "${PUID}:${PGID}" true 2>/dev/null; then
    probe_write || explain_and_die
    exec su-exec "${PUID}:${PGID}" "${OC_BIN:-opencode}" "$@"
  fi
  say_err "· 容器内没有 UID ${PUID} 的用户，退化为 root 直接运行"
  exec "${OC_BIN:-opencode}" "$@"
fi

# 本来就不是 root（GUI 指定了用户）：只能自己探
probe_write_self || explain_and_die
exec "${OC_BIN:-opencode}" "$@"
