#Requires -Version 5.1
<#
    setup.ps1 —— 一次性安装向导

      1. 录入账号 + 密码（密码用 DPAPI 加密，只有你这个 Windows 账户能解开）
      2. 写出 config.json
      3. 自动探测可用的 [端点 x 运营商] 组合（需要先注销当前在线会话）
      4. 安装开机自启（见 install.ps1）
      5. 立即跑一次认证做验收

    只更新密码：  .\setup.ps1 -PasswordOnly
#>
[CmdletBinding()]
param(
    [string]$Account,
    [switch]$PasswordOnly,
    [switch]$SkipProbe,
    [switch]$SkipAutostart,
    [switch]$ReuseCredential,   # 已有 credential.dpapi 时跳过密码输入（改网卡/重跑探测用）
    [switch]$Yes,               # 所有确认一律当作「是」，不再询问
    [int]$IntervalSeconds = 180
)

$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$ConfigPath = Join-Path $ScriptDir 'config.json'
$CredPath   = Join-Path $ScriptDir 'credential.dpapi'
$MainScript = Join-Path $ScriptDir 'campus-net.ps1'

function Read-Cfg {
    if (-not (Test-Path $ConfigPath)) { return $null }
    try { return (Get-Content $ConfigPath -Raw -Encoding UTF8) | ConvertFrom-Json } catch { return $null }
}

Write-Host ''
Write-Host '══════════════════════════════════════════════════' -ForegroundColor Cyan
Write-Host '   校园网自动认证 · 安装向导' -ForegroundColor Cyan
Write-Host '══════════════════════════════════════════════════' -ForegroundColor Cyan
Write-Host ''

# ────────────────────────────────────────── 1. 配置骨架

$cfg = Read-Cfg
if (-not $cfg) {
    $cfg = [pscustomobject]@{
        account    = ''
        adapter    = '以太网'
        portalIp   = '172.16.253.3'
        portalPort = 801
        acIp       = '172.16.253.1'
        probeUrl   = 'http://connect.rom.miui.com/generate_204'
        endpoint   = 'portal'
        isp        = 0
        mac        = '000000000000'
        jsVersion  = '3.3.2'
    }
    Write-Host '· 新建配置'
} else {
    Write-Host "· 已有配置：账号=$($cfg.account) 端点=$($cfg.endpoint) 运营商=$($cfg.isp)"
}

# ────────────────────────────────────────── 2. 账号

if (-not $PasswordOnly) {
    if (-not $Account) {
        $tip = ''
        if ($cfg.account) { $tip = "（直接回车保留 $($cfg.account)）" }
        $Account = Read-Host "请输入校园网账号 $tip"
    }
    if ($Account) { $cfg.account = $Account.Trim() }
    if (-not $cfg.account) { throw '账号不能为空' }
}

# ────────────────────────────────────────── 3. 网卡名确认

if (-not $PasswordOnly) {
    $nets = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' }
    if ($nets) {
        Write-Host ''
        Write-Host '· 当前有 IP 的网卡：'
        $nets | ForEach-Object {
            $mark = ''
            if ($_.InterfaceAlias -eq $cfg.adapter) { $mark = '  <- 当前配置' }
            Write-Host "    $($_.InterfaceAlias)  $($_.IPAddress)$mark"
        }
        if ($Yes) {
            Write-Host "  网卡沿用 [$($cfg.adapter)]"
        } else {
            $a = Read-Host "  用哪块网卡？直接回车用 [$($cfg.adapter)]"
            if ($a) { $cfg.adapter = $a.Trim() }
        }
    }
}

# ────────────────────────────────────────── 4. 密码

Write-Host ''
if ($ReuseCredential -and (Test-Path $CredPath)) {
    Write-Host '· 沿用已有的 credential.dpapi（密码没动）' -ForegroundColor DarkGray
} else {
    Write-Host '· 保存密码（输入时不显示）'
    $sec = Read-Host '请输入校园网密码' -AsSecureString
    if ($sec.Length -eq 0) { throw '密码不能为空，已中止' }

    # ConvertFrom-SecureString 默认就是当前用户 + 当前机器的 DPAPI 保护。
    # 用 .NET 直接写，不用 Set-Content —— 后者会补一个换行，
    # 读回来时会让 ConvertTo-SecureString 报「输入字符串的格式不正确」。
    $enc = $sec | ConvertFrom-SecureString
    [System.IO.File]::WriteAllText($CredPath, $enc, (New-Object System.Text.ASCIIEncoding))
    Write-Host '  ✓ 已加密写入 credential.dpapi' -ForegroundColor Green
}

# ────────────────────────────────────────── 5. 写配置

$json = $cfg | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host '  ✓ 已写入 config.json' -ForegroundColor Green

if ($PasswordOnly) {
    Write-Host ''
    Write-Host '密码已更新。' -ForegroundColor Green
    exit 0
}

# ────────────────────────────────────────── 6. 探测端点 / 运营商

function Stop-Watchdog {
    $killed = 0
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*campus-net-watch.ps1*' } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            $killed++
        }
    if ($killed -gt 0) { Start-Sleep -Seconds 2 }
    return $killed
}

if (-not $SkipProbe) {
    Write-Host ''
    Write-Host '──────────────────────────────────────────────────' -ForegroundColor Cyan
    Write-Host '下一步：自动探测认证协议。' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '  探测必须处于「未认证」状态，所以会先注销当前会话，' -ForegroundColor Yellow
    Write-Host '  期间会断网几秒到几十秒（探测完若成功会自动恢复）。' -ForegroundColor Yellow
    Write-Host ''
    if ($Yes) {
        $go = 'y'
        Write-Host '  现在探测？自动确认：是' -ForegroundColor DarkGray
    } else {
        $go = Read-Host '现在探测？[Y/n]'
    }
    if ($go -eq '' -or $go -match '^[Yy]') {
        # 看门狗每 3 分钟会自己登录一次，会把探测搅乱 —— 先把它停掉
        $killed = Stop-Watchdog
        if ($killed -gt 0) { Write-Host "  · 已暂停看门狗（$killed 个进程）" -ForegroundColor DarkGray }

        Write-Host ''
        & $MainScript -Logout | Out-Null
        Start-Sleep -Seconds 2

        & $MainScript -Probe -Force
        if ($LASTEXITCODE -ne 0) {
            Write-Host ''
            Write-Host '探测没找到可用组合。' -ForegroundColor Red
            Write-Host '把上面的输出发给我，我据此调整脚本。' -ForegroundColor Red
            Write-Host '（继续装自启；认证组合可以之后重跑 setup.ps1 -SkipAutostart 再探）' -ForegroundColor DarkGray
        }

        # 无论探测成败都把看门狗拉回来
        if ($killed -gt 0) {
            Write-Host ''
            & (Join-Path $ScriptDir 'install.ps1') -Method Startup | Out-Null
            Write-Host '  · 看门狗已恢复' -ForegroundColor DarkGray
            $script:WatchdogRestored = $true
        }
    } else {
        Write-Host '  已跳过探测，保留当前配置的端点/运营商。' -ForegroundColor DarkGray
    }
}

# ────────────────────────────────────────── 7. 开机自启

# 探测那一步如果已经恢复过看门狗，这里就别再装一遍
if ($SkipAutostart) {
    # 显式跳过
} elseif ($script:WatchdogRestored) {
    Write-Host ''
    Write-Host '· 开机自启已在上一步装好，跳过' -ForegroundColor DarkGray
} else {
    Write-Host ''
    & (Join-Path $ScriptDir 'install.ps1') -IntervalSeconds $IntervalSeconds
}

# ────────────────────────────────────────── 8. 验收

Write-Host ''
Write-Host '──────────────────────────────────────────────────' -ForegroundColor Cyan
Write-Host '验收：立即执行一次认证' -ForegroundColor Cyan
Write-Host ''
& $MainScript -Login -Force
$ok = ($LASTEXITCODE -eq 0)

Write-Host ''
if ($ok) {
    Write-Host '✓ 全部完成 —— 现在能上网了。' -ForegroundColor Green
    Write-Host '  以后开机会自动认证，掉线也会自动恢复。' -ForegroundColor Green
} else {
    Write-Host '认证没成功，请把上面的输出发给我。' -ForegroundColor Red
}
Write-Host ''
