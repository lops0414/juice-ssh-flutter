# 连接耗时真机测量脚本（可重复使用）
#
# 用法：  pwsh -File tools/measure_connect.ps1 -Tag ip1 -RowY 880
#
# 流程（对应 .research/PLAN_mdns.md 的测量协议）：
#   1. force-stop 应用再启动，保证从首页开始
#   2. 截图确认首页（黄色标题栏），不是首页就直接中止，避免 tap 打在终端上
#   3. tap 目标行，然后连拍 10 帧并记录每帧的设备时间戳
#   4. 用 (540,1600) 像素判"连接中(黑)"还是"终端(深青)"，给出首个终端帧相对首帧的时间差

param(
    [Parameter(Mandatory = $true)][string]$Tag,
    [Parameter(Mandatory = $true)][int]$RowY,
    [string]$Device = 'd36b8b5d',
    [string]$Adb = 'D:\dev\android-sdk\platform-tools\adb.exe',
    [string]$Python = 'C:\Users\xiaoy\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe',
    [string]$Package = 'com.juicessh.juice_ssh_flutter',
    [int]$Frames = 10,
    [int]$WaitSeconds = 6
)

$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $repo

function Invoke-Adb([string]$Command) {
    return (& $Adb -s $Device shell $Command 2>&1)
}

# 1) 回到首页
Invoke-Adb "am force-stop $Package" | Out-Null
Start-Sleep -Milliseconds 800
Invoke-Adb "am start -n $Package/.MainActivity" | Out-Null
Start-Sleep -Seconds $WaitSeconds

# 2) 确认首页（黄色标题栏），否则中止
Invoke-Adb 'screencap -p /sdcard/base.png' | Out-Null
(& $Adb -s $Device pull '/sdcard/base.png' ".research/base_$Tag.png" 2>&1) | Out-Null
$header = & $Python -c "from PIL import Image; px=Image.open('.research/base_$Tag.png'.replace(chr(92),'/')).convert('RGB').load(); p=px[500,100]; print('%d %d %d' % p)"
$hp = $header.Trim().Split(' ')
$isHome = ([int]$hp[0] -gt 200) -and ([int]$hp[1] -gt 170) -and ([int]$hp[2] -lt 140)
if (-not $isHome) {
    Write-Output "  [中止] 不在首页（标题栏像素 $header），本次测量作废"
    exit 2
}

# 3) 点击 + 连拍（远程命令用单引号，避免 PowerShell 抢走 $(date ...) 和 $i）
$remote = 'input tap 540 {0}; for i in 1 2 3 4 5 6 7 8 9 10; do echo "FRAME $i $(date +%s%3N)"; screencap -p /sdcard/p$i.png; done' -f $RowY
$out = Invoke-Adb $remote
for ($i = 1; $i -le $Frames; $i++) {
    (& $Adb -s $Device pull "/sdcard/p$i.png" ".research/${Tag}_f$i.png" 2>&1) | Out-Null
}

# 4) 帧时间戳
$stamps = @{}
foreach ($line in $out) {
    if ($line -match 'FRAME (\d+) (\d+)') { $stamps[[int]$matches[1]] = [long]$matches[2] }
}
if ($stamps.Count -eq 0) {
    Write-Output '  [中止] 没拿到帧时间戳'
    exit 3
}
$first = ($stamps.Keys | Sort-Object | Select-Object -First 1)
$t0 = $stamps[$first]

# 5) 判定每帧状态
# 判别用**整帧平均亮度**：连接中是纯黑底（≈5-15），终端是整屏深青底（≈40+）。
# 单点取样会被柠檬高光/文字误判（实测出现过 TCTCC 这种脏序列）。
$py = @"
from PIL import Image, ImageStat
res = []
means = []
for i in range(1, $($Frames) + 1):
    try:
        im = Image.open('.research/${Tag}_f%d.png' % i).convert('L')
    except Exception:
        res.append('?'); means.append(0); continue
    m = ImageStat.Stat(im).mean[0]
    means.append(round(m, 1))
    res.append('T' if m > 28 else 'C')
print(''.join(res))
print(' '.join(str(x) for x in means))
"@
$pyOut = & $Python -c $py
$modes = ($pyOut | Select-Object -First 1).Trim()
$means = ($pyOut | Select-Object -Last 1).Trim()
Write-Output "  行 $Tag（y=$RowY）帧序列 C=连接中 T=终端: $modes"
Write-Output "  整帧平均亮度: $means"

$idx = $modes.IndexOf('T')
if ($idx -ge 0) {
    $frameNo = $idx + 1
    $dt = $stamps[$frameNo] - $t0
    Write-Output "  首个终端帧 #$frameNo，相对首帧 +${dt}ms（首帧本身约 250-350ms 后拍到）"
} else {
    Write-Output '  10 帧内未出现终端画面'
}