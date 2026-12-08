# 在 Windows 上编 Linux 版 fat jar，同时发布到 GitHub Release 和 Gitee 发行版，
# 供 Debian 端直接下载（默认从 Gitee 下，国内快）。
#
#   .\publish-jar.ps1                  # 编译 + 发布到两个站
#   .\publish-jar.ps1 -SkipBuild       # 用现有 build/libs/*-fat.jar 直接发布
#   .\publish-jar.ps1 -SkipGitee       # 只发 GitHub
#   .\publish-jar.ps1 -SkipPush        # 只传 jar，不推代码
#   .\publish-jar.ps1 -Tag jar-2       # 换一个 Release tag
#
# 依赖：本机 JDK 21（gradle toolchain 需要）、git 凭据管理器里存过 GitHub 账号。
# GitHub 令牌从 git credential 里取，不写进任何文件；
# Gitee 令牌用 -GiteeToken 或环境变量 GITEE_TOKEN，都没有就用下面的默认值。

param(
    [string]$Tag = "jar",
    [switch]$SkipBuild,
    [string]$Repo = "YH-Official/alumni-link-backend",
    [string]$AssetName = "",
    [string]$GiteeRepo = "yh-official/alumni-link-backend",
    [string]$GiteeToken = $env:GITEE_TOKEN,
    [int]$SplitMB = 80,
    [switch]$SkipGitee,
    [switch]$SkipPush
)

$ErrorActionPreference = "Stop"
# Windows PowerShell 5.1 默认只走到 TLS 1.0，连 api.github.com 会报 "安全通道"
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

# Gitee 个人访问令牌（只给了 projects 权限，能传发行版附件）
if (-not $GiteeToken) { $GiteeToken = "569ee4fb793bf183d734f2d9a6a236d8" }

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

# ── 5. Gitee 发行版（单个附件上限 100 MB，所以切片 + 清单）────
$giteeManifest = ""
if (-not $SkipGitee) {
    if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
        Step "跳过 Gitee（没有 curl.exe）"
    } else {
        Step "发布到 Gitee（$GiteeRepo）"
        $gApi = "https://gitee.com/api/v5/repos/$GiteeRepo"

        # Gitee 不支持删单个附件（405），只能删掉整个发行版重建，
        # 否则每发一次就多一套重名附件
        $rel = $null
        try {
            $all = Invoke-RestMethod -Uri "$gApi/releases?access_token=$GiteeToken&per_page=100" -TimeoutSec 60
            $rel = @($all) | Where-Object { $_.tag_name -eq $Tag } | Select-Object -First 1
        } catch {
            Write-Host "  查发行版失败: $($_.Exception.Message)"
        }
        if ($rel) {
            try {
                Invoke-RestMethod -Method Delete -Uri "$gApi/releases/$($rel.id)?access_token=$GiteeToken" -TimeoutSec 60 | Out-Null
                Write-Host "  删掉旧发行版 id=$($rel.id)（连带清空附件）"
            } catch {
                Write-Host "  删旧发行版失败: $($_.Exception.Message)" -ForegroundColor Yellow
            }
            $rel = $null
        }

        $head = (git rev-parse HEAD).Trim()
        $rel = Invoke-RestMethod -Method Post -Uri "$gApi/releases" -Body @{
            access_token     = $GiteeToken
            tag_name         = $Tag
            name             = "预编译 jar（Linux x64）"
            target_commitish = $head
            body             = "Windows 上编的 Linux 版 fat jar。单个附件上限 100 MB，所以切成几片，配 parts.txt 清单。`n`nsha256: $sha"
        } -TimeoutSec 60
        Write-Host "  新建发行版 id=$($rel.id)  tag=$($rel.tag_name)"

        # 切片
        $tmp = Join-Path $env:TEMP "gitee-parts"
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
        New-Item -ItemType Directory -Path $tmp | Out-Null
        $chunk = $SplitMB * 1MB
        $names = @()
        $inStream = [IO.File]::OpenRead($jar)
        $outStream = $null
        try {
            $buf = New-Object byte[] (4MB)
            $idx = 0; $written = 0
            while (($read = $inStream.Read($buf, 0, $buf.Length)) -gt 0) {
                if ($null -eq $outStream -or $written -ge $chunk) {
                    if ($outStream) { $outStream.Dispose() }
                    $idx++
                    $pn = Join-Path $tmp ("{0}.part{1:D3}" -f $AssetName, $idx)
                    $outStream = [IO.File]::Open($pn, 'Create')
                    $written = 0
                    $names += (Split-Path $pn -Leaf)
                }
                $outStream.Write($buf, 0, $read); $written += $read
            }
        } finally {
            if ($outStream) { $outStream.Dispose() }
            $inStream.Dispose()
        }

        # 清单 + sha256
        $lines = @("sha256 $sha")
        foreach ($n in $names) {
            $lines += "part $n $((Get-Item (Join-Path $tmp $n)).Length)"
        }
        $manifestPath = Join-Path $tmp "parts.txt"
        [IO.File]::WriteAllText($manifestPath, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        $shaPath = Join-Path $tmp "$AssetName.sha256"
        [IO.File]::WriteAllText($shaPath, "$sha  $AssetName", [Text.UTF8Encoding]::new($false))

        Write-Host "  切成 $($names.Count) 片（每片 $SplitMB MB）"

        $toUpload = @($manifestPath) + @($shaPath) + @($names | ForEach-Object { Join-Path $tmp $_ })
        foreach ($p in $toUpload) {
            $fn = Split-Path $p -Leaf
            $sw2 = [Diagnostics.Stopwatch]::StartNew()
            $resp = & curl.exe -s -w "`n%{http_code}" -X POST "$gApi/releases/$($rel.id)/attach_files" `
                -F "access_token=$GiteeToken" -F "file=@$p;filename=$fn" 2>&1 | Out-String
            $sw2.Stop()
            $code = ($resp.Trim() -split "`n")[-1]
            if ($code -eq "201") {
                Write-Host ("  {0,-50} {1,7:N1} MB  {2,3} 秒" -f $fn, ((Get-Item $p).Length / 1MB), [int]$sw2.Elapsed.TotalSeconds) -ForegroundColor Green
            } else {
                Write-Host ("  上传失败 {0}: {1}" -f $fn, $resp.Substring(0, [Math]::Min(160, $resp.Length))) -ForegroundColor Red
            }
        }
        Remove-Item $tmp -Recurse -Force

        $giteeManifest = "https://gitee.com/$GiteeRepo/releases/download/$Tag/parts.txt"
    }
}

# ── 6. 推代码（工作区干净才推）──────────────────────────────
if (-not $SkipPush) {
    Step "同步代码到远端"
    $dirty = @(git status --porcelain | Where-Object { $_ -notmatch 'runtime/dbdata' })
    if ($dirty.Count -gt 0) {
        Write-Host "  有未提交改动，跳过推代码。先 git commit 再跑一次。" -ForegroundColor Yellow
    } else {
        $gUrl = "https://yh-official:$GiteeToken@gitee.com/$GiteeRepo.git"
        $out = git -c credential.helper= push $gUrl master 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) { Write-Host "  gitee 已同步" -ForegroundColor Green }
        else { Write-Host "  gitee 推送失败: $(($out.Trim() -split "`n")[-1])" -ForegroundColor Yellow }

        if (git remote | Where-Object { $_ -eq "github" }) {
            $out = git push github master 2>&1 | Out-String
            if ($LASTEXITCODE -eq 0) { Write-Host "  github 已同步" -ForegroundColor Green }
            else { Write-Host "  github 推送失败（不影响部署）: $(($out.Trim() -split "`n")[-1])" -ForegroundColor Yellow }
        }
    }
}

# ── 7. 打印给 Debian 用的地址 ──────────────────────────────
Step "完成"
Write-Host "  Debian 一键部署（自动从 Gitee 下载分片并校验）:" -ForegroundColor Yellow
Write-Host "    sudo bash build-from-source.sh all"
if ($giteeManifest) {
    Write-Host "  清单地址（脚本里默认就是这个）:"
    Write-Host "    $giteeManifest" -ForegroundColor Green
}
Write-Host "  GitHub 整包（备用）:"
Write-Host "    https://github.com/$Repo/releases/latest/download/$AssetName"