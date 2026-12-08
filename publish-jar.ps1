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
# Windows PowerShell 5.1 默认只走到 TLS 1.0，连 api.github.com 会报 "安全通道"
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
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

# ── 3. 找现成的 Release，没有才新建（同一个 tag 复用，不删 Release）──
Step "准备 Release（tag: $Tag）"
$release = $null
try {
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$Tag" -Headers $headers -TimeoutSec 60
    Write-Host "  已有同名 Release，替换里面的资产"
} catch {
    $code = $null
    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
    if ($code -ne 404) { throw }
    Write-Host "  没有同名 Release，新建"
}

if (-not $release) {
    $body = @{
        tag_name         = $Tag
        target_commitish = "master"
        name             = "预编译 jar（Linux x64）"
        body             = "Windows 上编的 Linux 版 fat jar，Debian 端直接下载部署，不用现场编译。`n`nsha256: ``$sha``"
        draft            = $false
        prerelease       = $false
    } | ConvertTo-Json
    $release = Invoke-RestMethod -Method Post `
        -Uri "https://api.github.com/repos/$Repo/releases" `
        -Headers $headers -Body $body -ContentType "application/json; charset=utf-8" -TimeoutSec 60
}
Write-Host "  Release: $($release.html_url)"

# 同名旧资产先删掉，否则上传会 422
foreach ($a in @($release.assets)) {
    if ($a.name -eq $AssetName -or $a.name -eq "$AssetName.sha256") {
        Write-Host "  删除旧资产 $($a.name)"
        try {
            Invoke-RestMethod -Method Delete -Uri $a.url -Headers $headers -TimeoutSec 60 | Out-Null
        } catch {
            Write-Host "  删除失败（继续）: $($_.Exception.Message)"
        }
    }
}

# ── 4. 上传资产 ────────────────────────────────────────────
$uploadBase = ($release.upload_url -replace '\{\?.*\}$', '')

# Invoke-RestMethod 在 5.1 上要把整个文件读进内存（155 MB 只有 1 MB/s）；
# 用 HttpClient 流式上传能跑满带宽，失败再退回 Invoke-RestMethod。
function Upload-File($url, $file) {
    try {
        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromHours(2)
        $stream = [IO.File]::OpenRead($file)
        try {
            $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $url)
            [void]$req.Headers.TryAddWithoutValidation("Authorization", "token $script:token")
            [void]$req.Headers.TryAddWithoutValidation("User-Agent", "alumni-link-publish")
            [void]$req.Headers.TryAddWithoutValidation("Accept", "application/vnd.github+json")
            $content = New-Object System.Net.Http.StreamContent($stream)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("application/octet-stream")
            $req.Content = $content
            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode): $text" }
        } finally {
            $stream.Dispose()
            $client.Dispose()
        }
    } catch {
        Write-Host "  流式上传失败（$($_.Exception.Message)），改用 Invoke-RestMethod 重试"
        Invoke-RestMethod -Method Post -Uri $url -Headers $headers2 -InFile $file -TimeoutSec 3600 | Out-Null
    }
}

Step "上传 jar（$([math]::Round($item.Length/1MB,1)) MB，可能要几分钟）"
$up = "$uploadBase`?name=$([uri]::EscapeDataString($AssetName))&label=$([uri]::EscapeDataString($AssetName))"
$headers2 = $headers.Clone()
$headers2["Content-Type"] = "application/octet-stream"
$sw = [Diagnostics.Stopwatch]::StartNew()
Upload-File $up $jar
$sw.Stop()
Write-Host ("  完成，用时 {0:N0} 秒（{1:N2} MB/s）" -f $sw.Elapsed.TotalSeconds, ($item.Length/1MB/[math]::Max($sw.Elapsed.TotalSeconds,1)))

Step "上传 sha256"
$shaFile = Join-Path $env:TEMP "$AssetName.sha256"
"$sha  $AssetName" | Set-Content -Path $shaFile -Encoding ascii -NoNewline
$up2 = "$uploadBase`?name=$([uri]::EscapeDataString("$AssetName.sha256"))"
Upload-File $up2 $shaFile
Remove-Item $shaFile -Force

# 让 tag 指向当前提交，Release 页面才对得上代码
try {
    $head = (git rev-parse HEAD).Trim()
    $tagBody = @{ sha = $head; force = $true } | ConvertTo-Json
    Invoke-RestMethod -Method Patch -Uri "https://api.github.com/repos/$Repo/git/refs/tags/$Tag" `
        -Headers $headers -Body $tagBody -ContentType "application/json" -TimeoutSec 60 | Out-Null
    Write-Host "  tag $Tag -> $($head.Substring(0,7))"
} catch {
    Write-Host "  （tag 没跟着更新，不影响下载）"
}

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