# OpenCode 容器化 · Windows 装载离线镜像包
#
# 用法（PowerShell，普通窗口即可）：
#   powershell -ExecutionPolicy Bypass -File .\scripts\load-bundle.ps1
#   powershell -ExecutionPolicy Bypass -File .\scripts\load-bundle.ps1 -File D:\opencode-2.4.3-docker.tar.gz
#
# 做的事：校验 sha256 → docker load → 校验镜像与可执行性 → 打印下一步

param(
  [string]$File = "dist\opencode-2.4.3-docker.tar.gz",
  [string]$ExpectedSha256 = "375ced5144aac21163d7fe1a721e929ab83813488192ac9449b484f5aeb584b5"
)

$ErrorActionPreference = "Continue"

function Info($m) { Write-Host "· $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "✓ $m" -ForegroundColor Green }
function Warn($m) { Write-Host "! $m" -ForegroundColor Yellow }
function Die($m)  { Write-Host "✗ $m" -ForegroundColor Red; exit 1 }

if (-not (Test-Path $File)) { Die "找不到文件：$File（先把离线包拷到本机）" }
$sizeMb = [math]::Round((Get-Item $File).Length / 1MB, 1)
Info "文件：$File  ($sizeMb MB)"

Info "校验 sha256（144MB 大约 1~2 秒）"
$hash = (Get-FileHash -Path $File -Algorithm SHA256).Hash.ToLower()
Write-Host "  sha256: $hash"
if ($hash -ne $ExpectedSha256.ToLower()) {
  Die "摘要不一致：文件在传输中损坏或被替换，请重传（确认为官方包时可加 -ExpectedSha256 $hash 跳过）"
}
Ok "摘要一致"

Info "装载镜像（docker load，约 10~30 秒）"
docker load -i $File
if ($LASTEXITCODE -ne 0) {
  Warn "docker load 直接失败，尝试先解压再装（Windows 自带 tar）"
  $tarPath = [System.IO.Path]::ChangeExtension($File, ".tar")
  tar -xzf $File -C (Split-Path $File) --force-local
  # bsdtar 解压后文件名固定为 image.tar 或与原文件同名去扩展名
  $candidates = @($tarPath, (Join-Path (Split-Path $File) "image.tar"))
  $picked = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
  if (-not $picked) { Die "解压后没找到 .tar，请手动解压后再 docker load -i" }
  docker load -i $picked
  if ($LASTEXITCODE -ne 0) { Die "docker load 仍然失败，见上面报错" }
}
Ok "装载完成"

$img = "ghcr.io/anomalyco/opencode:2.4.3"
docker image inspect $img --format "{{json .RepoTags}} {{.Architecture}}/{{.Os}} {{json .Config.Entrypoint}}"
if ($LASTEXITCODE -ne 0) { Warn "没找到 $img，用 docker images 看看实际名字" }

docker run --rm $img --version
if ($LASTEXITCODE -eq 0) { Ok "镜像可执行" } else { Warn "镜像可执行性自检失败（多半是跨架构：Windows 的 Docker 需要 Linux 容器模式）" }

# 离线包装的是 ghcr.io 官方名；.env 若指向镜像站，自建镜像的 FROM 不会命中本地
$envFile = Join-Path (Split-Path $PSScriptRoot -Parent) ".env"
if (Test-Path $envFile) {
  $reg = (Select-String -Path $envFile -Pattern '^\s*OPENCODE_REGISTRY=(.*)$' | Select-Object -Last 1)
  if ($reg -and $reg.Matches[0].Groups[1].Value.Trim() -ne "ghcr.io") {
    Warn ".env 里 OPENCODE_REGISTRY=$($reg.Matches[0].Groups[1].Value.Trim())：自建镜像会去镜像站拉，绕开离线包"
    Warn "想全程离线就改回 ghcr.io"
  }
}

Write-Host ""
Write-Host "下一步：" -ForegroundColor Green
Write-Host "  .\scripts\oc up build          # 用自建镜像启动（构建时 FROM 命中本地，不联网）"
Write-Host "  或在面板里直接点「构建」——它只要不带 --pull 就不会再拉取"
