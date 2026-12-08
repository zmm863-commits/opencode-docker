# OpenCode 容器化

把 [OpenCode](https://opencode.ai)（开源 AI 编码 agent）封装成可长期运行的 Docker 服务：
浏览器打开 Web UI、脚本调 HTTP API、agent 在固定工作目录里干活，会话与配置全部落盘持久化。

> **在极空间 / 群晖上部署，或者要发给别人照做？** 直接看
> [《极空间一条线部署指南》](docs/极空间一条线部署指南.md)——固定端口、一份 YAML、一张报错对照表，
> 只讲一条路，不需要命令行。

配套：[Dockerfile](Dockerfile) · [docker-compose.yml](docker-compose.yml) · [docker-compose.build.yml](docker-compose.build.yml) · [运维脚本](scripts/oc) · [端到端验收](scripts/verify.sh) · [技术文档](docs/opencode容器化-技术文档-20261202.md)

---

## 一、两种镜像方案，先选一个

| | 官方镜像方案（默认） | 自建镜像方案 |
|---|---|---|
| 镜像 | `ghcr.io/anomalyco/opencode:2.4.3` | 本地构建，基于同一官方镜像 |
| 底座 | Alpine + busybox（实测只有 `/bin/sh`、`git`✗、`curl`✗、`bash`✗、`rg`✓） | 同上 + `git` `bash` `curl` `jq` `ssh` `tzdata` `nano` `unzip` |
| 运行用户 | root | 非 root（默认 UID/GID 1000，`PUID`/`PGID` 可调） |
| 工作区文件归属 | 归 root，宿主机上要 `sudo` 才能动 | 归你自己，直接可编辑 |
| 快照 / worktree / diff | git 缺失，相关能力退化 | 完整可用 |
| 启动速度 | 秒级（拉镜像即可） | 首次要 build（约 1~2 分钟） |
| 适用 | 只想把 Web UI 跑起来、纯聊天/审阅 | 真要让 agent 改代码、跑 git 命令 |

想先跑起来就用官方镜像；要让 agent 真正动手干活，建议直接上自建镜像（`./scripts/oc up build`）。

---

---

## 下载

| 内容 | 大小 | 说明 |
|---|---|---|
| 源码 | ~100 KB | 本仓库直接 clone |
| `opencode-2.4.3-docker.tar.gz` | 144 MB | `gunzip -c … \| docker load` 用 |
| `opencode-2.4.3-docker.tar` | 286 MB | 极空间/群晖 GUI「导入镜像」直接用，免解压 |

离线包在 **Releases** 页：

- GitHub（两个包齐全）：`https://github.com/zmm863-commits/opencode-docker/releases/latest`
- Gitee（国内快；附件限 100MB，故 `.tar.gz` 按 90MB 分成 `-0`/`-1` 两片，`cat` 重组，
  说明见 Release 正文）：`https://gitee.com/paopaocat/opencode-docker/releases`

校验（下载后先验再用）：

```bash
sha256sum opencode-2.4.3-docker.tar.gz
# 375ced5144aac21163d7fe1a721e929ab83813488192ac9449b484f5aeb584b5
sha256sum opencode-2.4.3-docker.tar
# 10e3c590b0ef3a84750ad2b7acca284af6662fd76d1b2810ac5c170efd6ce574
```

> 离线包对应 `opencode v2.4.3`；升级版本时重新生成（`scripts/make-bundle.sh`），Release 挂新资产。

---

## 二、30 秒跑起来

前提：一台装了 Docker + Docker Compose v2 的 Linux 机器（本项目所有脚本都在容器外运行，不需要在容器里）。

```bash
# 1) 生成配置（自动生成随机密码、建目录、铺配置模板）
./scripts/oc init

# 2) 启动（官方镜像；要自建镜像就用 ./scripts/oc up build）
./scripts/oc up

# 3) 看地址
./scripts/oc url        # http://127.0.0.1:4096
```

登录有两种方式，任选：

```bash
./scripts/oc pair       # 打印一次性登录链接：点开即登录，5 分钟有效、只能用一次
./scripts/oc password   # 或者用密码：用户名固定 opencode，密码就是它
```

> 走 SSH 隧道或反代时，链接里的主机名要按你本地访问的地址给：
> `OC_PUBLIC_URL=http://localhost:4096 ./scripts/oc pair`

一次性链接落地一个 30 天的会话 cookie，适合浏览器；脚本/CI 用 Basic 头：

```bash
curl -u "opencode:$(./scripts/oc password)" http://127.0.0.1:4096/api/info
```

> 起不来先跑一条：`./scripts/oc doctor`（自建方案用 `./scripts/oc doctor build`）——
> 它会把环境、配置、镜像架构、compose、端口、容器最后 30 行日志一次列出来，比逐条猜快得多。
>
> 服务默认只绑 `127.0.0.1`。要在局域网访问，把 `.env` 里 `OPENCODE_BIND` 改成 `0.0.0.0`，
> 并确认密码足够长；更强的做法是保持 127.0.0.1 + [nginx 反代](nginx/opencode.conf.example) 或 SSH 隧道。

远程/异地访问（推荐，不暴露端口）：

```bash
ssh -L 4096:127.0.0.1:4096 你的服务器
# 然后本地开 http://127.0.0.1:4096
```

---

## 三、常用操作

| 命令 | 作用 |
|---|---|
| `./scripts/oc init` | 生成 `.env`（随机密码）、建目录、铺配置模板；已存在的不覆盖 |
| `./scripts/oc up` / `up build` | 启动官方 / 自建方案 |
| `./scripts/oc doctor [build]` | **出问题先跑这个**：环境/配置/换行符/镜像架构/compose/端口/日志一次查完 |
| `./scripts/oc smoke-container` | 绕开 compose 直接 `docker run`，判断是镜像问题还是接线问题 |
| `./scripts/oc fix-perms` | 把 `data/`、`workspace/` 属主改成 `PUID:PGID`（非 root 方案出现 EACCES 时用） |
| `./scripts/oc health` | 容器状态 + 健康检查 + `/api/info` 真实响应 |
| `./scripts/oc logs -f` | 跟随日志 |
| `./scripts/oc shell` | 进容器（`sh`） |
| `./scripts/oc run "解释这个仓库"` | 对既有服务发一条任务，直接打印回答 |
| `./scripts/oc smoke` | 零密钥冒烟：用 opencode 自带免费模型跑一次真实任务 |
| `./scripts/oc paths` | 打印容器内 opencode 的 data/config/cache/db 等路径 |
| `./scripts/oc backup` / `restore <文件>` | 备份 / 恢复 `data/`（备份前会短暂停容器，保证 sqlite 一致） |
| `./scripts/oc chown` | 把 `/workspace` 归属改回宿主机用户（官方镜像方案会用到） |
| `./scripts/oc pull` | 拉镜像（自动重试 3 次，失败转镜像源兜底）；改完 `.env` 的 `OPENCODE_VERSION` 再 `up` 即升级 |
| `./scripts/oc bench` | 只测各镜像源实时速度（采样 8 MB，约 30 秒） |
| `./scripts/oc fetch-image` | 测速挑最快的源 → 拉 → 验摘要 → 打成规范名 |
| `./scripts/oc fetch-resume` | **链路按连接限额截断时用**：并发分段续传 + 本地装配离线包（支持 `--probe`） |
| `./scripts/make-bundle.sh` | 用 skopeo 生成离线镜像包 `dist/*.tar.gz`（给拉不动的目标机） |
| `./scripts/load-bundle.sh` | 目标机装载离线包：校验 sha256/gzip → docker load → 自检 |
| `./scripts/oc verify` | 端到端验收（起容器、探接口、重启验持久化、免费模型冒烟） |

也可以不用脚本，直接 `docker compose up -d` —— `.env` 会被 compose 自动读取。

---

## 三·五、拉镜像又慢又断怎么办

**先认清体积构成**：这个镜像总共约 142 MB，其中 132 MB 是同一层（opencode 那个单文件二进制）。
所以「慢」几乎全在这一层上，优化只有两个方向：**换个快点的源**，或者**整体绕开这条链路**。

**再认清症状对应两种病**：

| 症状 | 真相 |
|---|---|
| `unexpected EOF` / `connection reset by peer`，任务 failed | 大层传到一半被 RST |
| 能拉但只有几十 KB/s，一小时也拉不完 | 同样这条链路被限速（本机实测直连速度会掉到 0） |

### 如果是「每次都停在同一个数字」——每条连接只给一小段

症状：同一个层反复停在同一数值，5 秒一次无限重试。两天内实测到两种停点：

| 时间 | 停点 | 换算 |
|---|---|---|
| 2026-12-02 | `12.58MB / 132.08MB` | 正好 **12 MiB** |
| 2026-12-04 | `1.05MB`、`2.10MB` 循环 | 正好 **1 MiB / 2 MiB** |

停点精确到 MiB 却在变，说明这**不是一把固定尺寸的墙**，而是「每条连接只给一小段额度/时长」。
docker 的 pull 对这种链路无解：不支持单层断点续传，每次重试都从 0 开始。

解法只有一条：**多连接并发 + 每段小于额度 + 段内继续续传**。

```bash
# ① 先量一下你这条链路"单连接能给多少"（20 秒出结论，不下载）
./scripts/fetch-resume.py --probe

# ② 按量到的额度取图（1 MiB 额度就用这个组合）
./scripts/fetch-resume.py --chunk-size 1048576 --parallel 8

# ③ 剩下的：校验 + 装载 + 启动
./scripts/load-bundle.sh dist/opencode-2.4.3-docker.tar.gz
./scripts/oc up build
```

它会：读 manifest（某个源挂了会自动换下一个）→ 按 `Range` 把每层切成小段、并发拉、段内断了继续
→ 每段完成后校验压缩摘要 → 拼装后校验大小与摘要 → 解包再用 config 的 `diff_ids` 二次校验
→ 装配成 `docker load` 认的格式。

常用参数：

| 参数 | 说明 |
|---|---|
| `--probe` | 只测单连接额度（判断该切多小、要不要并发） |
| `--chunk-size` | 每段字节数，默认 8 MiB；额度小就调小（1 MiB → `1048576`） |
| `--parallel` | 并发连接数，默认 4；额度小就加大（8~16） |
| `--retries` | 每段重试次数，默认 2000（额度极小时会被反复掐断） |
| `--registry` | 换源；不加 `--no-fallback` 时其余源会自动接替 |

> 先把那个卡住的构建停掉，它不会自己好。

### 一条命令搞定：先量再拉

```bash
./scripts/oc bench          # 只测速：每个源采样 8 MB，约 30 秒出一张排名
./scripts/oc pull           # 测速 → 从最快的源拉 → 验摘要 → 打规范名
```

`oc pull` 默认就是「先测速再挑源」，因为**镜像源的快慢每次都变**，写死顺序没意义。
本机三次采样实测（仅说明会波动，不代表你那边）：

| 源 | 采样 1 | 采样 2 | 采样 3 |
|---|---|---|---|
| `ghcr.io` 直连 | 断 | 0 MB/s | 0 MB/s |
| `ghcr.nju.edu.cn` | 10.8 MB/s | 7.31 MB/s | 1.13 MB/s |
| `ghcr.dockerproxy.net` | 6.9 MB/s | 2.52 MB/s | 1.92 MB/s |
| `ghcr.m.daocloud.io` | 0.56 MB/s | 1.70 MB/s | 1.51 MB/s |

### 构建跑在面板 / GUI / CI 里怎么办

如果你的构建不是用本项目脚本，而是某个面板点的「构建」——它不会传 `--build-arg`，
`FROM` 还是 `ghcr.io/...`，前面两节的换源对它**完全无效**。这时用「预置基础镜像」这招：先把镜像拉下来、
打上**和 FROM 一模一样的名字**，再去点构建；`FROM` 命中本地镜像后全程不联网。

```bash
# Linux / macOS
docker pull ghcr.nju.edu.cn/anomalyco/opencode:2.4.3
docker tag  ghcr.nju.edu.cn/anomalyco/opencode:2.4.3 ghcr.io/anomalyco/opencode:2.4.3
# 然后回面板点「构建」
```

```powershell
# Windows（Docker Desktop）
powershell -ExecutionPolicy Bypass -File .\scripts\prime-base.ps1
```

或者用脚本自动挑源并校验摘要：`./scripts/oc fetch-image`（拉完自动打上官方 tag）。

> 唯一例外：有些构建器默认带 `--pull`（每次都强制拉），那本地 tag 会被无视。
> 判断方法：预置后构建日志里若又出现 `Pulling` 与那个 132 MB 层，就是带了 `--pull`——
> 这时改用 `./scripts/oc build`，或给 Docker Desktop 配代理。

### 其它三条路

```bash
# 1) 只换源不换镜像名（compose 不变，适合长期固定用某个源）
#    .env 里写 OPENCODE_REGISTRY=ghcr.nju.edu.cn 后 ./scripts/oc up
OPENCODE_REGISTRY=ghcr.nju.edu.cn ./scripts/oc build

# 2) 给 docker 守护进程本身配代理（比给 shell 配彻底，所有 pull 都生效）
#    Linux: /etc/systemd/system/docker.service.d/proxy.conf
#           [Service]
#           Environment="HTTP_PROXY=http://代理:端口"
#           Environment="HTTPS_PROXY=http://代理:端口"
#           systemctl daemon-reload && systemctl restart docker
#    Docker Desktop: Settings → Resources → Proxies

# 3) 机器间搬运（网络实在不行时最省事）
#    有 skopeo 的话，一条命令就能在本机生成离线包（不需要 docker 守护进程）：
./scripts/make-bundle.sh            # 产出 dist/opencode-2.4.3-docker.tar.gz 并打印 sha256
gunzip -c dist/opencode-2.4.3-docker.tar.gz | docker load    # 在目标机
#    或者用目标机自己拉得动的机器：
docker pull ghcr.io/anomalyco/opencode:2.4.3
docker save ghcr.io/anomalyco/opencode:2.4.3 | gzip > opencode-2.4.3.tar.gz
gunzip -c opencode-2.4.3.tar.gz | docker load
```

### 两个调参的真相（别照抄网上建议）

- `max-concurrent-downloads`（默认 3）：它管的是**层与层之间**的并发。本镜像 4 层里有 1 层占了 93%，
  调高几乎不提速，反而多占带宽、更容易被掐断 → **保持默认，或降到 2**。
- `max-download-attempts`（默认 5）：这个才是断了自动重试的次数，网络差可以调到 `8`：

```json
// /etc/docker/daemon.json（改完 systemctl restart docker）
{ "max-download-attempts": 8, "max-concurrent-downloads": 2 }
```

> 镜像源是第三方代理：`scripts/fetch-image.sh` 会把拉到的镜像索引摘要与内置的官方摘要比对
> （`2.4.3` = `sha256:e16d9808…fda8c01`），一致才打标签，不一致直接拒绝（内容寻址，摘要一致即字节一致）。

---

## 三·六、离线包怎么用

`scripts/make-bundle.sh` 会生成一个自包含的镜像包，装载时**完全不连 registry**：

```
dist/opencode-2.4.3-docker.tar.gz     144 MB
sha256: 375ced5144aac21163d7fe1a721e929ab83813488192ac9449b484f5aeb584b5
```

### 第 1 步：把文件弄到目标机

三种可行途径，按你实际情况挑：

| 途径 | 做法 |
|---|---|
| 共享盘 / NAS | 这台机器上的 `/root` 底层就是 zfsv3 的 `hermes-doc/dsh/root-data`；如你们的共享盘能浏览到这一层，直接把 `dist/opencode-2.4.3-docker.tar.gz` 拷出来即可，145 MB 走千兆几十秒 |
| 网盘 / U 盘 | 直接上传下载；通道有 100 MB 限制时先分卷（见下） |
| 别的机器中转 | 任何能访问该文件的机器 `docker load` 后不必再传，或 `scp` 到目标机 |

> 本容器内**没有 sshd**，所以「直接 scp 192.168.3.6」走不通；scp 只能落在你们自己开了 SSH 的机器上。

走不了 100 MB 以上通道时分卷（在源端）：

```bash
split -b 72m dist/opencode-2.4.3-docker.tar.gz oc-part-
# 目标端合并：cat oc-part-* > opencode-2.4.3-docker.tar.gz
```

### 第 2 步：装载（校验 + load）

Linux / macOS：

```bash
./scripts/load-bundle.sh /path/to/opencode-2.4.3-docker.tar.gz
```

Windows（PowerShell）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\load-bundle.ps1 -File D:\opencode-2.4.3-docker.tar.gz
```

两个脚本做同一套事：**比对 sha256 → gzip 完整性 → `docker load` → 校验镜像与可执行性 → 打印下一步**。
不想用脚本就手动两步（现代 docker 的 `load` 能直接吃 gzip，不用先解压）：

```bash
docker load -i opencode-2.4.3-docker.tar.gz
docker run --rm ghcr.io/anomalyco/opencode:2.4.3 --version     # 期望输出 opencode v2.4.3
```

若 `docker load` 报 `invalid tar header`，说明你的 docker 版本不吃 gzip，先解压：

```bash
gunzip -c opencode-2.4.3-docker.tar.gz > image.tar && docker load -i image.tar
```

### 第 3 步：选哪个 compose 文件

离线包解开后只有一个镜像：`ghcr.io/anomalyco/opencode:2.4.3`（官方基础镜像）。
两份 compose 正好分别对应用它和基于它构建：

| 你的目的 | 用哪个文件 | 命令 | 要不要构建 |
|---|---|---|---|
| 只想把服务跑起来看界面、对话审阅 | [docker-compose.yml](docker-compose.yml)（官方镜像，直接引用这个 tag） | `./scripts/oc up` | **不用**，load 完就能起 |
| 要让 agent 真改代码（git / bash / curl、非 root） | [docker-compose.build.yml](docker-compose.build.yml)（`FROM` 这个 tag 再加工） | `./scripts/oc up build` | 构建一次；`FROM` 命中本地，**仍然全程离线** |

不用脚本的话等价于：

```bash
docker compose -f docker-compose.yml up -d                 # 官方镜像方案
docker compose -f docker-compose.build.yml up -d --build   # 自建镜像方案
```

三个注意点：

1. **两份文件二选一**，都用 `container_name: opencode`，同时起会冲突。
2. 自建方案的 `FROM` 是 `${OPENCODE_REGISTRY:-ghcr.io}/anomalyco/opencode:<版本>`，
   所以 `.env` 里 `OPENCODE_REGISTRY` 必须是 `ghcr.io` 才能命中离线镜像；
   写成镜像站就会去那边重新拉（`load-bundle.sh` 会当场提醒你）。
3. 版本号也要对得上：`.env` 的 `OPENCODE_VERSION` 必须是 `2.4.3`（离线包就是 2.4.3）。

### 常见问题

| 现象 | 原因与处理 |
|---|---|
| `摘要不一致` | 传输损坏或被替换，重传；确认无误可 `OC_SKIP_SHA=1 ./scripts/load-bundle.sh …` 跳过 |
| `invalid tar header` | docker 版本不吃 gzip，按上面解压后再 load |
| load 成功但 `--version` 失败 | 跨架构（比如在 arm 设备上装 amd64 包）或 Docker 处于 Windows 容器模式 |
| 装载后构建还在 `Pulling` | 构建器带了 `--pull`，无视本地镜像 → 用 `./scripts/oc build`，或配代理 |

---

## 三·七、NAS（极空间 / 群晖 / TrueNAS）GUI 部署

NAS 的容器界面建容器就三步能吃下，但有两个坑必踩：

### 1. 挂载必须「读写」，否则容器起不来

日志长这样（每分钟重启一次）：

```
PlatformError: PermissionDenied: FileSystem.makeDirectory (/home/opencode/.local/share/opencode/log)
EACCES: permission denied, mkdir '/home/opencode/.local/share/opencode/log'
```

原因是容器内跑 opencode 的是 UID 1000（自建镜像），而挂载目录在宿主机上属主是 root，
或者 NAS 界面上被勾成了「只读」。三种解法，任选：

| 解法 | 操作 | 适合 |
|---|---|---|
| 改挂载为读写 | NAS 容器设置里把目录权限从「只读」改成「读写」 | 最快，先排查这个 |
| 对齐属主 | 宿主机执行 `chown -R 1000:1000 <你挂进来的目录>` | 想保持非 root 运行 |
| 以 root 运行容器 | NAS 容器设置里把用户改成 `0:0` | 懒得管属主 |

> 自建镜像（v1.1 起）已内置入口脚本 `oc-entrypoint`：以 root 起手先把数据目录 chown 到 `PUID:PGID`，
> 再降权执行；实在写不进去会在日志里直接打印上面这张「三种解法」表然后退出，不再刷栈。
> 第一次启动后想改用户，改 `docker-compose.build.yml` 里 `PUID`/`PGID`（对应宿主 `id -u` / `id -g`）。

### 2. 启动命令必须填，否则秒退

镜像默认动作是交互式界面，NAS 里没有终端 → 会立刻退出。命令框填：

```
serve --hostname 0.0.0.0 --port 4096
```

### GUI 里要填的完整参数

| 项 | 值 |
|---|---|
| 镜像 | 自建：`opencode-local:2.4.3` ／ 官方：`ghcr.io/anomalyco/opencode:2.4.3` |
| 命令 | `serve --hostname 0.0.0.0 --port 4096` |
| 端口 | 容器 `4096` → 宿主 `4096`（TCP） |
| 环境变量 | `OPENCODE_PASSWORD=<强密码>`、`TZ=Asia/Shanghai` |
| 挂载（自建镜像） | `<共享>/opencode/data` → `/home/opencode/.local/share/opencode`<br>`<共享>/opencode/config` → `/home/opencode/.config/opencode`<br>`<共享>/opencode/workspace` → `/workspace` |
| 挂载（官方镜像） | 同上，但把 `/home/opencode` 换成 `/root` |
| 重启策略 | 除非手动停止 |

**官方镜像比自建镜像少一层麻烦**：它容器内就是 root，不会遇到 EACCES，代价是没有 git / bash / curl。

---

## 四、目录与数据

```
opencode-docker/
├── docker-compose.yml          官方镜像方案
├── docker-compose.build.yml    自建镜像方案
├── Dockerfile                  自建镜像定义
├── .env.example                配置模板（oc init 会据此生成 .env）
├── config/opencode.jsonc       全局配置模板（禁用自更新、shell、权限策略）
├── scripts/
│   ├── oc                      日常操作入口
│   ├── healthcheck.sh          容器内探活（容器缺 curl 时自动走 busybox wget）
│   └── verify.sh               端到端验收
├── nginx/opencode.conf.example 反代示例（关缓冲、长超时，适配流式输出）
├── data/                       运行数据（gitignore，务必备份）
│   ├── data/                   官方镜像：会话库 sqlite + 日志 + repos
│   ├── config/                 官方镜像：全局配置
│   ├── state/                  运行状态
│   ├── build-data/             自建镜像：会话库（家目录不同，故意分开）
│   └── build-config/           自建镜像：全局配置
└── workspace/                  agent 干活的项目目录（挂到容器 /workspace）
```

容器内路径（`opencode debug paths` 实测输出，v2.4.3）：

| 用途 | 官方镜像（root） | 自建镜像（opencode 用户） |
|---|---|---|
| 会话库 sqlite | `/root/.local/share/opencode/opencode.db` | `/home/opencode/.local/share/opencode/opencode.db` |
| 全局配置 | `/root/.config/opencode/` | `/home/opencode/.config/opencode/` |
| 运行状态 | `/root/.local/state/opencode/` | `/home/opencode/.local/state/opencode/` |
| 缓存/插件 | `/root/.cache/opencode/` | `/home/opencode/.cache/opencode/` |
| 项目目录 | `/workspace` | `/workspace` |

会话库是 sqlite（`opencode.db` + `-wal` + `-shm`），**必须整目录持久化**，且**不要放 NFS/SMB**。

---

## 五、接模型

两条路，任选：

**A. 环境变量**（改 `.env` 后 `./scripts/oc up`）
`DEEPSEEK_API_KEY` / `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` / `OPENROUTER_API_KEY` / `GEMINI_API_KEY`

**B. 写进配置**（`data/config/opencode.jsonc`，支持 `{env:...}` 引用）

```jsonc
{
  "model": "deepseek/deepseek-chat",
  "providers": {
    "anthropic": { "settings": { "apiKey": "{env:ANTHROPIC_API_KEY}" } }
  }
}
```

看当前可用模型：

```bash
docker compose exec opencode opencode models
```

> 没有配任何密钥也能用：opencode 自带免费模型（如 `opencode/big-pickle`）。
> `./scripts/oc smoke` 就是拿它做零依赖冒烟。

改完配置即时生效：

```bash
docker compose exec opencode opencode reload
```

---

## 六、升级与回滚

```bash
# 升级：改 .env 里 OPENCODE_VERSION=新版本 → 拉镜像 → 重建容器
./scripts/oc pull && ./scripts/oc up

# 回滚：把 OPENCODE_VERSION 改回旧值，同样 pull + up（数据卷不动，会话不丢）
```

版本钉在 `.env`，不用 `latest`，避免某天 `up` 之后行为突然变化。
可选版本见 `ghcr.io/anomalyco/opencode` 的 tag（本次核实时最新稳定版为 `2.4.3`，提供 amd64/arm64）。

---

## 七、安全清单

- [x] 密码必填：`OPENCODE_PASSWORD` 没设时 compose 直接报错退出，不会静默生成随机密码
- [x] 默认只听 `127.0.0.1`，暴露前先想清楚
- [x] `security_opt: no-new-privileges:true`
- [x] 日志轮转 10MB × 3，避免长期运行撑爆磁盘
- [ ] 对外提供服务时：反代加 HTTPS + 访问控制，并对 port 做防火墙限制
- [ ] 谨慎把宿主机敏感目录挂进 `/workspace`（容器内 agent 能读写挂进去的一切）

> 官方镜像以 root 运行，能 `chown` 挂载目录。自建镜像用非 root，隔离更好。

---

## 八、实测事实（本仓库的结论来源）

这些不是照抄文档，是在 v2.4.3 上真实跑出来的（细节见[技术文档](docs/opencode容器化-技术文档-20261202.md)）：

| 结论 | 证据 |
|---|---|
| 镜像索引摘要（2.4.3） | `sha256:e16d98088cf804b7a8f363458b668e9a2c9b9f2a5916750e92fe597b5fda8c01`；`ghcr.nju.edu.cn` 与 `ghcr.dockerproxy.net` 返回同一摘要，且大层可整层拉完（132,077,671 B） |
| 官方镜像 = Alpine + busybox，只有 `/bin/sh`、`rg`，**没有 git/bash/curl** | 拉取并解包镜像层，读 `etc/apk/world` 与 `lib/apk/db/installed` |
| 镜像 `ENTRYPOINT=["opencode"]`，默认无 `CMD`，以 root 运行，预建 `/root/.local/share/opencode` 等目录 | 镜像 OCI config |
| 服务密码走 `OPENCODE_PASSWORD`，用户名固定 `opencode`，认证方式 Basic | `curl` 无认证得到 `401` + `www-authenticate: Basic realm="Secure Area"`；带认证得到 `200` |
| 浏览器登录 = 一次性配对链接，不是输密码 | `POST /api/pair` → 码；`GET /auth/connect/<码>`（Accept: text/html）→ `302 /` + `Set-Cookie: opencode_session_4096=…; Max-Age=2592000`；同一码再用 → `401` |
| `/api/info` 返回 `{"version","pid","hostname","urls","paths","capabilities"}` | 实测响应体 |
| `serve --hostname 0.0.0.0 --port 4096` 才能被容器外访问 | 上游文档 + 实测 |
| shell 工具在 `"shell": "/bin/sh"` 下可用（无需 bash） | 让 agent 执行 `echo shell-ok && uname -s`，拿到真实输出 |
| `opencode --server http://127.0.0.1:4096 run "..."` 可复用既有 serve，不会另起服务 | 实测会话落在同一个 sqlite 里 |
| 未配置任何密钥也能跑（免费模型 `opencode/big-pickle` 等） | `opencode models` 列出多款 `*-free`；实跑成功 |
| `opencode pair` 只对后台托管服务生效，对 `serve` 进程无用 | 实测 pair 指向 49374 端口，与 serve 的 4096 无关 |

---

## 九、故障排查

| 症状 | 原因 | 处理 |
|---|---|---|
| `缺少 OPENCODE_PASSWORD` 直接退出 | compose 的必填校验生效 | `./scripts/oc init` 或手填 `.env` |
| 健康检查一直 unhealthy，但日志正常 | 端口不是默认 4096 | 改 `.env` 的 `OPENCODE_PORT` 时同步改容器内 `--port`（`command` 里写死了 4096，端口映射改成 `端口:4096` 即可，不要动容器内端口） |
| 浏览器打开 401 之后一直弹登录框 | 密码错了 / 有特殊字符被 compose 吃掉 | `./scripts/oc password` 核对；密码别用 `$` 和引号 |
| 重启后要重新登录 | 没用固定密码（未设 `OPENCODE_PASSWORD` 时 serve 每次随机生成） | 用 `.env` 固定密码 |
| 工作区文件全是 root 所有 | 官方镜像以 root 运行 | `./scripts/oc chown`，或改用 `up build` |
| agent 执行 `git` 报 command not found | 官方镜像没有 git | 用自建镜像方案 |
| 想连局域网但连不上 | 默认只绑 127.0.0.1 | `.env` 设 `OPENCODE_BIND=0.0.0.0` 后 `up` |
| 容器内出网失败（拉模型/插件） | 需要代理 | `.env` 配 `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY` |
| 会话丢失 | data 目录没持久化或被清 | 检查 `./data/data`（自建：`./data/build-data`）里是否有 `opencode.db` |
| 反代后流式输出卡住/60 秒断开 | nginx 默认缓冲 + 超时 | 用[示例配置](nginx/opencode.conf.example)：`proxy_buffering off` + 长超时 |
| 拉镜像/构建到 `FROM` 时 `unexpected EOF`、`connection reset` | 到 ghcr.io 的链路被掐断（大层 132 MB） | `./scripts/oc pull` 自动重试 → `./scripts/oc fetch-image` 换源 → 给 dockerd 配代理；见[上一节](#三五拉不动镜像怎么办unexpected-eof--connection-reset) |
| `manifest unknown` / `denied` | 版本号写错，或镜像源没同步该 tag | 用 `2.4.3` 这类稳定版本号；换回 `OPENCODE_REGISTRY=ghcr.io` 核对 |
| 拉得极慢（几十 KB/s） | 直连 ghcr.io 被限速 | `./scripts/oc bench` 看排名 → `./scripts/oc pull` 走最快的源；或给 dockerd 配代理 |
| 容器起不来，日志里 `EACCES: permission denied` | 自建镜像以 UID 1000 运行，但挂载目录是 root 建的，或 NAS 把挂载设成了只读 | 见[三·七 NAS GUI 部署](#三七nas极空间--群晖--truenasgui-部署)；命令行下用 `./scripts/oc fix-perms` |
| `exec format error` | 在 arm 机器（M 系列 Mac / arm 服务器）装了 amd64 镜像 | `./scripts/oc pull` 会自动按本机架构测速拉取；Docker Desktop 也可开 Rosetta 模拟 |
| 脚本报 `no such file or directory` / 语法怪错 | Windows 转手把脚本存成 CRLF 换行 | `sed -i 's/\r$//' scripts/*.sh scripts/oc docker-compose*.yml Dockerfile`（`oc doctor` 能扫出来） |
| 容器 `running` 但一直 `unhealthy` | 探活脚本没挂上（官方方案挂 `scripts/healthcheck.sh`），或容器内端口不是 4096 | 先看 `oc doctor` 第 7 节日志；确认 `scripts/healthcheck.sh` 存在且是 LF |

---

## 十、边界与未验证项

- 本工程在**没有 Docker 守护进程的环境**里写成：镜像事实来自 registry 元数据 + 镜像层解包 + 同版本二进制真机运行，
  容器编排的最终验证要用 `./scripts/verify.sh` 在目标 Docker 主机上跑一遍（它会起容器、重启、验持久化）。
- 未验证：Kubernetes/Podman 部署、Windows 宿主机、arm64 实机、企业代理下的证书链路。
- OpenCode 仍在快速迭代；接口与命令以 `2.4.3` 为准，升级后请重跑 `./scripts/oc verify`。

上游文档：<https://opencode.ai/docs/> · CLI <https://opencode.ai/docs/cli/> · Web/API <https://opencode.ai/docs/cli/web/> · 配置 <https://opencode.ai/docs/config/>
