# syntax=docker/dockerfile:1
# OpenCode 容器化 · 自建镜像
#
# 在官方发布镜像之上补两件事：
#   1) git / bash / curl / jq / ssh 等基础工具
#      上游镜像底座是 Alpine + busybox，实测只有 /bin/sh、ripgrep，
#      没有 git（快照、worktree、diff 相关能力会退化）也没有 bash / curl。
#   2) 非 root 用户（默认 UID/GID 1000），避免 agent 在工作区里写出的文件
#      在宿主机上全变成 root 所有。
#
# 构建： ./scripts/oc build        （等价 docker compose -f docker-compose.build.yml build）
# 版本： 用 --build-arg OPENCODE_VERSION=2.4.3 切换，基础镜像跟着变。
ARG OPENCODE_REGISTRY=ghcr.io
ARG OPENCODE_VERSION=2.4.3
# 换源：直连 ghcr.io 拉大层被掐断时，用 --build-arg OPENCODE_REGISTRY=ghcr.nju.edu.cn
FROM ${OPENCODE_REGISTRY}/anomalyco/opencode:${OPENCODE_VERSION}

# 上游 ENTRYPOINT 是 ["opencode"]；本文件末尾会换成 oc-entrypoint，先修权限再降权执行。
USER root

ARG PUID=1000
ARG PGID=1000

# tzdata：让 TZ 生效（Alpine 默认没有时区数据库）
# openssh-client：agent 需要 git@ 或 scp 时不用再装
# git 的 safe.directory 在容器里放开：宿主机 UID 与容器内 UID 不一致时
# git 会把挂载目录判为"可疑所有权"，直接拒绝操作。
RUN apk add --no-cache \
        bash \
        git \
        curl \
        jq \
        less \
        nano \
        procps \
        openssh-client \
        su-exec \
        tzdata \
        unzip \
    && rm -rf /var/cache/apk/* \
    && git config --system --add safe.directory '*'

# 非 root 用户 + /workspace 预建（compose 挂载时会覆盖该目录，无妨）
RUN addgroup -g "${PGID}" opencode 2>/dev/null || true \
    && adduser -D -u "${PUID}" -G opencode -h /home/opencode -s /bin/bash opencode \
    && mkdir -p /workspace \
    && chown opencode:opencode /workspace

# 探活脚本烘进镜像（官方镜像方案是挂载进来，自建镜像不需要挂）
COPY --chmod=0755 scripts/healthcheck.sh /usr/local/bin/oc-healthcheck
# 入口脚本：以 root 起手修挂载目录属主，再降权到 PUID 运行（解决 NAS 挂载 EACCES）
COPY --chmod=0755 scripts/entrypoint.sh /usr/local/bin/oc-entrypoint

# 保留 root 作为入口执行者，由 oc-entrypoint 立刻降权到 PUID（默认 1000）
USER root
ENV HOME=/home/opencode
WORKDIR /workspace
EXPOSE 4096

ENTRYPOINT ["/usr/local/bin/oc-entrypoint"]
# compose 里的 command 会作为 opencode 的参数：["serve","--hostname","0.0.0.0","--port","4096"]
