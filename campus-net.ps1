#Requires -Version 5.1
<#
    campus-net.ps1 —— 校园网 (Dr.COM eportal) 自动认证

    用法:
      -Status          查看网卡 / IP / MAC / 在线状态
      -Login (默认)    确保已认证；已在线则直接退出
      -Watchdog        同 -Login，但静默运行，供计划任务调用
      -Logout          注销当前认证
      -Probe           逐个尝试 [端点 x 运营商 x MAC] 组合，找到可用组合并写回配置
      -Force           手动运行时始终输出详细过程

    依赖同目录下的 config.json 和 credential.dpapi（由 setup.ps1 生成）。
#>
[CmdletBinding()]
param(
    [switch]$Login,
    [switch]$Logout,
    [switch]$Status,
    [switch]$Watchdog,
    [switch]$Probe,
    [switch]$Force,
    [switch]$WaitForNetwork   # 网卡还没起来时，最多等 120 秒
)

$ErrorActionPreference = 'Stop'

$ScriptDir   = $PSScriptRoot
$ConfigPath  = Join-Path $ScriptDir 'config.json'
$CredPath    = Join-Path $ScriptDir 'credential.dpapi'
$LogPath     = Join-Path $ScriptDir 'campus-net.log'
$MaxLogBytes = 1MB
$script:Silent = [bool]$Watchdog

# ─────────────────────────────────────────────────────────── 输出 / 日志

function Write-Log {
    param(
        [string]$Message,
        [switch]$NoFile,
        [switch]$Always   # 跳过重复抑制，强制记一条
    )

    if (-not $script:Silent) { Write-Host $Message }
    if ($NoFile) { return }
    # 空消息只是屏上的分隔行，不落盘，也别去碰去重状态
    if (-not $Message) { return }

    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt $MaxLogBytes) {
            Move-Item -Path $LogPath -Destination "$LogPath.old" -Force
        }

        # 看门狗每 3 分钟跑一次。同一个原因（没插网线、密码过期、没配置）
        # 会反复出现，只记第一次，免得日志被刷爆。
        # 只压制「连续重复」：登录成功前必然先记一条「探测到未认证」，
        # 状态被它顶掉了，所以每次成功的自愈都还是会如实记下来。
        if (-not $Always) {
            $stateFile = Join-Path $ScriptDir '.laststate'
            $prev = ''
            if (Test-Path $stateFile) {
                $raw = Get-Content -Path $stateFile -Raw
                # 文件里只剩一个 BOM 时 -Raw 返回 $null，直接 .Trim() 会抛
                # 「不能对 Null 值表达式调用方法」，而异常又被下面的 catch 吞掉
                # —— 结果就是日志从此彻底静默，查都没法查
                if ($raw) { $prev = $raw.Trim() }
            }
            if ($prev -eq $Message) { return }
            Set-Content -Path $stateFile -Value $Message -Encoding UTF8 -NoNewline
        }

        $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    } catch {
        # 日志写失败不能影响主流程，但也绝不能悄悄消失 ——
        # 否则「看门狗明明在跑却什么都没记」这种问题根本查不出来
        try {
            $err = '{0}  [日志写入失败] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $_.Exception.Message
            Add-Content -Path (Join-Path $ScriptDir 'campus-net-error.log') -Value $err -Encoding UTF8
        } catch { }
    }
}

# ─────────────────────────────────────────────────────────── 配置 / 凭据

function Get-Config {
    if (-not (Test-Path $ConfigPath)) { return $null }
    try {
        return (Get-Content -Path $ConfigPath -Raw -Encoding UTF8) | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Save-Config {
    param($Config)
    $json = $Config | ConvertTo-Json -Depth 6
    # 不带 BOM 的 UTF-8
    [System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-PlainPassword {
    if (-not (Test-Path $CredPath)) { return $null }
    try {
        # 必须 Trim：credential.dpapi 是十六进制文本，末尾可能带换行，
        # ConvertTo-SecureString 遇到尾部空白会抛「输入字符串的格式不正确」
        $hex = (Get-Content -Path $CredPath -Raw).Trim()
        if (-not $hex) { return $null }

        $sec  = ConvertTo-SecureString -String $hex
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    } catch {
        return $null
    }
}

# ─────────────────────────────────────────────────────────── HTTP

function Convert-StreamToText {
    param($Stream)
    if (-not $Stream) { return '' }
    $ms = New-Object System.IO.MemoryStream
    $Stream.CopyTo($ms)
    $bytes = $ms.ToArray()
    $ms.Dispose()
    try {
        return [System.Text.Encoding]::GetEncoding('gb2312').GetString($bytes)
    } catch {
        return [System.Text.Encoding]::UTF8.GetString($bytes)
    }
}

<#
    直接用 .NET 发请求：
      - Proxy = $null     绕开任何系统/环境代理（机器上装了 ACLOS / Wintun 虚拟网卡）
      - 不做自动跳转      未认证时 Dr.COM 会 302 到门户页，我们要看得到这个 302
#>
function Invoke-Http {
    param(
        [string]$Url,
        [int]$TimeoutSec = 5,
        [switch]$NoRedirect
    )

    $req = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Proxy              = $null
        $req.Timeout            = $TimeoutSec * 1000
        $req.ReadWriteTimeout   = $TimeoutSec * 1000
        $req.AllowAutoRedirect  = -not $NoRedirect
        $req.KeepAlive          = $false
        $req.UserAgent          = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'

        $resp   = $req.GetResponse()
        $status = [int]$resp.StatusCode
        $loc    = $resp.Headers['Location']
        $body   = Convert-StreamToText $resp.GetResponseStream()
        $resp.Close()

        return [pscustomobject]@{ Ok = $true; Status = $status; Body = $body; Location = $loc; Error = '' }
    } catch {
        $ex   = $_.Exception
        $resp = $null
        if ($ex -is [System.Net.WebException]) { $resp = $ex.Response }

        if ($resp) {
            $status = [int]$resp.StatusCode
            $loc    = $resp.Headers['Location']
            $body   = Convert-StreamToText $resp.GetResponseStream()
            $resp.Close()
            return [pscustomobject]@{ Ok = $true; Status = $status; Body = $body; Location = $loc; Error = '' }
        }
        return [pscustomobject]@{ Ok = $false; Status = 0; Body = ''; Location = ''; Error = $ex.Message }
    } finally {
        if ($req) { $req.Abort() }
    }
}

function ConvertFrom-Jsonp {
    param([string]$Text)
    if (-not $Text) { return $null }
    $t = $Text.Trim()
    $m = [regex]::Match($t, '^[\w$]+\s*\(\s*(\{.*\})\s*\)\s*;?$', 'Singleline')
    if ($m.Success) { $t = $m.Groups[1].Value }
    try { return ($t | ConvertFrom-Json) } catch { return $null }
}

# ─────────────────────────────────────────────────────────── 网卡 / 在线状态

function Get-CampusNetInfo {
    param([string]$AdapterName)

    $adapter = $null
    if ($AdapterName) {
        $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    }
    if (-not $adapter) {
        # 回退：取默认路由所在的那块网卡
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                 Sort-Object RouteMetric, ifIndex | Select-Object -First 1
        if ($route) {
            $adapter = Get-NetAdapter -InterfaceIndex $route.ifIndex -ErrorAction SilentlyContinue
        }
    }
    if (-not $adapter) { return $null }

    $ipInfo = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object { $_.IPAddress -notlike '169.254.*' } |
              Select-Object -First 1
    $ip = $null
    if ($ipInfo) { $ip = $ipInfo.IPAddress }

    $mac = ''
    if ($adapter.MacAddress) { $mac = ($adapter.MacAddress -replace '[-:]', '').ToLower() }

    return [pscustomobject]@{
        Name   = $adapter.Name
        Status = "$($adapter.Status)"
        Ip     = $ip
        Mac    = $mac
    }
}

function Test-Online {
    param([int]$TimeoutSec = 4)
    $cfg = Get-Config
    $probeUrl = 'http://connect.rom.miui.com/generate_204'
    if ($cfg -and $cfg.probeUrl) { $probeUrl = $cfg.probeUrl }

    $r = Invoke-Http -Url $probeUrl -TimeoutSec $TimeoutSec -NoRedirect
    return ($r.Ok -and $r.Status -eq 204)
}

<#
    看门狗是否在跑 —— 靠它持有的那个互斥量判断。
    拿到 => 没人在跑；拿不到 => 已经有人持着 => 在跑。
#>
function Test-WatchdogRunning {
    try {
        $m = New-Object System.Threading.Mutex($false, 'Local\CampusNetWatchdog')
        try {
            $got = $m.WaitOne(0)
        } catch [System.Threading.AbandonedMutexException] {
            # 上一任被强杀留下的遗弃互斥量，算作没人跑
            $m.ReleaseMutex()
            return $false
        }
        if ($got) { $m.ReleaseMutex(); return $false }
        return $true
    } catch {
        return $false
    }
}

# ─────────────────────────────────────────────────────────── 请求构造

$script:EndpointNames = @{
    'portal'    = '新版Portal协议 (c=Portal&a=login)'
    'drcom'     = '本地认证 (drcom/login)'
    'acsetting' = '旧版协议 (c=ACSetting&a=Login)'
}

function Build-LoginUrl {
    param(
        [string]$Endpoint,
        [int]$Isp,
        [string]$Account,
        [string]$Password,
        [string]$Ip,
        [string]$Mac,
        [string]$PortalBase,
        [string]$AcIp,
        [string]$JsVersion
    )

    $ts    = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $eAcct = [uri]::EscapeDataString(",$Isp,$Account")
    $ePwd  = [uri]::EscapeDataString($Password)
    $eIp   = [uri]::EscapeDataString($Ip)
    $eMac  = [uri]::EscapeDataString($Mac)
    $v4    = "wlanuserip=$eIp&wlanacname=&wlanacip=$AcIp"

    switch ($Endpoint) {
        'portal' {
            return "$PortalBase/eportal/?c=Portal&a=login&callback=dr1003&login_method=1" +
                   "&user_account=$eAcct&user_password=$ePwd" +
                   "&wlan_user_ip=$eIp&wlan_user_ipv6=&wlan_user_mac=$eMac" +
                   "&wlan_ac_ip=$AcIp&wlan_ac_name=&jsVersion=$JsVersion&t=$ts"
        }
        'drcom' {
            $hostOnly = ($PortalBase -replace ':801$', '')
            return "$hostOnly/drcom/login?callback=dr1003" +
                   "&DDDDD=$eAcct&upass=$ePwd&0MKKey=123456&R1=&R3=&R6=0&para=00&v6ip=" +
                   "&$v4&t=$ts"
        }
        'acsetting' {
            return "$PortalBase/eportal/?c=ACSetting&a=Login&callback=dr1003" +
                   "&DDDDD=$eAcct&upass=$ePwd&0MKKey=123456&R1=&R3=&R6=0&para=00&v6ip=" +
                   "&$v4&t=$ts"
        }
        default { throw "未知端点: $Endpoint" }
    }
}

function Build-LogoutUrl {
    param([int]$Isp, [string]$Account, [string]$Ip, [string]$PortalBase, [string]$AcIp)
    $eAcct = [uri]::EscapeDataString(",$Isp,$Account")
    return "$PortalBase/eportal/?c=Portal&a=logout&callback=dr1003" +
           "&user_account=$eAcct&wlan_user_ip=$Ip&wlan_ac_ip=$AcIp"
}

function Test-LoginSuccess {
    param($Json, [string]$Body)

    if ($Json -and ($Json.PSObject.Properties.Name -contains 'result')) {
        $r = "$($Json.result)"
        return ($r -eq '1' -or $r -eq 'ok' -or $r -eq 'True')
    }
    # 回退：老式 HTML 结果页
    if ($Body -match 'Dr\.COMWebLoginID_3') { return $true }
    return $false
}

function Get-JsonMessage {
    param($Json, [string]$Body)
    if ($Json -and ($Json.PSObject.Properties.Name -contains 'msg')) { return "$($Json.msg)" }
    if ($Body -match 'Dr\.COMWebLoginID_2') { return '(旧版HTML: 认证失败)' }
    $snip = $Body
    if ($snip.Length -gt 120) { $snip = $snip.Substring(0, 120) }
    return $snip
}

# ─────────────────────────────────────────────────────────── 核心动作

function Resolve-Mac {
    param($Cfg, $Net)
    if ($Cfg.mac -and $Cfg.mac -ne 'adapter') { return $Cfg.mac }
    return $Net.Mac
}

function Invoke-Login {
    param([switch]$WaitForNetwork)

    $cfg = Get-Config
    if (-not $cfg)            { Write-Log '尚未配置（缺少 config.json），跳过'; return $false }
    if (-not $cfg.account)    { Write-Log '尚未配置账号，跳过'; return $false }
    if (-not (Test-Path $CredPath)) { Write-Log '尚未保存密码（缺少 credential.dpapi），跳过'; return $false }

    # ── 等网络就绪
    $net  = $null
    $deadline = (Get-Date).AddSeconds(120)
    while ($true) {
        $net = Get-CampusNetInfo -AdapterName $cfg.adapter
        if ($net -and $net.Status -eq 'Up' -and $net.Ip) { break }
        if (-not $WaitForNetwork -or (Get-Date) -gt $deadline) {
            if ($net -and $net.Status -eq 'Up') {
                Write-Log "网卡 [$($net.Name)] 已连接但没拿到 IP，稍后重试"
            } elseif ($script:Silent) {
                # 没插网线 / 不在校园网 —— 静默退出，不写日志
            } else {
                Write-Log '网卡未就绪（没插网线？）'
            }
            return $false
        }
        Start-Sleep -Seconds 5
    }

    # ── 已在线？（watchdog 模式下静默退出，不刷日志）
    if (Test-Online) {
        if ($Force) { Write-Log "已在线（$($net.Ip) @ $($net.Name)），无需认证" }
        return $true
    }

    $pwd = Get-PlainPassword
    if (-not $pwd) { Write-Log '密码解密失败，请重新运行 setup.ps1'; return $false }

    $mac         = Resolve-Mac -Cfg $cfg -Net $net
    $portalBase  = "http://$($cfg.portalIp):$($cfg.portalPort)"
    $isp         = [int]$cfg.isp

    Write-Log "探测到未认证，开始登录（IP=$($net.Ip) MAC=$mac 端点=$($cfg.endpoint) 运营商=$isp）"

    $url = Build-LoginUrl -Endpoint $cfg.endpoint -Isp $isp -Account $cfg.account `
                          -Password $pwd -Ip $net.Ip -Mac $mac `
                          -PortalBase $portalBase -AcIp $cfg.acIp -JsVersion $cfg.jsVersion

    $r    = Invoke-Http -Url $url -TimeoutSec 8 -NoRedirect
    $json = ConvertFrom-Jsonp -Text $r.Body
    $pwd  = $null

    if (-not $r.Ok) {
        # 门户根本没响应（多半是不在校园网内），静默失败
        Write-Log "登录请求失败：$($r.Error)"
        return $false
    }

    if (Test-LoginSuccess -Json $json -Body $r.Body) {
        # 以真实联网能力为准再确认一次
        if (Test-Online -TimeoutSec 6) {
            Write-Log "✓ 认证成功（$($net.Ip) @ $($net.Name)）"
            return $true
        }
        Write-Log "门户返回成功，但仍无法访问外网（msg=$((Get-JsonMessage -Json $json -Body $r.Body))）"
        return $false
    }

    Write-Log "✗ 认证失败：$((Get-JsonMessage -Json $json -Body $r.Body))"
    return $false
}

function Invoke-Logout {
    $cfg = Get-Config
    if (-not $cfg) { Write-Log '尚未配置'; return $false }

    $net = Get-CampusNetInfo -AdapterName $cfg.adapter
    $ip  = '0.0.0.0'
    if ($net -and $net.Ip) { $ip = $net.Ip }

    $portalBase = "http://$($cfg.portalIp):$($cfg.portalPort)"
    $url = Build-LogoutUrl -Isp ([int]$cfg.isp) -Account $cfg.account -Ip $ip `
                           -PortalBase $portalBase -AcIp $cfg.acIp

    $r    = Invoke-Http -Url $url -TimeoutSec 8 -NoRedirect
    $json = ConvertFrom-Jsonp -Text $r.Body

    Write-Log "注销请求已发送（IP=$ip）"
    if ($r.Ok) { Write-Log "  响应: $((Get-JsonMessage -Json $json -Body $r.Body))" }
    return $true
}

function Invoke-Probe {
    <#
        逐个尝试 [端点 x MAC x 运营商] 组合，命中即停，并把结果写回 config.json。
        运营商取值来自门户 carrier 配置：0=校园用户 1=电信 2=联通 3=其他
        MAC 优先用 000000000000 —— 这是浏览器实际发出的值（门户页里 ss4="000000000000"）。
    #>
    param([int]$MaxAttempts = 24)

    $cfg = Get-Config
    if (-not $cfg)         { Write-Log '尚未配置'; return $false }
    if (-not $cfg.account) { Write-Log '尚未配置账号'; return $false }

    $net = Get-CampusNetInfo -AdapterName $cfg.adapter
    if (-not $net -or -not $net.Ip) { Write-Log '网卡没拿到 IP，无法探测'; return $false }

    $pwd = Get-PlainPassword
    if (-not $pwd) { Write-Log '密码解密失败'; return $false }

    if (Test-Online) {
        Write-Log '当前已在线，探测需要先注销。'
        return $false
    }

    $portalBase = "http://$($cfg.portalIp):$($cfg.portalPort)"
    Write-Log "开始探测：IP=$($net.Ip)  账号=$($cfg.account)  真实MAC=$($net.Mac)"
    Write-Log ''

    # 尝试顺序是固定的、可预测的：
    #   第一轮 3 个端点 x 4 个运营商，MAC 用 000000000000
    #         —— 这是完全复刻浏览器的行为（门户页里 ss4="000000000000"）
    #   第二轮 拿真实网卡 MAC 兜底，只试最可能的那个端点
    $plan = @()
    foreach ($endpoint in @('portal', 'drcom', 'acsetting')) {
        foreach ($isp in @(0, 1, 2, 3)) {
            $plan += [pscustomobject]@{ Endpoint = $endpoint; Isp = $isp; Mac = '000000000000' }
        }
    }
    foreach ($isp in @(0, 1)) {
        $plan += [pscustomobject]@{ Endpoint = 'portal'; Isp = $isp; Mac = $net.Mac }
    }

    $attempts = 0
    $found    = $null

    foreach ($step in $plan) {
        if ($attempts -ge $MaxAttempts) { break }

        $attempts++
        $tag = "[$attempts/$($plan.Count)] $($script:EndpointNames[$step.Endpoint])  " +
               "ISP=$($step.Isp)  MAC=$($step.Mac)"
        Write-Host -NoNewline "$tag  -> "

        $url = Build-LoginUrl -Endpoint $step.Endpoint -Isp $step.Isp -Account $cfg.account `
                              -Password $pwd -Ip $net.Ip -Mac $step.Mac `
                              -PortalBase $portalBase -AcIp $cfg.acIp -JsVersion $cfg.jsVersion
        $r    = Invoke-Http -Url $url -TimeoutSec 8 -NoRedirect
        $json = ConvertFrom-Jsonp -Text $r.Body

        if (-not $r.Ok) {
            Write-Host "请求失败: $($r.Error)"
            continue
        }
        if (Test-LoginSuccess -Json $json -Body $r.Body) {
            Write-Host '成功 ✓'
            $found = $step
            break
        }
        Write-Host "失败: $((Get-JsonMessage -Json $json -Body $r.Body))"
    }

    $pwd = $null

    if (-not $found) {
        Write-Log ''
        Write-Log "✗ 试了 $attempts 种组合都没成功。请把上面的输出发给我。"
        return $false
    }

    $cfg.endpoint = $found.Endpoint
    $cfg.isp      = $found.Isp
    $cfg.mac      = $found.Mac
    Save-Config -Config $cfg

    Write-Log ''
    Write-Log "✓ 命中组合：端点=$($found.Endpoint)  运营商=$($found.Isp)  MAC=$($found.Mac)"
    Write-Log '  已写入 config.json'
    return $true
}

function Show-Status {
    $cfg = Get-Config
    $adapterName = $null
    if ($cfg) { $adapterName = $cfg.adapter }

    $net = Get-CampusNetInfo -AdapterName $adapterName

    Write-Host ''
    Write-Host '── 校园网连接状态 ─────────────────────────' -ForegroundColor Cyan
    if (-not $net) {
        Write-Host '  网卡        : 未找到'
    } else {
        Write-Host "  网卡        : $($net.Name)  [$($net.Status)]"
        Write-Host "  IPv4        : $(if ($net.Ip) { $net.Ip } else { '(未获取到)' })"
        Write-Host "  MAC         : $($net.Mac)"
    }

    if ($cfg) {
        Write-Host "  账号        : $($cfg.account)"
        Write-Host "  端点        : $($cfg.endpoint)  ($($script:EndpointNames[$cfg.endpoint]))"
        Write-Host "  运营商      : $($cfg.isp)"
        Write-Host "  MAC 参数    : $($cfg.mac)"
        if (Test-Path $CredPath) {
            Write-Host '  密码        : 已保存 (credential.dpapi)'
        } else {
            Write-Host '  密码        : 未保存 —— 需要运行 setup.ps1' -ForegroundColor Yellow
        }
    } else {
        Write-Host '  配置        : 未初始化 —— 需要运行 setup.ps1' -ForegroundColor Yellow
    }

    $online = Test-Online
    if ($online) {
        Write-Host '  认证状态    : 已在线 ✓' -ForegroundColor Green
    } else {
        Write-Host '  认证状态    : 未认证（或不在校园网内）' -ForegroundColor Yellow
    }

    # 自启动 / 看门狗
    $startup = [Environment]::GetFolderPath('Startup')
    $lnk     = Join-Path $startup 'CampusNet-Watchdog.vbs'
    if (Test-Path $lnk) {
        Write-Host '  开机自启    : 已安装 ✓' -ForegroundColor Green
    } else {
        Write-Host '  开机自启    : 未安装 —— 需要运行 install.ps1' -ForegroundColor Yellow
    }
    if (Test-WatchdogRunning) {
        Write-Host '  后台看门狗  : 运行中 ✓' -ForegroundColor Green
    } else {
        Write-Host '  后台看门狗  : 未运行' -ForegroundColor Yellow
    }

    Write-Host '───────────────────────────────────────────' -ForegroundColor Cyan
    Write-Host ''
}

# ─────────────────────────────────────────────────────────── 入口

if ($Status)   { Show-Status;                    exit 0 }
if ($Logout)   { if (Invoke-Logout) { exit 0 } else { exit 1 } }
if ($Probe)    { if (Invoke-Probe)  { exit 0 } else { exit 1 } }

# -Login / -Watchdog / 无参数
# 手动跑（-Login）值得等一下网卡；看门狗是常态轮询，
# 只有它开机后的第一轮才值得等（由 campus-net-watch.ps1 传 -WaitForNetwork）
$wait = $true
if ($Watchdog) { $wait = [bool]$WaitForNetwork }

if (Invoke-Login -WaitForNetwork:$wait) { exit 0 } else { exit 1 }
