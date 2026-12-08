# OpenCode 容器化 · Windows（Docker Desktop）基础镜像预置
#
# 用途：在面板 / GUI / CI 里构建时，构建器不会带 --build-arg，FROM 仍然指向 ghcr.io，
#       于是每次都卡在拉 132MB 大层。这个脚本先把基础镜像从镜像源拉到本地并打成官方 tag，
#       之后 `FROM ghcr.io/anomalyco/opencode:<ver>` 直接命中本地镜像，构建全程不联网。
#
# 用法（PowerShell，普通窗口即可）：
#   powershell -ExecutionPolicy Bypass -File .\scripts\prime-base.ps1
#   powershell -ExecutionPolicy Bypass -File .\scripts\prime-base.ps1 -Version 2.4.3
#
# 拉完再点一次面板里的「构建」即可。

param(
  [string]$Version = "2.4.3",
  [string[]]$Sources = @("ghcr.nju.edu.cn", "ghcr.dockerproxy.net", "ghcr.m.daocloud.io", "ghcr.io")
)

$ErrorActionPreference = "Continue"
$canon = "ghcr.io/anomalyco/opencode:$Version"

Write-Host ""
Write-Host "目标：$canon" -ForegroundColor Cyan
Write-Host "做法：从镜像源拉取，再打上官方 tag（digest 与官方一致，脚本会打印出来供核对）"
Write-Host ""

foreach ($m in $Sources) {
  $ref = "$m/anomalyco/opencode:$Version"
  Write-Host "== 尝试 $ref" -ForegroundColor Cyan

  for ($i = 1; $i -le 2; $i++) {
    docker pull $ref
    if ($LASTEXITCODE -eq 0) { break }
    Write-Host "   第 $i 次失败，8 秒后重试" -ForegroundColor Yellow
    Start-Sleep -Seconds 8
  }
  if ($LASTEXITCODE -ne 0) {
    Write-Host "   该源不可用，换下一个" -ForegroundColor Yellow
    continue
  }

  docker tag $ref $canon
  if ($LASTEXITCODE -ne 0) {
    Write-Host "   打 tag 失败" -ForegroundColor Red
    continue
  }

  $info = docker image inspect $canon --format "{{.Architecture}}/{{.Os}}  {{json .Config.Entrypoint}}"
  $digests = docker image inspect $ref --format "{{range .RepoDigests}}{{println .}}{{end}}"
  Write-Host "   已就绪：$info" -ForegroundColor Green
  Write-Host "   来源摘要：$($digests -join ' ')" -ForegroundColor DarkGray
  Write-Host "   官方 2.4.3 参考值：sha256:e16d98088cf804b7a8f363458b668e9a2c9b9f2a5916750e92fe597b5fda8c01" -ForegroundColor DarkGray
  Write-Host ""
  Write-Host "现在回面板点「构建」——FROM 会命中本地镜像，不再走网络。" -ForegroundColor Green
  Write-Host "（若构建器带 --pull 强制拉取，本地镜像会被无视：那就改用 ./scripts/oc build，或给 Docker Desktop 配代理）" -ForegroundColor Yellow
  exit 0
}

Write-Host ""
Write-Host "所有源都失败。可选：① Docker Desktop → Settings → Resources → Proxies 配代理；" -ForegroundColor Red
Write-Host "② 借一台网络正常的机器 docker save | gzip 后拷过来 docker load。" -ForegroundColor Red
exit 1
