#Requires -Version 5.1
<#
    campus-net-watch.ps1 —— 常驻看门狗

    由启动文件夹里的 CampusNet-Watchdog.vbs 在登录时以隐藏窗口拉起，然后一直待着：
    每 N 秒调一次 campus-net.ps1 -Watchdog（已在线就静默返回，不写日志、不占资源）。
    用互斥量保证只有一个实例，重复启动会直接退出。

    想停掉它：运行 uninstall.ps1
#>
[CmdletBinding()]
param(
    [int]$IntervalSeconds = 180
)

$ErrorActionPreference = 'Stop'

$MainScript = Join-Path $PSScriptRoot 'campus-net.ps1'
if (-not (Test-Path $MainScript)) { exit 1 }

# ── 单实例：拿到互斥量才继续，拿不到说明已经在跑了
$mutex = New-Object System.Threading.Mutex($false, 'Local\CampusNetWatchdog')
$owned = $false
try {
    $owned = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    # 上一任进程被强杀了，互斥量被遗弃 —— 归我们接管
    $owned = $true
}
if (-not $owned) { exit 0 }

try {
    $first = $true
    while ($true) {
        try {
            # 用 & 调用：里面的 exit 只结束它自己，不会把我们带走。
            # 只有开机后的第一轮才等网卡（刚登录时 DHCP 可能还没落定），
            # 之后每轮都立刻返回，不在那儿干等 120 秒
            if ($first) {
                & $MainScript -Watchdog -WaitForNetwork
                $first = $false
            } else {
                & $MainScript -Watchdog
            }
        } catch {
            # 看门狗不能死，单次失败就等下一轮。
            # 但绝不能把异常吞掉 —— 否则脚本坏了你只会看到「一直连不上网」，
            # 却完全不知道原因。写进日志。
            try {
                $line = '{0}  [看门狗异常] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $_.Exception.Message
                Add-Content -Path (Join-Path $PSScriptRoot 'campus-net.log') -Value $line -Encoding UTF8
            } catch { }
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
