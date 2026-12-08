# 在 NAS 上运行 OpenCode：一条固定的路

OpenCode 是一个开源的 AI 编码 agent，自带 Web 界面，跑起来就是一个 HTTP 服务。

官方只发布镜像，没给 NAS 的图形安装方式。

这篇只讲四件事：为什么放容器、怎么装、为什么入口必须固定、出问题怎么查。

## 一、为什么放容器

程序本身是一个常驻服务，用 `serve` 启动，监听 4096 端口。

NAS 没有桌面环境，容器是唯一能长期跑它的地方。

放进去之后换来三件事。浏览器随时能用，不必守着一台电脑；关掉浏览器不影响它运行；NAS 重启后容器自动拉起。

边界要说清楚。模型请求走外部 API，断网就用不了。

agent 会真的执行命令、读写挂进去的目录，所以只挂你想让它碰的目录。

## 二、怎么装

一共三步。

**第一步，拿到镜像。** 两条路，选一条：

离线包（链路差就用它），去仓库的 Releases 页下载，两个文件二选一：

`opencode-2.4.3-docker.tar.gz`（144MB，配合 `docker load` 用）
`opencode-2.4.3-docker.tar`（286MB，极空间 GUI「导入镜像」直接选它，免解压）

GitHub（两个文件齐全）：https://github.com/zmm863-commits/opencode-docker/releases/latest
Gitee（国内下载快）：https://gitee.com/paopaocat/opencode-docker/releases
Gitee 附件限 100MB，那边的 `.tar.gz` 分成 `-0`/`-1` 两片，页面里有 `cat` 重组命令。

在线拉取（链路通畅时）：

```
docker pull ghcr.nju.edu.cn/anomalyco/opencode:2.4.3
docker tag  ghcr.nju.edu.cn/anomalyco/opencode:2.4.3 \
           ghcr.io/anomalyco/opencode:2.4.3
```

`tag` 那行不能省。

编排文件里写的是官方名，名字对不上就会去联网重拉。

**第二步，建 Compose 项目。** 在 NAS 的 Docker 界面新建项目，把下面的配置整段粘进去。

```yaml
services:
  opencode:
    image: ghcr.io/anomalyco/opencode:2.4.3
    container_name: opencode
    user: "0:0"
    restart: unless-stopped
    init: true
    working_dir: /workspace
    command: ["serve", "--hostname", "0.0.0.0", "--port", "4096"]
    ports:
      - "4096:4096"
    environment:
      OPENCODE_PASSWORD: "换成你的长密码"
      TZ: Asia/Shanghai
    volumes:
      - ./data/opencode:/root/.local/share/opencode
      - ./data/config:/root/.config/opencode
      - ./workspace:/workspace
```

只改两处：密码，和 `./workspace` 指向的目录。

**第三步，加一条端口转发。** 在 NAS 的远程访问里新增一条：内网 4096 → 外网 4096，协议 TCP。

只有这一条。端口固定，以后不再变。

装好后浏览器打开 `http://<NAS地址>:4096`，用户名 `opencode`，密码是上面那行。登录一次管 30 天。

## 三、配置里三行决定成败

上面那份配置很长，真正关键的是三行。

**`user: "0:0"`** —— 以 root 运行。NAS 上挂载给容器的目录，属主是 root。

镜像里跑程序的用户是 UID 1000，写不进去。少了这行，日志里会是 `EACCES: permission denied`，然后容器每分钟重启一次。

**`ports: "4096:4096"`** —— 端口映射写死。

写成 `127.0.0.1:4096` 就只绑回环，局域网和外面的设备都访问不到。

**`command: ["serve","--hostname","0.0.0.0","--port","4096"]`** —— 不能省。

镜像默认动作是交互式界面，NAS 里没有终端，不给这条命令，容器起来就退出。

这三行分别解决权限、可达性和启动方式，配置里其余项都是常规设置。

## 四、入口为什么必须固定

NAS 的 Docker 界面里，除了「Compose 项目」，往往还有一个「网页应用」入口。

那个入口每次启动会分一个随机端口，比如 `127.0.0.1:10014`。

问题出在同源规则上。浏览器只允许页面访问和它同源的接口。

而这个页面的地址是随机端口，接口却在 NAS 的 4096 上——跨源，请求被拦，界面只回一句「无法访问」。

![页面能打开，但请求被同源策略拦掉](配图/opencode-nas/cors.png)

我实测过服务端的行为：

| 配置 | 结果 |
|---|---|
| 默认 | 放行 `localhost`（`127.0.0.1` 上任意端口） |
| `--cors https://某域名` | 精确放行该来源，其它仍拒 |
| `--cors '*'` | 不生效，不支持通配 |

只要浏览器访问的是服务自己的地址，页面和接口就始终同源，这类报错不会出现。

这也是为什么第三步只加一条固定端口——它是唯一不会随时间变化的入口。

## 五、三个目录各存什么

配置里挂了三个目录，别混用。

**`./data/opencode`** —— 会话库。里面是 sqlite 文件，历史对话都在这里。删了就等于清空记录，所以要备份就备份它。

**`./data/config`** —— 全局配置。模型、权限规则、自定义命令都放这里，改完重启容器生效。

**`./workspace`** —— agent 干活的目录。你在界面上让它改的文件，都在这个目录里。

三个目录职责不重叠。备份时只需要管第一个，后两个可以随时重建。

## 六、安全

对外开端口前，先确认三件事。

密码至少 20 位，别用重复字符。只转发 4096 这一个端口。有条件的话在前面加一层 HTTPS。

容器里那位 agent 有执行命令的能力，等于把挂载目录交出去了。只挂你想让它碰的内容，这是最后一道边界。

## 七、出问题怎么查

| 现象 | 原因 | 处理 |
|---|---|---|
| `EACCES: permission denied, mkdir '...log'`，每分钟重启 | 挂载目录属主不对，或挂载设成了只读 | 用 `user: "0:0"`，或把挂载改成读写 |
| 容器显示运行中，浏览器打不开 | 端口只绑了回环 | `ports` 改成 `"4096:4096"`，重建容器 |
| 页面打开后提示「无法访问」 | 页面和服务器不同源 | 直接用 `http://<NAS地址>:4096`，不在别处粘地址 |
| 局域网能开、外网打不开 | 端口转发没配，或运营商封端口 | 换一个外网端口再映射 |
| 一直让重新登录 | 没设 `OPENCODE_PASSWORD`，密码每次重启都变 | 在配置里写死 |
| 镜像拉不动、报 `unexpected EOF` | 链路对单连接限流 | 用离线导入，或换镜像源 |
| 构建时 `exec format error` | arm 机型装了 amd64 镜像 | 换 arm64 镜像 |

这七条里有六条出在挂载、端口、命令这三处，先看日志第一行就能缩小范围。

![拉镜像到收尾时报 unexpected EOF](配图/opencode-nas/pull-eof.png)

上图是拉镜像失败的日志。这类网络问题会伪装成配置错误，判据只有一条：看它是不是每次都停在同一个数字上。

## 八、装完之后

浏览器打开就是主界面。左边是项目与设置，右边是会话列表。

![登录后的主界面](配图/opencode-nas/界面.png)

模型不用配密钥也能先试。选免费模型 `opencode/big-pickle`，用来验证链路通不通。

真要干活，在设置里填自己的模型 API Key，然后把项目放进 `./workspace` 那个目录。

源码、完整部署指南和排错表都在仓库里，离线包在 Releases 页。

（完）
