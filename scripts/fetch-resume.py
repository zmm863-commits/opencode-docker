#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OpenCode 容器化 · 分段续传取镜像并装配成 docker load 可用的包

为什么需要它：有些链路会把**每个 TCP 连接**固定截断在 N 字节（典型表现是 docker 里
大层永远停在 12.58MB — 正好 12 MiB，然后 5 秒一次无限重试，永远下不完）。
docker 的 pull 不支持单层断点续传，所以那种网络下 `docker pull` 是无解的；
本脚本改成「每段都小于截断阈值、按 Range 续传」把层逐段取回，本地装配成
docker save 格式的 tar，再用 `docker load` 装进去。

用法：
  ./scripts/fetch-resume.py                          # 默认从 ghcr.io 拉 2.4.3
  ./scripts/fetch-resume.py --registry ghcr.nju.edu.cn
  ./scripts/fetch-resume.py --chunk-size 8388608     # 每连接最多 8 MiB（默认 8 MiB）
  ./scripts/fetch-resume.py --version 2.4.3 --out dist/opencode-2.4.3-docker.tar.gz

只依赖 Python 3 标准库。
"""

import argparse
import gzip
import hashlib
import json
import os
import re
import shutil
import socket
import sys
import tarfile
import threading
import time
import urllib.error
import urllib.request

DEFAULT_REPO = "anomalyco/opencode"
DEFAULT_MIRRORS = ["ghcr.io", "ghcr.dockerproxy.net", "ghcr.nju.edu.cn", "ghcr.m.daocloud.io"]
CANON_TAG = "ghcr.io/{repo}:{ver}"
MANIFEST_ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])
CHUNK = 1 << 20          # 写盘/读盘缓冲 1 MiB
TIMEOUT = 12
socket.setdefaulttimeout(TIMEOUT)


def log(msg):
    print(msg, flush=True)


def die(msg):
    print("\033[31m✗ " + msg + "\033[0m", file=sys.stderr, flush=True)
    sys.exit(1)


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return "%.1f %s" % (n, unit) if unit != "B" else "%d B" % n
        n /= 1024.0


class Registry:
    def __init__(self, host, repo, insecure=False):
        self.host = host
        self.repo = repo
        self.base = "http%s://%s" % ("s" if not insecure else "", "" if insecure else host)
        if insecure:
            self.base = "http://" + host
        self.token = None

    def _open(self, url, headers, start=None, end=None):
        h = dict(headers)
        if start is not None:
            h["Range"] = "bytes=%d-%s" % (start, "" if end is None else end)
        if self.token:
            h["Authorization"] = "Bearer " + self.token
        req = urllib.request.Request(url, headers=h)
        return urllib.request.urlopen(req, timeout=TIMEOUT)

    def auth(self):
        """探测 /v2/ 的 401 挑战，走 token 服务换票；匿名可访问就直接返回。"""
        url = self.base + "/v2/"
        try:
            urllib.request.urlopen(urllib.request.Request(url), timeout=TIMEOUT).read()
            return
        except urllib.error.HTTPError as e:
            if e.code != 401:
                return
            challenge = e.headers.get("WWW-Authenticate", "")
        except Exception:
            return
        m = re.search(r'realm="([^"]+)"', challenge)
        if not m:
            return
        realm = m.group(1)
        service = re.search(r'service="([^"]+)"', challenge)
        scope = re.search(r'scope="([^"]+)"', challenge)
        params = ["scope=%s" % (scope.group(1) if scope else "repository:%s:pull" % self.repo)]
        if service:
            params.insert(0, "service=" + service.group(1))
        token_url = realm + ("&" if "?" in realm else "?") + "&".join(params)
        with urllib.request.urlopen(token_url, timeout=TIMEOUT) as r:
            data = json.load(r)
        self.token = data.get("token") or data.get("access_token")

    def get_json(self, path, accept=MANIFEST_ACCEPT):
        url = self.base + path
        with self._open(url, {"Accept": accept}) as r:
            return json.loads(r.read().decode())

    def blob_size(self, digest):
        """拿层的大小（HEAD 拿 Content-Length），失败重试。"""
        url = "%s/v2/%s/blobs/%s" % (self.base, self.repo, digest)
        last = None
        for i in range(4):
            try:
                req = urllib.request.Request(url, method="HEAD")
                if self.token:
                    req.add_header("Authorization", "Bearer " + self.token)
                with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
                    n = int(r.headers.get("Content-Length") or 0)
                    if n > 0:
                        return n
                    last = "Content-Length 为 0"
            except Exception as e:  # 镜像站会抽风（502 之类）
                last = "%s: %s" % (type(e).__name__, e)
            time.sleep(1 + i)
        die("拿不到层 %s 的大小（%s）；镜像站可能临时挂了，换源再试" % (digest[:19], last))


def pick_manifest(idx, platform):
    os_, _, arch = platform.partition("/")  # --platform 是 os/arch（如 linux/amd64）
    for m in idx.get("manifests", []):
        p = m.get("platform") or {}
        if p.get("architecture") == arch and p.get("os") == os_:
            return m["digest"]
    die("manifest 里找不到平台 %s（可用：%s）" % (
        platform, ", ".join("%s/%s" % ((m.get("platform") or {}).get("os"), (m.get("platform") or {}).get("architecture")) for m in idx.get("manifests", []))))


def fetch_blob(reg, digest, dest, chunk_size, retries=2000, parallel=4):
    """并发分段下载：每段 <= chunk_size（小于链路截断阈值），段内继续 Range 续传。

    为什么并发：链路若按「每连接额度/时长」掐断（典型每次只给 1~12 MiB），
    单连接再稳也只能拿那么多；N 条连接并行能把有效带宽乘上去。
    """
    url = "%s/v2/%s/blobs/%s" % (reg.base, reg.repo, digest)
    total = reg.blob_size(digest)
    if total <= 0:
        die("拿不到 %s 的大小（HEAD 没有 Content-Length）" % digest[:19])
    log("  层 %s  %s  分 %d 段 × %s 并发" % (
        digest[:19], human(total), (total + chunk_size - 1) // chunk_size, parallel))

    parts = dest + ".parts"
    os.makedirs(parts, exist_ok=True)
    n = (total + chunk_size - 1) // chunk_size
    ranges = [(i, i * chunk_size, min((i + 1) * chunk_size, total) - 1) for i in range(n)]

    lock = threading.Lock()
    state = {"done": 0, "stop": False}
    # 已下完的段直接计入（重跑续传）
    for i, s_, e_ in ranges:
        p_ = os.path.join(parts, "%05d.part" % i)
        if os.path.exists(p_) and os.path.getsize(p_) > (e_ - s_ + 1):
            os.remove(p_)
        if os.path.exists(p_):
            state["done"] += os.path.getsize(p_)

    task_lock = threading.Lock()

    def next_task():
        with task_lock:
            if not ranges:
                return None
            return ranges.pop(0)

    def worker():
        while not state["stop"]:
            task = next_task()
            if task is None:
                return
            idx, start, end = task
            part = os.path.join(parts, "%05d.part" % idx)
            need = end - start + 1
            have = os.path.getsize(part) if os.path.exists(part) else 0
            tries = 0
            while have < need:
                if tries >= retries:
                    state["stop"] = True
                    return
                tries += 1
                if idx % 50 == 0 and tries % 40 == 0:
                    log("    段 %d 反复中断（已试 %d 次，已有 %s）——链路额度很小，继续磨" % (idx, tries, human(have)))
                try:
                    with reg._open(url, {"Accept": "application/octet-stream"}, start=start + have, end=end) as r:
                        if r.status == 200 and have > 0:
                            die("服务器不支持 Range（返回 200），无法续传；换一个支持 Range 的镜像源")
                        with open(part, "ab") as f:
                            while True:
                                buf = r.read(1 << 16)
                                if not buf:
                                    break
                                f.write(buf)
                                have += len(buf)
                                with lock:
                                    state["done"] += len(buf)
                except Exception:
                    time.sleep(min(0.2 * tries, 2.0))
            with lock:
                pass

    t0 = time.time()
    workers = [threading.Thread(target=worker, daemon=True) for _ in range(max(1, parallel))]
    for t in workers:
        t.start()
    last = 0.0
    while any(t.is_alive() for t in workers):
        now = time.time()
        if now - last > 0.3:
            with lock:
                done = state["done"]
            sys.stdout.write("\r    %s / %s  (%.1f%%)  %s/s   " % (
                human(min(done, total)), human(total), min(done, total) * 100.0 / total,
                human(done / max(now - t0, 0.001))))
            sys.stdout.flush()
            last = now
        time.sleep(0.1)
    for t in workers:
        t.join()
    sys.stdout.write("\n")
    if state["stop"]:
        die("有段重试 %d 次仍未完成（链路额度太小）。可试：\n"
            "  · 把 --chunk-size 调小（如 262144 / 524288）\n"
            "  · 把 --parallel 调大（如 8）\n"
            "  · 换镜像源 --registry ghcr.nju.edu.cn\n"
            "  · 换网络/代理（最彻底）" % retries)

    # 拼接
    with open(dest, "wb") as out:
        for i in range(n):
            part = os.path.join(parts, "%05d.part" % i)
            if not os.path.exists(part):
                die("缺段 %d，重跑本脚本会续传" % i)
            with open(part, "rb") as f:
                shutil.copyfileobj(f, out, CHUNK)
    shutil.rmtree(parts, ignore_errors=True)

    if os.path.getsize(dest) != total:
        die("拼装后大小不符：%d != %d" % (os.path.getsize(dest), total))
    h = hashlib.sha256()
    with open(dest, "rb") as f:
        for buf in iter(lambda: f.read(CHUNK), b""):
            h.update(buf)
    if "sha256:" + h.hexdigest() != digest:
        os.remove(dest)
        die("层摘要不匹配：%s（已删除，请重跑）" % digest[:19])
    log("    ✓ 摘要一致")


def probe_cap(reg, digest, want=16 << 20, budget=20):
    """量一下单条连接能拿多少字节（判断链路额度），给分段参数做参考。"""
    url = "%s/v2/%s/blobs/%s" % (reg.base, reg.repo, digest)
    got = 0
    deadline = time.time() + budget
    try:
        with reg._open(url, {"Accept": "application/octet-stream"}, start=0, end=want - 1) as r:
            while time.time() < deadline:
                buf = r.read(1 << 16)
                if not buf:
                    break
                got += len(buf)
    except Exception:
        pass
    if got >= want:
        log("  \033[32m✓\033[0m 单连接至少能拿 %s（未被截断）" % human(got))
    elif got <= 0:
        log("  \033[31m✗\033[0m 单连接 0 字节（链路完全不通，先换源或代理）")
    else:
        log("  \033[33m!\033[0m 单连接只拿到 %s 就断了 —— 这就是那条墙；建议 --chunk-size ≤ %s，--parallel ≥ 4"
            % (human(got), human(max(1 << 18, got))))
    return got


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for buf in iter(lambda: f.read(CHUNK), b""):
            h.update(buf)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser(description="分段续传取镜像并装配成 docker load 可用的包")
    ap.add_argument("--registry", default="ghcr.io", help="镜像源主机（ghcr.io / ghcr.nju.edu.cn …）")
    ap.add_argument("--repo", default=DEFAULT_REPO)
    ap.add_argument("--version", default=(os.environ.get("OPENCODE_VERSION") or "2.4.3"))
    ap.add_argument("--platform", default="linux/amd64")
    ap.add_argument("--chunk-size", type=int, default=8 << 20,
                    help="每段字节数，默认 8 MiB；链路额度更小时调小（1 MiB 额度就用 1048576）")
    ap.add_argument("--parallel", type=int, default=4,
                    help="并发连接数，默认 4（额度按连接计算时，并发能把有效带宽乘上去）")
    ap.add_argument("--retries", type=int, default=2000, help="每段最多重试次数，默认 2000")
    ap.add_argument("--probe", action="store_true", help="只测单连接额度，不下载")
    ap.add_argument("--no-fallback", action="store_true", help="只试 --registry 指定的源，不自动换源")
    ap.add_argument("--out", default=None, help="输出文件，默认 dist/opencode-<版本>-docker.tar.gz")
    ap.add_argument("--workdir", default=None, help="中间文件目录，默认临时目录")
    ap.add_argument("--keep", action="store_true", help="保留中间文件")
    ap.add_argument("--insecure", action="store_true", help="用 http（仅内网镜像用）")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "dist", "opencode-%s-docker.tar.gz" % args.version)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    work = args.workdir or os.path.join(os.path.dirname(os.path.abspath(out)), ".build-%d" % os.getpid())
    os.makedirs(work, exist_ok=True)

    # 磁盘余量：中间要放 压缩层 + 逐个解包 + 外层 tar
    free = shutil.disk_usage(work).free
    if free < 3 << 30:
        die("磁盘余量不足 3 GB（当前 %s），装配过程中需要放解包后的层" % human(free))

    reg = Registry(args.registry, args.repo, insecure=args.insecure)
    candidates = [args.registry]
    if not args.no_fallback:
        candidates += [h for h in DEFAULT_MIRRORS if h != args.registry]
    manifest = None
    reg = None
    ref = "/v2/%s/manifests/%s" % (args.repo, args.version)
    for host in candidates:
        log("\033[36m·\033[0m 尝试源 %s" % host)
        try:
            r_ = Registry(host, args.repo, insecure=args.insecure)
            r_.auth()
            m_ = r_.get_json(ref)
            if "manifests" in m_ or m_.get("mediaType", "").endswith(("index.v1+json", "manifest.list.v2+json")):
                sub = pick_manifest(m_, args.platform)
                m_ = r_.get_json("/v2/%s/manifests/%s" % (args.repo, sub))
            if "layers" not in m_:
                raise ValueError("manifest 里没有 layers")
            reg, manifest = r_, m_
            if host != args.registry:
                log("  \033[33m!\033[0m %s 不可用，已自动切到 %s" % (args.registry, host))
            break
        except SystemExit:
            raise
        except Exception as e:
            log("  \033[31m✗\033[0m %s 失败：%s" % (host, e))
    if reg is None:
        die("所有源都拿不到 manifest（网络问题？先 ./scripts/oc bench 看看哪条链路通）")
    if reg.token:
        log("  已拿到 registry token")
    m = manifest

    cfg_desc = m["config"]
    layers = m["layers"]
    log("  层数 %d，合计 %s" % (len(layers), human(sum(l["size"] for l in layers))))

    # 配置
    cfg_path = os.path.join(work, cfg_desc["digest"].split(":")[1] + ".json")
    log("\033[36m·\033[0m 取 config")
    if not os.path.exists(cfg_path) or sha256_file(cfg_path) != cfg_desc["digest"].split(":")[1]:
        fetch_blob(reg, cfg_desc["digest"], cfg_path, args.chunk_size, args.retries, args.parallel)
    with open(cfg_path) as f:
        cfg = json.load(f)
    diff_ids = cfg.get("rootfs", {}).get("diff_ids", [])
    entry = (cfg.get("config") or {}).get("Entrypoint")
    log("  Entrypoint=%s  层摘要数=%d" % (entry, len(diff_ids)))

    if args.probe:
        biggest = max(layers, key=lambda x: x["size"])
        log("\033[36m·\033[0m 探测单连接额度（请求 %s，看实际拿到多少）" % human(16 << 20))
        probe_cap(reg, biggest["digest"])
        shutil.rmtree(work, ignore_errors=True)
        return

    # 各层
    log("\033[36m·\033[0m 分段下载各层（每段 %s，并发 %d）" % (human(args.chunk_size), args.parallel))
    layer_files = []
    for i, l in enumerate(layers):
        p = os.path.join(work, l["digest"].split(":")[1] + ".gzip")
        if os.path.exists(p) and os.path.getsize(p) == l["size"]:
            log("  层 %d/%d 已在本地，跳过" % (i + 1, len(layers)))
        else:
            if os.path.exists(p):
                os.remove(p)
            log("  层 %d/%d" % (i + 1, len(layers)))
            fetch_blob(reg, l["digest"], p, args.chunk_size, args.retries, args.parallel)
        layer_files.append(p)

    # 解包校验：未压缩层的 sha256 必须等于 config 里的 diff_ids（docker load 也会验这个）
    log("\033[36m·\033[0m 解包并校验 diff_ids")
    tar = os.path.join(work, "image.tar")
    if os.path.exists(tar):
        os.remove(tar)
    with tarfile.open(tar, "w") as outtar:
        for i, (l, p) in enumerate(zip(layers, layer_files)):
            plain = os.path.join(work, l["digest"].split(":")[1] + ".tar")
            with gzip.open(p, "rb") as src, open(plain, "wb") as dst:
                shutil.copyfileobj(src, dst, CHUNK)
            got = sha256_file(plain)
            want = diff_ids[i].split(":")[1] if i < len(diff_ids) else None
            if want and got != want:
                die("第 %d 层解包后摘要不符（%s != %s）" % (i + 1, got[:12], want[:12]))
            log("  层 %d ✓ %s" % (i + 1, got[:16]))
            outtar.add(plain, arcname=os.path.basename(plain))
            os.remove(plain)
        outtar.add(cfg_path, arcname=os.path.basename(cfg_path))
        man = [{
            "Config": os.path.basename(cfg_path),
            "RepoTags": [CANON_TAG.format(repo=args.repo, ver=args.version)],
            "Layers": [os.path.basename(l["digest"].split(":")[1] + ".tar") for l in layers],
        }]
        man_path = os.path.join(work, "manifest.json")
        with open(man_path, "w") as f:
            json.dump(man, f)
        outtar.add(man_path, arcname="manifest.json")

    log("\033[36m·\033[0m 压缩输出（约 1 分钟）")
    with open(tar, "rb") as src, gzip.open(out, "wb", compresslevel=1) as dst:
        shutil.copyfileobj(src, dst, CHUNK)
    os.remove(tar)

    size = os.path.getsize(out)
    digest = sha256_file(out)
    ok = "\033[32m✓\033[0m"
    log("%s 已生成 %s（%s）" % (ok, out, human(size)))
    log("  sha256: %s" % digest)
    log("\n目标机上执行：\n  gunzip -c \"%s\" | docker load\n  docker run --rm %s --version"
        % (os.path.basename(out), CANON_TAG.format(repo=args.repo, ver=args.version)))
    if not args.keep:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n已中断（已下载的段会保留在 workdir，重跑会续传）", file=sys.stderr)
        sys.exit(130)
