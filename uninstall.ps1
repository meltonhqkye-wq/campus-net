#Requires -Version 5.1
<#
    uninstall.ps1 —— 取消开机自启

    会把两种方式装的都清掉：计划任务 + 启动文件夹里的看门狗。
    默认保留 campus-net 目录（脚本、配置、日志都还在），
    加 -Purge 连同整个目录一起删掉。
    注意：删掉 credential.dpapi 后需要重新运行 setup.ps1 录入密码。
#>
[CmdletBinding()]
param(
    [switch]$Purge
)

$ErrorActionPreference = 'Stop'

$ScriptDir    = $PSScriptRoot
$TaskName     = 'CampusNet-AutoLogin'
$VbsName      = 'CampusNet-Watchdog.vbs'
$StartupDir   = [Environment]::GetFolderPath('Startup')
$VbsInStartup = Join-Path $StartupDir $VbsName

Write-Host ''
Write-Host '══════════════════════════════════════════════════' -ForegroundColor Cyan
Write-Host '   取消开机自启' -ForegroundColor Cyan
Write-Host '══════════════════════════════════════════════════' -ForegroundColor Cyan
Write-Host ''

# ── 1. 计划任务
$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($t) {
    try {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        Write-Host "✓ 已移除计划任务 [$TaskName]" -ForegroundColor Green
    } catch {
        Write-Host "✗ 移除计划任务失败：$($_.Exception.Message)" -ForegroundColor Red
    }
} else {
    Write-Host '· 没有计划任务（本来就没装，或装的是启动文件夹方式）' -ForegroundColor DarkGray
}

# ── 2. 启动文件夹
if (Test-Path $VbsInStartup) {
    Remove-Item -Path $VbsInStartup -Force
    Write-Host "✓ 已移除启动项 [$VbsName]" -ForegroundColor Green
} else {
    Write-Host '· 启动文件夹里没有对应项' -ForegroundColor DarkGray
}

# ── 3. 结束正在跑的看门狗进程
$killed = 0
try {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*campus-net-watch.ps1*' } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            $killed++
        }
} catch { }
if ($killed -gt 0) {
    Write-Host "✓ 已结束 $killed 个看门狗进程" -ForegroundColor Green
} else {
    Write-Host '· 没有正在运行的看门狗进程' -ForegroundColor DarkGray
}

# ── 4. 可选：删目录
if ($Purge) {
    Write-Host ''
    Write-Host "即将删除整个目录：$ScriptDir" -ForegroundColor Yellow
    Write-Host '（含账号配置、加密密码、日志 —— 不可恢复）' -ForegroundColor Yellow
    $go = Read-Host '确认删除？输入 yes'
    if ($go -eq 'yes') {
        Set-Location $env:USERPROFILE
        Remove-Item -Path $ScriptDir -Recurse -Force
        Write-Host '✓ 已删除' -ForegroundColor Green
    } else {
        Write-Host '已取消删除目录。' -ForegroundColor DarkGray
    }
} else {
    Write-Host ''
    Write-Host "· 保留了 $ScriptDir" -ForegroundColor DarkGray
    Write-Host '  想彻底清理请运行: .\uninstall.ps1 -Purge' -ForegroundColor DarkGray
}
Write-Host ''
