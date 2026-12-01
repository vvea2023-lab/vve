<#
  WiFi 与网络环境诊断脚本（Windows 10 / 11，PowerShell 5.1 或 7）

  - 只读：不修改任何系统设置，不安装任何东西，不需要管理员权限
  - 不上传数据：报告只保存在你本机桌面（测速会从公共 CDN 下载数据，但不发送任何个人信息）
  - 报告里的 MAC / BSSID 自动打码，只保留前 3 段厂商前缀

  运行方式（任选其一）：
    1) 双击同目录下的 run_windows.cmd
    2) powershell -NoProfile -ExecutionPolicy Bypass -File .\wifi_diag.ps1
    3) 加 -Quick 参数跳过测速（约省 30 秒）
#>
param([switch]$Quick)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$script:Report = New-Object System.Text.StringBuilder
$script:Advice = New-Object System.Collections.Generic.List[object]
$script:IsWin  = ($env:OS -eq 'Windows_NT')

# ============================================================
# 通用工具
# ============================================================
function Protect-Text([string]$s) {
    if ($null -eq $s) { return '' }
    # MAC / BSSID：保留厂商前缀，隐藏后 3 段
    $s = [regex]::Replace($s, '\b([0-9A-Fa-f]{2})[:-]([0-9A-Fa-f]{2})[:-]([0-9A-Fa-f]{2})[:-][0-9A-Fa-f]{2}[:-][0-9A-Fa-f]{2}[:-][0-9A-Fa-f]{2}\b', '$1:$2:$3:xx:xx:xx')
    # 接口 GUID
    $s = [regex]::Replace($s, '\{?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}?', '{guid-hidden}')
    return $s
}

function Out-Line([string]$s = '') {
    $s = Protect-Text $s
    [void]$script:Report.AppendLine($s)
    Write-Host $s
}

function Out-Section([string]$title) {
    Out-Line ''
    Out-Line ('=' * 64)
    Out-Line ('  ' + $title)
    Out-Line ('=' * 64)
}

function Write-Progress2([string]$s) { Write-Host ('  ... ' + $s) -ForegroundColor DarkGray }

# 优先级：1 = 高（明显影响体验或安全），2 = 中，3 = 低/可选
function Add-Advice([int]$Priority, [string]$Area, [string]$Text) {
    $script:Advice.Add([pscustomobject]@{ P = $Priority; Area = $Area; Text = $Text })
}

function Get-Median($values) {
    $a = @($values | Where-Object { $null -ne $_ } | Sort-Object)
    if ($a.Count -eq 0) { return $null }
    $n = $a.Count
    if ($n % 2 -eq 1) { return [double]$a[[int](($n - 1) / 2)] }
    return ([double]$a[$n / 2 - 1] + [double]$a[$n / 2]) / 2
}

function Fmt($v, [string]$unit = '', [int]$dec = 1) {
    if ($null -eq $v -or "$v" -eq '') { return '—' }
    return ("{0:N$dec}" -f [double]$v) + $unit
}

# 把 netsh 的 「键 : 值」 输出转成有序字典（同名键只保留第一个）
function ConvertFrom-NetshKV([string[]]$Lines) {
    $h = [ordered]@{}
    foreach ($l in $Lines) {
        if ($l -match '^\s*([^:：]+?)\s*[:：]\s?(.*)$') {
            $k = $Matches[1].Trim()
            if (-not $h.Contains($k)) { $h[$k] = $Matches[2].Trim() }
        }
    }
    return $h
}

# 按多个候选键名（中英文/繁体）取值
function Get-KV($Dict, [string[]]$Patterns) {
    foreach ($p in $Patterns) {
        foreach ($k in $Dict.Keys) {
            if ($k -match $p) { return $Dict[$k] }
        }
    }
    return $null
}

function Get-FirstNumber([string]$s) {
    if ($s -and $s -match '(-?\d+(\.\d+)?)') { return [double]$Matches[1] }
    return $null
}

function Resolve-Band([string]$Band, $Channel) {
    if ($Band -match '2\.4') { return '2.4GHz' }
    if ($Band -match '^\s*5') { return '5GHz' }
    if ($Band -match '^\s*6') { return '6GHz' }
    if ($Channel -and [int]$Channel -le 14) { return '2.4GHz' }
    if ($Channel) { return '5GHz' }
    return '?'
}

# 5GHz 信道按 80MHz 分组（同组内互相干扰）
$script:Blocks5 = @(
    @{ Name = '36-48（非DFS）';    Ch = @(36, 40, 44, 48);      NonDfs = $true  },
    @{ Name = '52-64（DFS）';      Ch = @(52, 56, 60, 64);      NonDfs = $false },
    @{ Name = '100-112（DFS）';    Ch = @(100, 104, 108, 112);  NonDfs = $false },
    @{ Name = '116-128（DFS）';    Ch = @(116, 120, 124, 128);  NonDfs = $false },
    @{ Name = '132-144（DFS）';    Ch = @(132, 136, 140, 144);  NonDfs = $false },
    @{ Name = '149-161（非DFS）';  Ch = @(149, 153, 157, 161);  NonDfs = $true  },
    @{ Name = '165';               Ch = @(165);                 NonDfs = $true  }
)
function Get-Block5Index([int]$Channel) {
    for ($i = 0; $i -lt $script:Blocks5.Count; $i++) {
        if ($script:Blocks5[$i].Ch -contains $Channel) { return $i }
    }
    return -1
}

# ============================================================
# 采集：WiFi 接口
# ============================================================
function Get-WlanInterfaceInfo {
    $raw = @()
    if (Get-Command netsh -ErrorAction SilentlyContinue) {
        $raw = @(netsh wlan show interfaces 2>&1 | ForEach-Object { "$_" })
    }
    $blocks = New-Object System.Collections.Generic.List[object]
    $cur = New-Object System.Collections.Generic.List[string]
    foreach ($l in $raw) {
        if ($l -match '^\s*(Name|名称|名稱)\s*[:：]' -and $cur.Count -gt 0) {
            $blocks.Add($cur.ToArray()); $cur.Clear()
        }
        $cur.Add($l)
    }
    if ($cur.Count -gt 0) { $blocks.Add($cur.ToArray()) }

    foreach ($b in $blocks) {
        $kv = ConvertFrom-NetshKV $b
        $sig = Get-KV $kv @('^(Signal|信号|訊號)$')
        if (-not $sig) {
            # 兜底：任何以 % 结尾的值
            foreach ($k in $kv.Keys) { if ($kv[$k] -match '^\d+\s*%$') { $sig = $kv[$k]; break } }
        }
        if (-not $sig) { continue }   # 未连接的接口没有信号行
        $chan = Get-FirstNumber (Get-KV $kv @('^(Channel|信道|通道)$'))
        $info = [ordered]@{
            Name        = Get-KV $kv @('^(Name|名称|名稱)$')
            Description = Get-KV $kv @('^(Description|描述)$')
            SSID        = Get-KV $kv @('^SSID$')
            BSSID       = Get-KV $kv @('^(AP\s*)?BSSID$')
            Radio       = Get-KV $kv @('^(Radio type|无线电类型|無線電類型)$')
            Auth        = Get-KV $kv @('^(Authentication|身份验证|驗證)$')
            Cipher      = Get-KV $kv @('^(Cipher|密码|加密)$')
            Channel     = $chan
            BandRaw     = Get-KV $kv @('^(Band|频带|波段|頻帶|頻段)$')
            RxRate      = Get-FirstNumber (Get-KV $kv @('^(Receive rate|接收速率)'))
            TxRate      = Get-FirstNumber (Get-KV $kv @('^(Transmit rate|传输速率|发送速率|傳輸速率)'))
            Signal      = Get-FirstNumber $sig
            Rssi        = Get-FirstNumber (Get-KV $kv @('^Rssi$'))
        }
        $info.Band = Resolve-Band $info.BandRaw $info.Channel
        if ($null -eq $info.Rssi -and $null -ne $info.Signal) {
            # Windows 的信号百分比 ≈ 2 × (RSSI + 100)
            $info.RssiEstimated = $true
            $info.Rssi = [math]::Round($info.Signal / 2 - 100)
        }
        return @{ Raw = $raw; Info = $info }
    }
    return @{ Raw = $raw; Info = $null }
}

function Get-WlanDriverInfo {
    $raw = @()
    if (Get-Command netsh -ErrorAction SilentlyContinue) {
        $raw = @(netsh wlan show drivers 2>&1 | ForEach-Object { "$_" })
    }
    $kv = ConvertFrom-NetshKV $raw
    return @{
        Raw     = $raw
        Radios  = Get-KV $kv @('^(Radio types supported|支持的无线电类型|支援的無線電類型)')
        Driver  = Get-KV $kv @('^(Driver|驱动程序|驅動程式)$')
        Version = Get-KV $kv @('^(Version|版本)$')
        Date    = Get-KV $kv @('^(Date|日期)$')
    }
}

# ============================================================
# 采集：附近网络（信道拥挤度）
# ============================================================
function Get-NearbyBss {
    $raw = @()
    if (Get-Command netsh -ErrorAction SilentlyContinue) {
        $raw = @(netsh wlan show networks mode=bssid 2>&1 | ForEach-Object { "$_" })
    }
    $list = New-Object System.Collections.Generic.List[object]
    $ssid = ''
    $cur = $null
    foreach ($l in $raw) {
        if ($l -match '^SSID\s+\d+\s*[:：]\s*(.*)$') { $ssid = $Matches[1].Trim(); $cur = $null; continue }
        if ($l -match '^\s*BSSID\s+\d+\s*[:：]\s*(\S+)') {
            $cur = [pscustomobject]@{ SSID = $ssid; BSSID = $Matches[1]; Signal = $null; Channel = $null; Band = '' }
            $list.Add($cur)
            continue
        }
        if ($null -eq $cur) { continue }
        if ($l -match '^\s*(Signal|信号|訊號)\s*[:：]\s*(\d+)\s*%') { $cur.Signal = [int]$Matches[2] }
        elseif ($l -match '^\s*(Channel|信道|通道)\s*[:：]\s*(\d+)') { $cur.Channel = [int]$Matches[2] }
        elseif ($l -match '^\s*(Band|频带|波段|頻帶|頻段)\s*[:：]\s*(.+)$') { $cur.Band = $Matches[2].Trim() }
    }
    foreach ($b in $list) { $b.Band = Resolve-Band $b.Band $b.Channel }
    $needLocation = ($list.Count -eq 0) -and (($raw -join ' ') -match 'location|位置|定位')
    return @{ Raw = $raw; List = $list; NeedLocation = $needLocation }
}

# ============================================================
# 采集：延迟 / 丢包 / 抖动（.NET Ping，不依赖系统语言）
# ============================================================
function Measure-Ping([string]$Target, [int]$Count = 10, [int]$TimeoutMs = 1000, [int]$GapMs = 100) {
    $p = New-Object System.Net.NetworkInformation.Ping
    $times = New-Object System.Collections.Generic.List[double]
    $lost = 0
    for ($i = 0; $i -lt $Count; $i++) {
        try {
            $r = $p.Send($Target, $TimeoutMs)
            if ($r.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { $times.Add([double]$r.RoundtripTime) } else { $lost++ }
        } catch { $lost++ }
        if ($GapMs -gt 0) { Start-Sleep -Milliseconds $GapMs }
    }
    $p.Dispose()
    $res = [ordered]@{ Target = $Target; Sent = $Count; Recv = $times.Count; LossPct = [math]::Round(100.0 * $lost / $Count, 1); Min = $null; Avg = $null; Max = $null; Jitter = $null }
    if ($times.Count -gt 0) {
        $m = $times | Measure-Object -Minimum -Maximum -Average
        $res.Min = $m.Minimum; $res.Avg = [math]::Round($m.Average, 1); $res.Max = $m.Maximum
        if ($times.Count -gt 1) {
            $d = 0.0
            for ($i = 1; $i -lt $times.Count; $i++) { $d += [math]::Abs($times[$i] - $times[$i - 1]) }
            $res.Jitter = [math]::Round($d / ($times.Count - 1), 1)
        }
    }
    return [pscustomobject]$res
}

# ============================================================
# 采集：DNS 速度 / 劫持
# ============================================================
function Measure-Dns([string]$Server, [string[]]$Names, [int]$Rounds = 2) {
    if (-not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue)) { return $null }
    $times = New-Object System.Collections.Generic.List[double]
    $fail = 0; $total = 0
    foreach ($n in $Names) {   # 预热（让服务器缓存这些常用域名，模拟日常使用）
        try { $null = Resolve-DnsName -Name $n -Server $Server -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop } catch {}
    }
    for ($r = 0; $r -lt $Rounds; $r++) {
        foreach ($n in $Names) {
            $total++
            $sw = [Diagnostics.Stopwatch]::StartNew()
            try {
                $null = Resolve-DnsName -Name $n -Server $Server -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop
                $sw.Stop(); $times.Add($sw.Elapsed.TotalMilliseconds)
            } catch { $sw.Stop(); $fail++ }
        }
    }
    return [pscustomobject]@{ Server = $Server; Median = (Get-Median $times); Fail = $fail; Total = $total }
}

function Test-NxHijack {
    if (-not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue)) { return $null }
    $name = 'nx' + ([guid]::NewGuid().ToString('N').Substring(0, 14)) + '.com'
    $ips = @()
    try {
        $r = Resolve-DnsName -Name $name -Type A -DnsOnly -QuickTimeout -ErrorAction Stop
        $ips = @($r | Where-Object { $_.Type -eq 'A' } | ForEach-Object { $_.IPAddress })
    } catch {}
    $fake = @($ips | Where-Object { $_ -match '^198\.(18|19)\.' }).Count -gt 0
    return [pscustomobject]@{ Name = $name; IPs = $ips; Hijacked = ($ips.Count -gt 0 -and -not $fake); FakeIp = $fake }
}

# ============================================================
# 采集：路径 MTU（禁止分片 ping，二分查找）
# ============================================================
function Find-PathMtu([string]$Target) {
    $p = New-Object System.Net.NetworkInformation.Ping
    $opt = New-Object System.Net.NetworkInformation.PingOptions(64, $true)
    $test = {
        param($size)
        try {
            $buf = New-Object byte[] $size
            $r = $p.Send($Target, 1500, $buf, $opt)
            return ($r.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
        } catch { return $false }
    }
    if (-not (& $test 64)) { $p.Dispose(); return $null }   # 目标不回应 ping，无法测
    $lo = 1000; $hi = 1472; $best = $null
    while ($lo -le $hi) {
        $mid = [int][math]::Floor(($lo + $hi) / 2)
        if (& $test $mid) { $best = $mid; $lo = $mid + 1 } else { $hi = $mid - 1 }
    }
    $p.Dispose()
    if ($null -eq $best) { return $null }
    return $best + 28   # + IP 头 20 + ICMP 头 8
}

# ============================================================
# 采集：上游路径（前几跳），判断是否接在公司内网/光猫下（多重 NAT）
# ============================================================
function Test-PrivateIp([string]$Ip) {
    if (-not $Ip) { return $false }
    # 10/8、172.16/12、192.168/16、100.64/10（运营商级 NAT）
    return ($Ip -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)')
}

function Get-FirstHops([string]$Target = '223.5.5.5', [int]$MaxHops = 6) {
    $p = New-Object System.Net.NetworkInformation.Ping
    $buf = New-Object byte[] 32
    $hops = New-Object System.Collections.Generic.List[object]
    for ($ttl = 1; $ttl -le $MaxHops; $ttl++) {
        $opt = New-Object System.Net.NetworkInformation.PingOptions($ttl, $true)
        $addr = $null; $status = 'Timeout'
        try {
            $r = $p.Send($Target, 1000, $buf, $opt)
            $status = "$($r.Status)"
            if ($r.Address -and $r.Address.ToString() -ne '0.0.0.0') { $addr = $r.Address.ToString() }
        } catch {}
        $hops.Add([pscustomobject]@{ Ttl = $ttl; Address = $addr; Status = $status; Private = (Test-PrivateIp $addr) })
        if ($status -eq 'Success') { break }
    }
    $p.Dispose()
    return $hops.ToArray()
}

# ============================================================
# 采集：多线程下载测速 + 负载下延迟（Bufferbloat）
# ============================================================
$script:DownloadWorker = {
    param([string]$Url, [int]$Seconds)
    try { Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue } catch {}
    $total = [long]0
    $err = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds($Seconds + 10)
    try {
        $buf = New-Object byte[] 131072
        while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
            $resp = $client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) { $err = 'HTTP ' + [int]$resp.StatusCode; $resp.Dispose(); break }
            $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
                $t = $stream.ReadAsync($buf, 0, $buf.Length)
                if (-not $t.Wait(5000)) { $err = 'read stalled'; break }
                $n = $t.Result
                if ($n -le 0) { break }
                $total += $n
            }
            $stream.Dispose(); $resp.Dispose()
            if ($err) { break }
        }
    } catch {
        $err = $_.Exception.GetBaseException().Message
    } finally {
        $client.Dispose()
    }
    $sw.Stop()
    return @{ Bytes = $total; Ms = $sw.Elapsed.TotalMilliseconds; Err = $err }
}

function Test-UrlReachable([string]$Url) {
    try {
        Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
        $c = New-Object System.Net.Http.HttpClient
        $c.Timeout = [TimeSpan]::FromSeconds(6)
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
        $req.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue -ArgumentList ([long]0), ([long]1023)
        $resp = $c.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $ok = $resp.IsSuccessStatusCode
        $resp.Dispose(); $c.Dispose()
        return $ok
    } catch { return $false }
}

function Test-Download([string[]]$Urls, [int]$Seconds = 10, [int]$Threads = 4, [string]$PingTarget) {
    $url = $null
    foreach ($u in $Urls) { if (Test-UrlReachable $u) { $url = $u; break } }
    if (-not $url) { return [pscustomobject]@{ Url = $null; Mbps = $null; Err = '所有测速地址均不可达'; Loaded = $null } }

    $pool = [runspacefactory]::CreateRunspacePool(1, $Threads)
    $pool.Open()
    $jobs = @()
    for ($i = 0; $i -lt $Threads; $i++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($script:DownloadWorker.ToString()).AddArgument($url).AddArgument($Seconds)
        $jobs += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    }
    $loaded = $null
    if ($PingTarget) {
        Start-Sleep -Milliseconds 1500          # 等下载跑满
        $loaded = Measure-Ping $PingTarget 15 1000 200
    }
    $bytes = [long]0; $maxMs = 0.0; $errs = @()
    foreach ($j in $jobs) {
        try {
            $out = $j.PS.EndInvoke($j.Handle)
            foreach ($o in $out) {
                if ($o -and $null -ne $o.Bytes) {
                    $bytes += [long]$o.Bytes
                    if ($o.Ms -gt $maxMs) { $maxMs = [double]$o.Ms }
                    if ($o.Err) { $errs += $o.Err }
                }
            }
        } catch { $errs += $_.Exception.Message }
        $j.PS.Dispose()
    }
    $pool.Close(); $pool.Dispose()
    $mbps = $null
    if ($maxMs -gt 0 -and $bytes -gt 0) { $mbps = [math]::Round($bytes * 8 / ($maxMs / 1000) / 1e6, 1) }
    return [pscustomobject]@{ Url = $url; Mbps = $mbps; MB = [math]::Round($bytes / 1MB, 1); Err = (($errs | Select-Object -Unique) -join '; '); Loaded = $loaded }
}

# ============================================================
# 主流程
# ============================================================
function Invoke-Main {
    $start = Get-Date
    Write-Host ''
    Write-Host '正在检测 WiFi 与网络环境，约需 1～2 分钟，请勿关闭窗口……' -ForegroundColor Cyan
    Write-Host ''

    # ---------- 采集 ----------
    Write-Progress2 '读取 WiFi 连接信息'
    $wl  = Get-WlanInterfaceInfo
    $drv = Get-WlanDriverInfo
    $w   = $wl.Info

    Write-Progress2 '扫描附近 WiFi（信道拥挤度）'
    $nb = Get-NearbyBss

    Write-Progress2 '读取 IP / 网关 / DNS 配置'
    $cfg = $null; $gw = $null; $sysDns = @(); $ifIndex = $null; $ifAlias = $null; $localMtu = $null; $link = $null
    $otherDefaultRoutes = @()
    if (Get-Command Get-NetIPConfiguration -ErrorAction SilentlyContinue) {
        $all = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' })
        if ($w -and $w.Name) { $cfg = $all | Where-Object { $_.InterfaceAlias -eq $w.Name } | Select-Object -First 1 }
        if (-not $cfg) { $cfg = $all | Select-Object -First 1 }
        if ($cfg) {
            $ifIndex = $cfg.InterfaceIndex; $ifAlias = $cfg.InterfaceAlias
            $gw = @($cfg.IPv4DefaultGateway | ForEach-Object { $_.NextHop })[0]
            $otherDefaultRoutes = @($all | Where-Object { $_.InterfaceIndex -ne $ifIndex } | ForEach-Object { $_.InterfaceAlias })
            try { $sysDns = @((Get-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses) } catch {}
            try { $localMtu = (Get-NetIPInterface -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction Stop).NlMtu } catch {}
            try {
                $na = Get-NetAdapter -InterfaceIndex $ifIndex -ErrorAction Stop
                $link = [pscustomobject]@{ Desc = $na.InterfaceDescription; Speed = "$($na.LinkSpeed)"; Bps = [double]$na.ReceiveLinkSpeed; Media = "$($na.PhysicalMediaType)"; FullDuplex = $na.FullDuplex }
            } catch {}
        }
    }
    $isWired = $false
    if ($link -and $link.Media -match '802\.3') { $isWired = $true }
    elseif ($link -and -not $w -and $link.Desc -notmatch 'Wi-?Fi|Wireless|WLAN|802\.11|无线') { $isWired = $true }

    Write-Progress2 '探测上游路径（是否接在公司内网 / 光猫之下）'
    $hops = @(Get-FirstHops '223.5.5.5' 6)
    $upHops = @()
    foreach ($h in ($hops | Where-Object { $_.Ttl -ge 2 })) {
        if ($h.Private) { $upHops += $h } elseif ($h.Address) { break }
    }
    $upPing = $null
    if ($upHops.Count -gt 0) { $upPing = Measure-Ping $upHops[0].Address 20 1000 100 }

    Write-Progress2 '读取防火墙 / 网络类型 / 代理 / VPN / IPv6 设置'
    $profiles = @(); $fw = @(); $proxy = $null; $vpn = @(); $v6Global = $false; $v6Temp = $null; $doh = @()
    try { $profiles = @(Get-NetConnectionProfile -ErrorAction Stop) } catch {}
    try { $fw = @(Get-NetFirewallProfile -ErrorAction Stop) } catch {}
    try { $proxy = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop } catch {}
    try {
        $vpn = @(Get-NetAdapter -ErrorAction Stop | Where-Object {
            $_.InterfaceDescription -match 'TAP|TUN|Wintun|WireGuard|VPN|OpenVPN|Tailscale|ZeroTier|Clash|Mihomo|sing-box|Cisco AnyConnect|Fortinet|Sangfor|深信服' -or
            $_.Name -match 'TAP|TUN|WireGuard|VPN|Tailscale|ZeroTier|Clash|Mihomo|sing-box'
        })
    } catch {}
    if ($ifIndex) {
        try {
            $v6 = @(Get-NetIPAddress -AddressFamily IPv6 -InterfaceIndex $ifIndex -ErrorAction Stop |
                Where-Object { $_.IPAddress -notmatch '^(fe80|fc|fd)' -and $_.IPAddress -ne '::1' })
            $v6Global = $v6.Count -gt 0
        } catch {}
    }
    try { $v6Temp = "$((Get-NetIPv6Protocol -ErrorAction Stop).UseTemporaryAddresses)" } catch {}
    try { $doh = @(Get-DnsClientDohServerAddress -ErrorAction Stop) } catch {}

    Write-Progress2 '测试延迟 / 丢包 / 抖动（网关 + 国内外公共节点）'
    $pings = New-Object System.Collections.Generic.List[object]
    $gwPing = $null
    if ($gw) { $gwPing = Measure-Ping $gw 30 1000 100; $pings.Add([pscustomobject]@{ Label = '网关(你的路由器)'; R = $gwPing }) }
    if ($upPing) { $pings.Add([pscustomobject]@{ Label = ('上游 ' + $upHops[0].Address); R = $upPing }) }
    $targets = [ordered]@{
        '阿里 223.5.5.5'        = '223.5.5.5'
        '腾讯 119.29.29.29'     = '119.29.29.29'
        '114 114.114.114.114'   = '114.114.114.114'
        'Cloudflare 1.1.1.1'    = '1.1.1.1'
        'Google 8.8.8.8'        = '8.8.8.8'
    }
    foreach ($k in $targets.Keys) { $pings.Add([pscustomobject]@{ Label = $k; R = (Measure-Ping $targets[$k] 10 1000 100) }) }
    $cnPing = ($pings | Where-Object { $_.Label -like '阿里*' } | Select-Object -First 1).R

    $v6Ping = $null
    if ($v6Global) { Write-Progress2 '测试 IPv6 连通性'; $v6Ping = Measure-Ping '2400:3200::1' 5 1500 100 }

    Write-Progress2 '测试 DNS 解析速度（各服务器约 10 次查询）'
    $domains = @('www.baidu.com', 'www.qq.com', 'www.taobao.com', 'www.bilibili.com', 'github.com')
    $dnsList = New-Object System.Collections.Generic.List[object]
    $dnsServers = [ordered]@{}
    foreach ($s in $sysDns) { $dnsServers["当前系统 DNS ($s)"] = $s }
    $dnsServers['阿里 AliDNS 223.5.5.5']   = '223.5.5.5'
    $dnsServers['腾讯 DNSPod 119.29.29.29'] = '119.29.29.29'
    $dnsServers['114DNS 114.114.114.114']  = '114.114.114.114'
    $dnsServers['Cloudflare 1.1.1.1']      = '1.1.1.1'
    $dnsServers['Google 8.8.8.8']          = '8.8.8.8'
    $dnsServers['Quad9 9.9.9.9']           = '9.9.9.9'
    foreach ($k in $dnsServers.Keys) {
        $r = Measure-Dns $dnsServers[$k] $domains 2
        if ($r) { $dnsList.Add([pscustomobject]@{ Label = $k; R = $r; IsSystem = ($k -like '当前系统*') }) }
    }
    $hj = Test-NxHijack

    Write-Progress2 '测试路径 MTU'
    $pmtu = Find-PathMtu '223.5.5.5'
    if (-not $pmtu) { $pmtu = Find-PathMtu '114.114.114.114' }

    $dl = $null; $dlIntl = $null
    if (-not $Quick) {
        $bbTarget = '223.5.5.5'
        if (-not $cnPing -or $cnPing.Recv -eq 0) { $bbTarget = $gw }
        Write-Progress2 '下载测速：国内 CDN（约 12 秒，同时测负载下延迟）'
        $dl = Test-Download @(
            'https://dldir1.qq.com/weixin/Windows/WeChatSetup.exe',
            'https://mirrors.aliyun.com/ubuntu/ls-lR.gz',
            'https://mirrors.tuna.tsinghua.edu.cn/ubuntu/ls-lR.gz'
        ) 10 4 $bbTarget
        Write-Progress2 '下载测速：国际线路 Cloudflare（约 8 秒）'
        $dlIntl = Test-Download @('https://speed.cloudflare.com/__down?bytes=100000000') 8 4 $null
    }

    # ---------- 分析 ----------
    $hasWifi = $null -ne $w
    $radios = "$($drv.Radios)"
    if (-not $radios) {   # 键名没对上时，兜底收集所有含 802.11 的值
        $radios = (@($drv.Raw | Where-Object { $_ -match '[:：].*802\.11' } | ForEach-Object { ($_ -split '[:：]', 2)[1].Trim() }) -join ' ')
    }
    $adapterAx = $radios -match '802\.11(ax|be)'
    $adapterAc = $radios -match '802\.11ac'
    $adapter5G = $radios -match '802\.11(a|ac|ax|be)\b'

    if (-not $hasWifi) {
        $t = '本机没有连接 WiFi'
        if ($isWired) { $t = "本机通过网线连接（$($link.Speed)）" }
        $t += '，WiFi 信号相关检测已跳过，有线链路与网络质量检测仍有效。无线这一侧（iPhone/iPad/Mac）的质量，请在 Mac 连着该 WiFi 时运行 wifi_diag.sh 检测；iPhone/iPad 可安装苹果的「AirPort 工具」App，在 设置 → AirPort 工具 中打开「无线局域网扫描器」，即可查看信号强度(RSSI)和信道。'
        Add-Advice 3 'WiFi' $t
    } else {
        # 信号强度
        $rssi = $w.Rssi
        if ($null -ne $rssi) {
            if ($rssi -lt -72) {
                Add-Advice 1 '信号' ("WiFi 信号弱（约 $rssi dBm）。这是速度慢、卡顿、断流最常见的原因。按顺序尝试：① 路由器放到房屋中央、离地 1 米以上、天线竖直，远离金属柜/鱼缸/微波炉；② 多房间或多楼层用 Mesh 组网（优先选网线回程，其次 5GHz 专用回程）；③ 台式机、电视、游戏机等固定设备直接插网线。")
            } elseif ($rssi -lt -65) {
                Add-Advice 2 '信号' ("WiFi 信号一般（约 $rssi dBm）。日常够用，视频会议或游戏偶尔会抖。可调整路由器位置/天线角度，或减少与路由器之间的墙体。")
            }
        }
        # 频段
        if ($w.Band -eq '2.4GHz') {
            $t = '当前连接的是 2.4GHz 频段：穿墙好，但速度上限低、干扰大（邻居、蓝牙、微波炉都在这个频段）。'
            if ($adapter5G) { $t += '你的网卡支持 5GHz：在路由器附近时建议连 5GHz。若路由器开了「双频合一」，可打开「5G 优先」，或把 2.4G/5G 拆成两个名字手动选择。' }
            Add-Advice 2 '频段' $t
        }
        # 协议代际
        if ($w.Radio -match '802\.11(n|g|b|a)\s*$' -and ($adapterAx -or $adapterAc)) {
            Add-Advice 2 '设备' ("当前连接协议为 $($w.Radio)（WiFi 4 或更老），而你的网卡支持更新的标准。若已连 5GHz 仍是这样，说明路由器较老，升级到 WiFi 6 / 6E / 7 路由器会有明显提升。")
        }
        if ($radios -and -not $adapterAc -and -not $adapterAx) {
            Add-Advice 2 '设备' '你的无线网卡只支持 WiFi 4（802.11n）或更老，是速度瓶颈。可加装一块 WiFi 6/6E 的 USB 或 PCIe 网卡（台式机），笔记本可考虑更换 M.2 网卡。'
        }
        # 加密方式
        $auth = "$($w.Auth)"; $cipher = "$($w.Cipher)"
        if ($auth -match 'Open|开放|開放' -or $cipher -match '^\s*(None|无|無)\s*$') {
            Add-Advice 1 '安全' '当前 WiFi 没有加密！同一网络内的任何人都能看到你的明文流量。若是自家网络，立即在路由器设置 WPA2-AES 或 WPA3；若是公共 WiFi，只访问 HTTPS 网站，不要登录银行/支付，并把网络类型设为「公用」。'
        } elseif ($auth -match 'WEP' -or $cipher -match 'WEP') {
            Add-Advice 1 '安全' '当前 WiFi 使用 WEP 加密，几分钟即可被破解，等同未加密。请改为 WPA2-AES（WPA2-PSK + CCMP）或 WPA3。'
        } elseif ($cipher -match 'TKIP' -or ($auth -match 'WPA' -and $auth -notmatch 'WPA2|WPA3')) {
            Add-Advice 1 '安全' "当前加密方式过时（$auth / $cipher）：TKIP/WPA1 有已知漏洞，且会把速度限制在 54Mbps。请在路由器改为 WPA2-PSK(AES) 或 WPA3-SAE。"
        } elseif ($auth -match 'WPA2' -and $auth -notmatch 'WPA3') {
            Add-Advice 3 '安全' '当前为 WPA2 加密（合格）。如果路由器和你的设备都支持，可升级为 WPA3 或「WPA2/WPA3 混合」，能防离线暴力破解密码。同时请确认 WiFi 密码 ≥ 12 位且不是电话号码/生日。'
        }
    }

    # 信道拥挤度
    $chanReport = @()
    if ($hasWifi -and $nb.List.Count -gt 0 -and $w.Channel) {
        $myCh = [int]$w.Channel
        $others = @($nb.List | Where-Object { $_.Channel -and $_.SSID -ne $w.SSID -and $_.Signal -ge 40 })
        if ($w.Band -eq '2.4GHz') {
            $score = @{}
            foreach ($c in @(1, 6, 11, $myCh)) {
                $s = 0; $cnt = 0
                foreach ($o in $others) { if ($o.Band -eq '2.4GHz' -and [math]::Abs($o.Channel - $c) -lt 5) { $s += $o.Signal; $cnt++ } }
                $score[$c] = @{ S = $s; N = $cnt }
            }
            foreach ($c in @(1, 6, 11)) { $chanReport += "  2.4GHz 信道 $c ：附近较强网络 $($score[$c].N) 个（干扰分 $($score[$c].S)）" }
            $best = @(1, 6, 11) | Sort-Object { $score[$_].S } | Select-Object -First 1
            if ($myCh -notin @(1, 6, 11)) {
                Add-Advice 2 '信道' "你的 2.4GHz 在信道 $myCh，会与相邻信道互相干扰。2.4GHz 只建议用 1、6、11 这三个互不重叠的信道，根据扫描结果推荐信道 $best，频宽设为 20MHz。"
            } elseif ($best -ne $myCh -and $score[$myCh].N -ge 3 -and $score[$best].S -lt 0.6 * $score[$myCh].S) {
                Add-Advice 2 '信道' "你的 2.4GHz 信道 $myCh 比较拥挤（附近 $($score[$myCh].N) 个较强网络），建议在路由器改为信道 $best，频宽 20MHz。"
            }
        } elseif ($w.Band -eq '5GHz') {
            $myBlock = Get-Block5Index $myCh
            $bs = @()
            for ($i = 0; $i -lt $script:Blocks5.Count; $i++) {
                $s = 0; $cnt = 0
                foreach ($o in $others) { if ($o.Band -eq '5GHz' -and (Get-Block5Index $o.Channel) -eq $i) { $s += $o.Signal; $cnt++ } }
                $bs += [pscustomobject]@{ I = $i; Name = $script:Blocks5[$i].Name; S = $s; N = $cnt; NonDfs = $script:Blocks5[$i].NonDfs }
            }
            foreach ($b in $bs) { if ($b.N -gt 0 -or $b.I -eq $myBlock -or $b.NonDfs) { $chanReport += "  5GHz 信道组 $($b.Name)：附近较强网络 $($b.N) 个（干扰分 $($b.S)）" } }
            if ($myBlock -ge 0) {
                $mine = $bs[$myBlock]
                $bestNon = $bs | Where-Object { $_.NonDfs -and $_.I -ne 6 } | Sort-Object S | Select-Object -First 1
                if ($mine.N -ge 3 -and $bestNon -and $bestNon.I -ne $myBlock -and $bestNon.S -lt 0.6 * $mine.S) {
                    $first = $script:Blocks5[$bestNon.I].Ch[0]
                    Add-Advice 2 '信道' "你的 5GHz 信道 $myCh 所在信道组较拥挤（附近 $($mine.N) 个较强网络）。建议在路由器改到 $($bestNon.Name) 组（如信道 $first），频宽 80MHz。DFS 信道（52-144）通常更空闲，但遇到雷达会短暂断线，追求稳定时不建议。"
                }
            }
        }
    }
    # 本机没连 WiFi、但无线网卡能扫描时：评估办公室路由器该用哪个信道
    $scanTop = @()
    if (-not $hasWifi -and $nb.List.Count -gt 0) {
        $mySsid = ''
        try { $mySsid = "$(Read-Host '  本机无线网卡能扫描附近 WiFi。请输入办公室路由器的 WiFi 名称（用于找出它当前的信道，直接回车跳过）')".Trim() } catch {}
        $mineAps = @()
        if ($mySsid) { $mineAps = @($nb.List | Where-Object { $_.SSID -eq $mySsid }) }
        $others = @($nb.List | Where-Object { $_.Channel -and $_.Signal -ge 40 -and (-not $mySsid -or $_.SSID -ne $mySsid) })
        $s24 = @{}
        foreach ($c in @(1, 6, 11)) {
            $s = 0; $cnt = 0
            foreach ($o in $others) { if ($o.Band -eq '2.4GHz' -and [math]::Abs($o.Channel - $c) -lt 5) { $s += $o.Signal; $cnt++ } }
            $s24[$c] = @{ S = $s; N = $cnt }
            $chanReport += "  2.4GHz 信道 $c ：附近较强的其他网络 $cnt 个（干扰分 $s）"
        }
        $best24 = @(1, 6, 11) | Sort-Object { $s24[$_].S } | Select-Object -First 1
        $b5 = @()
        foreach ($i in @(0, 5)) {
            $s = 0; $cnt = 0
            foreach ($o in $others) { if ($o.Band -eq '5GHz' -and (Get-Block5Index $o.Channel) -eq $i) { $s += $o.Signal; $cnt++ } }
            $b5 += [pscustomobject]@{ I = $i; S = $s; N = $cnt }
            $chanReport += "  5GHz 信道组 $($script:Blocks5[$i].Name)：附近较强的其他网络 $cnt 个（干扰分 $s）"
        }
        $best5 = $b5 | Sort-Object S | Select-Object -First 1
        $best5Name = $script:Blocks5[$best5.I].Name
        $best5Ch = $script:Blocks5[$best5.I].Ch[0]
        $prio = 3
        foreach ($m in $mineAps) {
            if (-not $m.Channel) { continue }
            if ($m.Band -eq '2.4GHz') {
                $n = @($others | Where-Object { $_.Band -eq '2.4GHz' -and [math]::Abs($_.Channel - $m.Channel) -lt 5 }).Count
                if ($m.Channel -notin @(1, 6, 11) -or ($n -ge 3 -and $m.Channel -ne $best24)) { $prio = 2 }
            } elseif ($m.Band -eq '5GHz') {
                $bi = Get-Block5Index $m.Channel
                $n = @($others | Where-Object { $_.Band -eq '5GHz' -and (Get-Block5Index $_.Channel) -eq $bi }).Count
                if ($n -ge 3 -and $bi -ne $best5.I) { $prio = 2 }
            }
        }
        $t = "按台式机所在位置的扫描结果，办公室路由器建议：2.4GHz 用信道 $best24（频宽 20MHz）；5GHz 用 $best5Name 组（如信道 $best5Ch，频宽 80MHz）。"
        if ($mineAps.Count -gt 0) {
            $curTxt = (@($mineAps | Sort-Object Band | ForEach-Object { "$($_.Band) 信道 $($_.Channel)（信号 $($_.Signal)%）" }) | Select-Object -Unique) -join '，'
            $t += "你的路由器「$mySsid」当前：$curTxt。"
            if ($prio -eq 2) { $t += '当前信道比较拥挤，建议在路由器里手动改为上面的推荐信道。' } else { $t += '当前信道不算拥挤，保持「自动」即可。' }
        } elseif ($mySsid) {
            $t += "没有扫描到名为「$mySsid」的网络（可能名称有误、设置了隐藏，或台式机网卡不支持该频段）。"
        }
        Add-Advice $prio '信道' $t
        $scanTop = @($nb.List | Sort-Object Signal -Descending | Select-Object -First 10)
    }
    if ($nb.NeedLocation) {
        Add-Advice 3 '信道' 'Windows 11 需要开启「定位服务」才允许扫描附近 WiFi，所以本次没有做信道拥挤度分析。可在 设置 → 隐私和安全性 → 定位 中临时开启后重跑脚本，测完再关闭。'
    }

    # 有线网口
    if ($isWired -and $link) {
        if ($link.Bps -gt 0 -and $link.Bps -le 100e6) {
            Add-Advice 1 '有线' ("网口只协商到 $($link.Speed)（百兆），会把网速锁死在约 94Mbps。按顺序排查：① 换一根六类网线（扁线、细线、老五类线最常见问题）；② 检查水晶头和墙面网络面板（千兆需要 8 芯全通，百兆只用 4 芯）；③ 换到路由器的另一个 LAN 口，确认路由器是千兆口；④ 到主板/网卡厂商官网更新网卡驱动。")
        } elseif ($link.Bps -gt 100e6 -and $link.Bps -lt 1e9) {
            Add-Advice 2 '有线' ("网口协商速率 $($link.Speed)，低于千兆。建议检查网线和路由器端口。")
        }
        if ($link.FullDuplex -eq $false) {
            Add-Advice 1 '有线' '网口工作在半双工模式，会导致严重丢包和速度波动。通常是网线或水晶头接触不良，或网卡被手动设成了固定速率，请换线并把网卡「速度和双工」设为「自动协商」。'
        }
    }

    # 链路质量：本地段 → 公司内网/光猫段 → 外网段
    $localBad = $false
    $segName = '电脑 ↔ 路由器的 WiFi'
    if ($isWired) { $segName = '电脑 ↔ 路由器的网线' }
    if ($gwPing) {
        if ($gwPing.Recv -eq 0) {
            Add-Advice 3 '诊断' '网关（路由器）不回应 ping（部分路由器默认禁 ping），无法单独评估本地段质量。'
        } elseif ($isWired -and ($gwPing.LossPct -ge 1 -or $gwPing.Avg -ge 3 -or $gwPing.Jitter -ge 3)) {
            $localBad = $true
            Add-Advice 1 '稳定性' ("网线直连路由器，延迟/丢包本应几乎为零，但实测平均 $(Fmt $gwPing.Avg 'ms')、丢包 $($gwPing.LossPct)%、抖动 $(Fmt $gwPing.Jitter 'ms')。问题在网线、网口或路由器本身：换线、换 LAN 口；重启路由器并检查是否过热（放在通风处）；在路由器后台查看 CPU/内存占用，或是否有设备在大流量下载。")
        } elseif (-not $isWired -and ($gwPing.LossPct -ge 2 -or $gwPing.Avg -ge 15 -or $gwPing.Jitter -ge 10)) {
            $localBad = $true
            Add-Advice 1 '稳定性' ("到路由器的延迟/丢包异常（平均 $(Fmt $gwPing.Avg 'ms')，丢包 $($gwPing.LossPct)%，抖动 $(Fmt $gwPing.Jitter 'ms')）。这段只有「${segName}」，与运营商无关，问题出在信号、信道干扰或路由器负载。优先处理上面「信号/信道/频段」的建议；也可重启路由器、升级固件，排查是否有设备在大流量下载。")
        }
    }
    $upBad = $false
    if ($upHops.Count -gt 0) {
        $upAddr = $upHops[0].Address
        Add-Advice 3 '网络结构' ("检测到你的路由器上游还有私网设备（$upAddr），说明办公室路由器接在公司内网（或光猫）之下，属于多重 NAT。好处：你的设备与公司其他电脑相互隔离。需要了解的是：① 速度上限取决于公司出口带宽和 IT 的限速策略；② 公司网络管理方仍能看到你访问的域名和 IP（只是看不到 HTTPS 的具体内容），见隐私建议；③ 视频会议、FaceTime 一般不受多重 NAT 影响。")
        if (-not $localBad -and $upPing -and $upPing.Recv -gt 0 -and ($upPing.LossPct -ge 2 -or $upPing.Avg -ge 20)) {
            $upBad = $true
            Add-Advice 1 '稳定性' ("你的路由器本身正常，但到上游公司网络设备 $upAddr 的质量差（平均 $(Fmt $upPing.Avg 'ms')，丢包 $($upPing.LossPct)%）。问题在「路由器 WAN 口 ↔ 公司交换机」这一段：检查路由器 WAN 口网线、在路由器后台确认 WAN 口协商到 1000M，并请 IT 检查对应交换机端口。（注：部分设备会限制对自身的 ping 响应，若网页使用正常可忽略此条。）")
        }
    }
    if ($cnPing) {
        if ($cnPing.Recv -eq 0) {
            Add-Advice 1 '连通性' '无法 ping 通国内公共节点 223.5.5.5。若网页也打不开，请检查路由器 WAN 口和上游线路；若网页正常，可能是上游防火墙禁止了 ping，可忽略。'
        } elseif (-not $localBad -and -not $upBad -and ($cnPing.LossPct -ge 2 -or $cnPing.Avg -ge 60)) {
            if ($upHops.Count -gt 0) {
                Add-Advice 1 '外网' ("你的路由器和公司内网段都正常，但到外网质量差（223.5.5.5 平均 $(Fmt $cnPing.Avg 'ms')，丢包 $($cnPing.LossPct)%）。问题在公司出口带宽、出口防火墙或运营商线路，需要 IT 处理：可请 IT 查看出口带宽占用、是否对你的端口限速，以及能否给视频会议设置优先级。")
            } else {
                Add-Advice 1 '外网' ("本地段正常，但到外网质量差（223.5.5.5 平均 $(Fmt $cnPing.Avg 'ms')，丢包 $($cnPing.LossPct)%）。问题在光猫或运营商侧：① 重启光猫；② 检查光猫光信号（LOS 灯不应亮红）；③ 高峰期持续如此可报修，要求检测光衰。")
            }
        }
    }

    # Bufferbloat
    $bloat = $null
    if ($dl -and $dl.Loaded -and $dl.Loaded.Recv -gt 0) {
        $idle = $cnPing
        if ($dl.Loaded.Target -eq $gw) { $idle = $gwPing }
        if ($idle -and $idle.Avg) {
            $bloat = [math]::Round($dl.Loaded.Avg - $idle.Avg, 1)
            if ($bloat -ge 100) {
                Add-Advice 1 '延迟' "下载时延迟暴涨 $bloat ms（Bufferbloat，缓冲膨胀）。这就是「有人看视频/下载时打游戏、视频会议就卡」的原因。解决：在路由器开启智能 QoS / 带宽控制；OpenWrt 路由器用 SQM + cake，把上下行带宽设为实测值的 85–95%。"
            } elseif ($bloat -ge 30) {
                Add-Advice 2 '延迟' "下载时延迟增加 $bloat ms（轻度 Bufferbloat）。若在意游戏/通话体验，可在路由器开启 QoS（OpenWrt 用 SQM + cake）。"
            }
        }
    }

    # DNS
    $sysDnsRes = @($dnsList | Where-Object { $_.IsSystem })
    $okDns = @($dnsList | Where-Object { $null -ne $_.R.Median -and $_.R.Fail -le 1 } | Sort-Object { $_.R.Median })
    $bestDns = $okDns | Where-Object { -not $_.IsSystem } | Select-Object -First 1
    if ($sysDnsRes.Count -gt 0 -and $bestDns) {
        $sysBest = $sysDnsRes | Where-Object { $null -ne $_.R.Median } | Sort-Object { $_.R.Median } | Select-Object -First 1
        $sysFail = ($sysDnsRes | ForEach-Object { $_.R.Fail } | Measure-Object -Sum).Sum
        if (-not $sysBest -or $sysFail -ge 2 -or $sysBest.R.Median - $bestDns.R.Median -ge 15) {
            $sec = $okDns | Where-Object { -not $_.IsSystem -and $_.Label -ne $bestDns.Label } | Select-Object -First 1
            $t = "当前系统 DNS 偏慢或不稳定。测试中最快的是 $($bestDns.Label)（中位数 $(Fmt $bestDns.R.Median 'ms')）。"
            if ($sec) { $t += "建议首选 $($bestDns.R.Server)，备用 $($sec.R.Server)。" }
            $nic = 'WLAN'
            if ($isWired) { $nic = '以太网' }
            $t += "最好在路由器里改（所有连这台路由器的设备都生效），或在 Windows 设置 → 网络和 Internet → $nic → DNS 服务器分配 → 编辑 里改。"
            if ($upHops.Count -gt 0) { $t += '【公司网络注意】如果需要访问公司内部系统（OA、ERP、内网网址等），公共 DNS 解析不了内部域名。改之前先打开这些系统确认一下，或请 IT 告知内部 DNS 地址并设为备用。' }
            Add-Advice 2 'DNS' $t
        }
    }
    if ($hj) {
        if ($hj.Hijacked) {
            Add-Advice 1 '隐私' ("检测到 DNS 劫持：查询一个不存在的域名，竟然返回了 IP（$($hj.IPs -join ', ')）。说明运营商或路由器在篡改 DNS 结果（常见用途是把输错的网址导向广告页）。解决：改用公共 DNS 并开启 DoH 加密（见指南「隐私方案」一节）。")
        } elseif ($hj.FakeIp) {
            Add-Advice 3 '诊断' '检测到 198.18.x.x 的 fake-ip 解析结果，说明本机正在使用代理/TUN 类软件接管 DNS。本报告中的 DNS 与延迟结果会受其影响。'
        }
    }
    Add-Advice 3 '隐私' 'DNS 查询默认是明文的，运营商和同一 WiFi 下的人可以看到你访问了哪些网站域名。如尚未开启，建议启用加密 DNS（DoH）：浏览器里开启「安全 DNS」最简单；Windows 11 可在 DNS 设置里选择「仅加密(HTTPS 上的 DNS)」。'

    # 防火墙 / 网络类型
    $fwOff = @($fw | Where-Object { "$($_.Enabled)" -eq 'False' } | ForEach-Object { $_.Name })
    if ($fwOff.Count -gt 0) {
        Add-Advice 1 '安全' ("Windows 防火墙在以下配置文件中被关闭：$($fwOff -join ', ')。请在 Windows 安全中心 → 防火墙和网络保护 中全部开启。")
    }
    $curProfile = $profiles | Where-Object { $_.InterfaceIndex -eq $ifIndex } | Select-Object -First 1
    if ($curProfile -and "$($curProfile.NetworkCategory)" -eq 'Private') {
        Add-Advice 3 '安全' '当前网络被设为「专用网络」（允许被局域网发现、共享文件）。如果这台路由器下只有你自己的设备，问题不大；不需要局域网共享文件或打印机时，改为「公用网络」更稳妥（设置 → 网络和 Internet → 以太网/WLAN → 网络配置文件类型）。咖啡店、酒店或访客 WiFi 一律用「公用」。'
    }

    # 代理 / VPN
    if ($proxy) {
        if ($proxy.AutoConfigURL) {
            Add-Advice 2 '安全' ("系统设置了 PAC 自动代理脚本：$($proxy.AutoConfigURL)。请确认是你自己或公司设置的；来历不明的 PAC 可能被用来劫持流量。")
        } elseif ($proxy.ProxyEnable -eq 1 -and $proxy.ProxyServer) {
            Add-Advice 3 '诊断' ("系统已启用代理：$($proxy.ProxyServer)。请确认是你自己设置的；本报告的测速结果会经过该代理。")
        }
    }
    $vpnUp = @($vpn | Where-Object { $_.Status -eq 'Up' })
    if ($vpnUp.Count -gt 0) {
        Add-Advice 3 '诊断' ("检测到正在运行的 VPN/虚拟网卡：$(($vpnUp | ForEach-Object { $_.Name }) -join ', ')。测速和延迟会受其影响，判断 WiFi 本身质量时建议先关闭再测一次。")
    }

    # IPv6
    if (-not $v6Global) {
        Add-Advice 3 'IPv6' '本机没有公网 IPv6 地址。国内三大运营商普遍已支持 IPv6，可在光猫/路由器中开启（通常叫「IPv6」或「IPv4/IPv6 双栈」），部分视频、下载、P2P 应用会更快更稳。'
    } elseif ($v6Ping -and $v6Ping.Recv -eq 0) {
        Add-Advice 2 'IPv6' '本机有 IPv6 地址但 IPv6 不通。这会导致部分网站先尝试 IPv6、超时后才回落，表现为「打开网页偶尔要等几秒」。可在路由器修复 IPv6 配置，或暂时关闭路由器的 IPv6。'
    }
    if ($v6Global -and $v6Temp -and $v6Temp -notmatch 'Enabled|True') {
        Add-Advice 3 '隐私' 'IPv6 临时地址（隐私扩展）未开启：你的 IPv6 地址长期不变，网站可借此跨时间追踪你。可用管理员命令开启：netsh interface ipv6 set privacy state=enabled'
    }

    # MTU
    if ($pmtu -and $pmtu -lt 1400) {
        Add-Advice 3 'MTU' "到外网的路径 MTU 只有 $pmtu，偏低。如果遇到个别网站/应用「能连上但加载不出来」，可在路由器把 WAN 口 MTU 设为 $pmtu（PPPoE 拨号通常为 1492）。"
    }

    # 百兆瓶颈（台式机网口已是千兆，但测速卡在 ~94Mbps）
    $linkIs100 = $isWired -and $link -and $link.Bps -gt 0 -and $link.Bps -le 100e6
    if (-not $linkIs100 -and $dl -and $dl.Mbps -and $dl.Mbps -ge 80 -and $dl.Mbps -le 98) {
        Add-Advice 2 '速度' ("测速约 $($dl.Mbps) Mbps，正好卡在百兆链路的上限（约 94Mbps）附近。如果你的宽带或公司分配的带宽高于 100M，说明链路上某处只有百兆：在路由器后台查看 WAN 口是否协商到 1000M（WAN 口网线、公司交换机端口都可能是百兆），或询问 IT 是否对该端口限速 100M。")
    }

    # 通用建议
    if ($isWired) {
        Add-Advice 3 '隐私' '电脑名称会出现在路由器设备列表和局域网里。名称里如果有真实姓名或职务（如「张总-PC」），建议改成中性名称：设置 → 系统 → 系统信息 → 重命名这台电脑。iPhone、iPad、Mac 的设备名称也一样（会显示在隔空投送、蓝牙和网络中）。'
    } else {
        Add-Advice 3 '隐私' '在 Windows 设置 → 网络和 Internet → WLAN 中开启「随机硬件地址」，防止商场/公共 WiFi 通过 MAC 地址追踪你的行踪。'
    }
    Add-Advice 3 '安全' '路由器侧：修改默认管理密码、关闭 WPS、关闭「远程管理（WAN 口管理）」、关闭 UPnP、及时升级固件；访客的手机连「访客网络」（开启访客隔离），不要连你的主网络。'

    # ---------- 输出报告 ----------
    Out-Line 'WiFi / 网络环境诊断报告'
    Out-Line ("生成时间：{0:yyyy-MM-dd HH:mm:ss}    系统：{1}" -f $start, [Environment]::OSVersion.VersionString)
    Out-Line '说明：MAC/BSSID 已打码；本报告只保存在本机。分享前请自行检查是否含不想公开的信息（如 WiFi 名称）。'

    Out-Section '一、WiFi 连接'
    if ($hasWifi) {
        Out-Line ("网络名称(SSID)：{0}" -f $w.SSID)
        Out-Line ("接入点(BSSID)：{0}" -f $w.BSSID)
        $rssiTxt = Fmt $w.Rssi ' dBm' 0
        if ($w.RssiEstimated) { $rssiTxt += '（由百分比估算）' }
        $q = '好'
        if ($null -ne $w.Rssi) { if ($w.Rssi -lt -72) { $q = '弱' } elseif ($w.Rssi -lt -65) { $q = '一般' } }
        Out-Line ("信号强度：{0}%   {1}   评价：{2}" -f $w.Signal, $rssiTxt, $q)
        Out-Line ("频段 / 信道：{0} / {1}" -f $w.Band, $w.Channel)
        Out-Line ("协议：{0}    连接速率：接收 {1} / 发送 {2} Mbps" -f $w.Radio, $w.RxRate, $w.TxRate)
        Out-Line ("加密：{0} / {1}" -f $w.Auth, $w.Cipher)
        Out-Line ("网卡：{0}" -f $w.Description)
        Out-Line ("网卡支持：{0}" -f $radios)
        if ($drv.Version -or $drv.Date) { Out-Line ("驱动版本：{0}   日期：{1}" -f $drv.Version, $drv.Date) }
    } else {
        Out-Line '未连接 WiFi 或无法读取。'
    }
    if ($otherDefaultRoutes.Count -gt 0) { Out-Line ("注意：还有其它接口也有默认路由：{0}" -f ($otherDefaultRoutes -join ', ')) }

    Out-Section '二、信道拥挤度（附近信号 ≥40% 的其他网络）'
    if ($chanReport.Count -gt 0) { $chanReport | ForEach-Object { Out-Line $_ } }
    elseif ($nb.NeedLocation) { Out-Line '未扫描：需要开启 Windows 定位服务。' }
    elseif ($nb.List.Count -eq 0) { Out-Line '未扫描：本机没有无线网卡，或无线功能已关闭。' }
    else { Out-Line ("共扫描到 {0} 个接入点，无法分析当前频段。" -f $nb.List.Count) }
    if ($scanTop.Count -gt 0) {
        Out-Line '  附近信号最强的网络（用于找到你自己的路由器）：'
        foreach ($x in $scanTop) { Out-Line ('    {0,-28} {1,-7} 信道 {2,-4} 信号 {3}%' -f $(if ($x.SSID) { $x.SSID } else { '(隐藏网络)' }), $x.Band, $x.Channel, $x.Signal) }
    }
    if ($nb.List.Count -gt 0) {
        $by = $nb.List | Where-Object { $_.Channel } | Group-Object Band | Sort-Object Name
        foreach ($g in $by) {
            $chs = $g.Group | Group-Object Channel | Sort-Object { [int]$_.Name } | ForEach-Object { "$($_.Name)×$($_.Count)" }
            Out-Line ("  {0} 全部接入点（信道×数量）：{1}" -f $g.Name, ($chs -join '  '))
        }
    }

    Out-Section '三、IP / DNS / 系统设置'
    Out-Line ("接口：{0}    网关：{1}    本地 MTU：{2}    路径 MTU：{3}" -f $ifAlias, $gw, $localMtu, $(if ($pmtu) { $pmtu } else { '未测出' }))
    if ($link) {
        $dup = '未知'
        if ($link.FullDuplex -eq $true) { $dup = '全双工' } elseif ($link.FullDuplex -eq $false) { $dup = '半双工' }
        Out-Line ("网卡：{0}    协商速率：{1}    {2}    {3}" -f $link.Desc, $link.Speed, $dup, $(if ($isWired) { '有线' } else { '无线' }))
    }
    if ($hops.Count -gt 0) {
        $hopTxt = @($hops | ForEach-Object {
            $a = $_.Address; if (-not $a) { $a = '*' }
            $tag = ''; if ($_.Private) { $tag = '(私网)' }
            "$($_.Ttl). $a$tag"
        }) -join '  →  '
        Out-Line ("上游路径：{0}" -f $hopTxt)
    }
    Out-Line ("系统 DNS：{0}" -f ($sysDns -join ', '))
    Out-Line ("IPv6：{0}{1}" -f $(if ($v6Global) { '有公网地址' } else { '无公网地址' }), $(if ($v6Ping) { "，连通性 丢包 $($v6Ping.LossPct)% 平均 $(Fmt $v6Ping.Avg 'ms')" } else { '' }))
    if ($v6Temp) { Out-Line ("IPv6 临时地址(隐私扩展)：{0}" -f $v6Temp) }
    foreach ($p in $profiles) { Out-Line ("网络类型：{0} → {1}" -f $p.InterfaceAlias, $p.NetworkCategory) }
    foreach ($f in $fw) { Out-Line ("防火墙 {0}：{1}" -f $f.Name, $f.Enabled) }
    if ($proxy) {
        $pe = if ($proxy.ProxyEnable -eq 1) { "启用 $($proxy.ProxyServer)" } else { '未启用' }
        Out-Line ("系统代理：{0}    PAC：{1}" -f $pe, $(if ($proxy.AutoConfigURL) { $proxy.AutoConfigURL } else { '无' }))
    }
    if ($vpn.Count -gt 0) { Out-Line ("VPN/虚拟网卡：{0}" -f (($vpn | ForEach-Object { "$($_.Name)[$($_.Status)]" }) -join ', ')) }
    if ($doh.Count -gt 0) { Out-Line ("系统已知的 DoH 服务器模板：{0} 个" -f $doh.Count) }

    Out-Section '四、延迟 / 丢包 / 抖动'
    Out-Line ('{0,-22} {1,8} {2,8} {3,8} {4,8} {5,8}' -f '目标', '丢包%', '平均ms', '最小', '最大', '抖动')
    foreach ($x in $pings) {
        $r = $x.R
        Out-Line ('{0,-22} {1,8} {2,8} {3,8} {4,8} {5,8}' -f $x.Label, $r.LossPct, (Fmt $r.Avg), (Fmt $r.Min '' 0), (Fmt $r.Max '' 0), (Fmt $r.Jitter))
    }
    Out-Line '参考：网线到网关应 ≤1–2ms 且不丢包；WiFi 到网关 <5ms 为优；国内节点 <30ms 为优；抖动 <5ms 适合视频会议。'

    Out-Section '五、DNS 解析速度（缓存命中后的中位数，越小越好）'
    foreach ($d in ($dnsList | Sort-Object { if ($null -eq $_.R.Median) { 99999 } else { $_.R.Median } })) {
        Out-Line ('{0,-30} 中位数 {1,8}   失败 {2}/{3}' -f $d.Label, (Fmt $d.R.Median 'ms'), $d.R.Fail, $d.R.Total)
    }
    if ($hj) {
        $hjTxt = '未发现劫持'
        if ($hj.Hijacked) { $hjTxt = '发现劫持！返回 ' + ($hj.IPs -join ', ') }
        elseif ($hj.FakeIp) { $hjTxt = '代理软件 fake-ip 模式' }
        Out-Line ("不存在域名劫持测试：{0}" -f $hjTxt)
    }

    Out-Section '六、下载测速'
    if ($Quick) { Out-Line '已跳过（-Quick）。' }
    else {
        foreach ($pair in @(@('国内 CDN', $dl), @('国际 Cloudflare', $dlIntl))) {
            $r = $pair[1]
            if ($r -and $r.Mbps) {
                Out-Line ("{0}：{1} Mbps（4 线程，共 {2} MB）  来源：{3}" -f $pair[0], $r.Mbps, $r.MB, ([uri]$r.Url).Host)
            } else {
                Out-Line ("{0}：失败  {1}" -f $pair[0], $(if ($r) { $r.Err } else { '' }))
            }
        }
        if ($dl -and $dl.Loaded) {
            Out-Line ("下载时延迟（{0}）：平均 {1}，丢包 {2}%   空闲→负载 增加：{3}" -f $dl.Loaded.Target, (Fmt $dl.Loaded.Avg 'ms'), $dl.Loaded.LossPct, (Fmt $bloat 'ms'))
        }
        Out-Line '说明：这是粗测。准确测速请用 speedtest.cn 或运营商官方测速，并对比「网线直连」与「WiFi」的结果。'
    }

    Out-Section '七、优化与隐私建议（按优先级）'
    $labels = @{ 1 = '【高】'; 2 = '【中】'; 3 = '【可选】' }
    $i = 0
    foreach ($a in ($script:Advice | Sort-Object P)) {
        $i++
        Out-Line ("{0}. {1}[{2}] {3}" -f $i, $labels[$a.P], $a.Area, $a.Text)
        Out-Line ''
    }

    Out-Section '附录：原始输出（netsh wlan show interfaces / drivers）'
    foreach ($l in $wl.Raw) { if ($l -notmatch 'GUID') { Out-Line $l } }
    Out-Line ''
    foreach ($l in $drv.Raw) { Out-Line $l }

    # ---------- 保存 ----------
    $dir = $null
    try { $dir = [Environment]::GetFolderPath('Desktop') } catch {}
    if (-not $dir -or -not (Test-Path $dir)) { $dir = $HOME }
    $path = Join-Path $dir ('WiFi诊断报告_{0:yyyyMMdd_HHmmss}.txt' -f (Get-Date))
    [IO.File]::WriteAllText($path, $script:Report.ToString(), (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ''
    Write-Host ("报告已保存：{0}" -f $path) -ForegroundColor Green
    Write-Host ("用时 {0:N0} 秒。可把报告内容发给 Claude 做进一步分析。" -f ((Get-Date) - $start).TotalSeconds) -ForegroundColor Green
    if ($script:IsWin) { try { Start-Process notepad.exe -ArgumentList "`"$path`"" } catch {} }
}

if ($env:WIFIDIAG_NO_MAIN -ne '1') { Invoke-Main }
