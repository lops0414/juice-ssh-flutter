# 一键推送 + 发布 release（凭据恢复后由人或下次会话直接跑）
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/publish_release.ps1 -BuildNumber 3037
#
# 前提：
#   * `git credential fill`（protocol=https host=github.com）能取到一个带 repo 权限的 token；
#     当前那个 `gho_` 开头的 OAuth token 已失效（api.github.com/user 返回 403）。
#   * 本机到 github.com:443 可达（会先探测，不通报错退出）。
#
# 做的事：
#   1. 探测 github.com:443 与 token 有效性（/user）
#   2. git push origin main
#   3. 用 REST API 建 release（tag = build-<N>），上传 build/app/outputs/flutter-apk/app-release.apk
#   4. 打印 release 页面与 APK 下载地址

param(
    [Parameter(Mandatory = $true)][int]$BuildNumber,
    [string]$Repo = 'sfqr0414/juice-ssh-flutter',
    [string]$Apk = 'build\app\outputs\flutter-apk\app-release.apk',
    [string]$Notes = ''
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $repoRoot
$env:GIT_TERMINAL_PROMPT = '0'

function Fail([string]$message) {
    Write-Output "  [失败] $message"
    exit 1
}

# 1) 网络
$reachable = Test-NetConnection -ComputerName github.com -Port 443 -InformationLevel Quiet -WarningAction SilentlyContinue
if (-not $reachable) { Fail 'github.com:443 不可达（网络问题，先换网络/代理）' }
Write-Output '  github.com:443 可达'

# 2) token
$cred = ("protocol=https`nhost=github.com`n`n" | & git credential fill 2>$null)
$token = ($cred | Where-Object { $_ -like 'password=*' }) -replace '^password=', ''
if (-not $token) { Fail 'git credential 里没有 token（先 gh auth login 或配置 PAT）' }
$headers = @{ Authorization = "token $token"; 'User-Agent' = 'dsh'; Accept = 'application/vnd.github+json' }
try {
    $me = Invoke-RestMethod -Uri 'https://api.github.com/user' -Headers $headers -TimeoutSec 30
} catch {
    Fail ('token 无效或被撤销：HTTP ' + [int]$_.Exception.Response.StatusCode + '（重新 gh auth login 或换新 PAT）')
}
Write-Output ('  token 有效，用户 = ' + $me.login)

# 3) push
& git push origin main
if ($LASTEXITCODE -ne 0) { Fail 'git push 失败' }
Write-Output '  推送成功'

# 4) release
$tag = "build-$BuildNumber"
if (-not $Notes) {
    $Notes = "复刻版 build $BuildNumber（详见仓库提交记录与 .research/PLAN_mdns.md）"
}
$body = @{ tag_name = $tag; name = "复刻版 build $BuildNumber"; body = $Notes; draft = $false; prerelease = $false } | ConvertTo-Json
try {
    $rel = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/releases" -Headers $headers -Body $body -ContentType 'application/json' -TimeoutSec 90
} catch {
    # 已存在就先删掉重建，保证可重复执行
    $existing = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$tag" -Headers $headers -TimeoutSec 30
    Invoke-RestMethod -Method Delete -Uri "https://api.github.com/repos/$Repo/releases/$($existing.id)" -Headers $headers -TimeoutSec 30 | Out-Null
    $rel = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/releases" -Headers $headers -Body $body -ContentType 'application/json' -TimeoutSec 90
}
Write-Output ('  release: ' + $rel.html_url)

$uploadUrl = ($rel.upload_url -replace '\{.*\}$', '') + "?name=juice-ssh-flutter-$BuildNumber.apk"
$bytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot $Apk))
$asset = Invoke-RestMethod -Method Post -Uri $uploadUrl -Headers @{ Authorization = "token $token"; 'User-Agent' = 'dsh' } -ContentType 'application/vnd.android.package-archive' -Body $bytes -TimeoutSec 600
Write-Output ('  APK: ' + $asset.browser_download_url)
