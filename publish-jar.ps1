# 在 Windows 上编 Linux 版 fat jar，并发布到 GitHub Release，供 Debian 端直接下载。
#
#   .\publish-jar.ps1                  # 编译 + 发布到 tag=jar 的 Release
#   .\publish-jar.ps1 -SkipBuild       # 用现有 build/libs/*-fat.jar 直接发布
#   .\publish-jar.ps1 -Tag jar-2       # 换一个 Release tag
#
# 依赖：本机 JDK 21（gradle toolchain 需要）、git 凭据管理器里存过 GitHub 账号。
# 令牌从 git credential 里取，不写进任何文件；需要 repo 权限（GCM 里的是 gho_ 令牌）。

param(
    [string]$Tag = "jar",
    [switch]$SkipBuild,
    [string]$Repo = "YH-Official/alumni-link-backend",
    [string]$AssetName = ""
)

$ErrorActionPreference = "Stop"
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }

# ── 1. 构建 ────────────────────────────────────────────────
$jar = Join-Path $root "build/libs/alumni-link-1.0.0-SNAPSHOT-fat.jar"
if (-not $SkipBuild) {
    Step "编译 Linux 版 jar（-PtargetOs=linux）"
    & .\gradlew.bat bootJar -PtargetOs=linux --console=plain
    if ($LASTEXITCODE -ne 0) { throw "Gradle 构建失败" }
}

if (-not (Test-Path $jar)) {
    $cand = Get-ChildItem (Join-Path $root "build/libs") -Filter "*-fat.jar" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($cand) { $jar = $cand.FullName } else { throw "找不到 *-fat.jar，先去掉 -SkipBuild 编一次" }
}

$item = Get-Item $jar
if ($item.Length -lt 100MB) { throw "$($item.Name) 只有 $([math]::Round($item.Length/1MB,1)) MB，不像完整的 fat jar" }
if (-not $AssetName) { $AssetName = $item.Name }

# 确认真的编的是 Linux 版
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($jar)
$skiko = $zip.Entries | Where-Object { $_.FullName -match 'skiko-awt-runtime-.*\.jar' } |
         ForEach-Object { Split-Path $_.FullName -Leaf }
$zip.Dispose()
if (-not ($skiko -match 'linux')) {
    throw "这个 jar 里没有 Linux 版 skiko 原生库（当前: $($skiko -join ', ')），不要在 Windows 上直接发"
}
Step "产物检查通过"
Write-Host "  文件: $($item.Name)"
Write-Host "  大小: $([math]::Round($item.Length/1MB,1)) MB"
Write-Host "  skiko: $($skiko -join ', ')"

$sha = (Get-FileHash $jar -Algorithm SHA256).Hash.ToLower()
Write-Host "  sha256: $sha"

# ── 2. 取令牌 ──────────────────────────────────────────────
$cred = ("protocol=https`nhost=github.com`n`n" | git credential fill) 2>$null
$token = (($cred | Select-String '^password=') -replace '^password=', '').Trim()
if (-not $token) { throw "git 凭据里没有 github.com 的令牌，先 git push 一次让 GCM 存上" }

$headers = @{
    Authorization          = "token $token"
    Accept                 = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "alumni-link-publish"
}

# ── 3. 删掉旧 Release（同一个 tag 直接覆盖）───────────────────
Step "准备 Release（tag: $Tag）"
try {
    Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$Tag" -Headers $headers | Out-Null
    Write-Host "  同名 Release 已存在，先删掉"
    Invoke-RestMethod -Method Delete -Uri "https://api.github.com/repos/$Repo/releases/tags/$Tag" -Headers $headers | Out-Null
} catch {
    if ($_.Exception.Response.StatusCode.value__ -ne 404) { throw }
    Write-Host "  没有同名 Release，新建"
}

$body = @{
    tag_name         = $Tag
    target_commitish = "master"
    name         = "预编译 jar（Linux x64）"
    body         = "Windows 上编的 Linux 版 fat jar，Debian 端直接下载部署，不用现场编译。`n`nsha256: ``$sha``"
    draft        = $false
    prerelease   = $false
} | ConvertTo-Json

$release = Invoke-RestMethod -Method Post `
    -Uri "https://api.github.com/repos/$Repo/releases" `
    -Headers $headers -Body $body -ContentType "application/json; charset=utf-8"
Write-Host "  Release: $($release.html_url)"

# ── 4. 上传资产 ────────────────────────────────────────────
$uploadBase = ($release.upload_url -replace '\{\?.*\}$', '')

Step "上传 jar（$([math]::Round($item.Length/1MB,1)) MB，可能要几分钟）"
$up = "$uploadBase`?name=$([uri]::EscapeDataString($AssetName))&label=$([uri]::EscapeDataString($AssetName))"
$headers2 = $headers.Clone()
$headers2["Content-Type"] = "application/octet-stream"
$sw = [Diagnostics.Stopwatch]::StartNew()
Invoke-RestMethod -Method Post -Uri $up -Headers $headers2 -InFile $jar -TimeoutSec 3600 | Out-Null
$sw.Stop()
Write-Host ("  完成，用时 {0:N0} 秒（{1:N2} MB/s）" -f $sw.Elapsed.TotalSeconds, ($item.Length/1MB/$sw.Elapsed.TotalSeconds))

Step "上传 sha256"
$shaFile = Join-Path $env:TEMP "$AssetName.sha256"
"$sha  $AssetName" | Set-Content -Path $shaFile -Encoding ascii -NoNewline
$up2 = "$uploadBase`?name=$([uri]::EscapeDataString("$AssetName.sha256"))"
Invoke-RestMethod -Method Post -Uri $up2 -Headers $headers2 -InFile $shaFile -TimeoutSec 300 | Out-Null
Remove-Item $shaFile -Force

# ── 5. 打印给 Debian 用的地址 ──────────────────────────────
Step "完成"
Write-Host "  下载地址（固定，指向 latest）:"
Write-Host "    https://github.com/$Repo/releases/latest/download/$AssetName" -ForegroundColor Green
Write-Host "  或指定 tag:"
Write-Host "    https://github.com/$Repo/releases/download/$Tag/$AssetName"
Write-Host ""
Write-Host "  Debian 上执行：" -ForegroundColor Yellow
Write-Host "    bash build-from-source.sh fetch    # 下载 jar"
Write-Host "    bash build-from-source.sh build    # 直接用这个 jar 打镜像"