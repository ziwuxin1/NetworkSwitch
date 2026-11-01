param(
    [ValidateSet('Inspect','Proxy','Restore','Repair','SaveSettings','Library')][string]$Mode = 'Inspect',
    [string]$AdapterId = '',
    [string]$Gateway = '',
    [string]$StateRoot = "$env:ProgramData\MAXsGatewaySwitch",
    [int]$OwnerProcessId = 0,
    [long]$OwnerStartTicks = 0
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$script:Prefixes = @('0.0.0.0/1','128.0.0.0/1')
$script:StateFile = Join-Path $StateRoot 'restore.json'

function Assert-Gateway([string]$Value) {
    if ($Value -notmatch '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$') { throw '请输入完整的 IPv4 地址，例如 192.168.1.192。' }
    $parts = @($Value.Split('.') | ForEach-Object { [int]$_ })
    if (@($parts | Where-Object { $_ -gt 255 }).Count -gt 0 -or $parts[0] -eq 0 -or $parts[0] -eq 127 -or $parts[0] -ge 224 -or ($parts[0] -eq 169 -and $parts[1] -eq 254)) { throw '旁路由地址必须是有效的单播 IPv4 地址。' }
    return $Value
}

function Get-ConfiguredGateway {
    $path = Join-Path $StateRoot 'settings.json'
    if (-not (Test-Path -LiteralPath $path)) { return '192.168.1.192' }
    $settings = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($settings.Schema -ne 1) { throw 'IP 设置文件格式异常，请重新保存旁路由 IP。' }
    return Assert-Gateway ([string]$settings.Gateway)
}

function Save-Settings([string]$Value) {
    if (Test-Path -LiteralPath $script:StateFile) { throw '请先恢复自动，再修改旁路由 IP。' }
    $value = Assert-Gateway $Value
    if (-not (Test-Path -LiteralPath $StateRoot)) { throw '设置目录不存在，请从程序启动。' }
    $temp = Join-Path $StateRoot 'settings.tmp'
    [pscustomobject]@{Schema=1; Gateway=$value} | ConvertTo-Json | Set-Content -LiteralPath $temp -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination (Join-Path $StateRoot 'settings.json') -Force
    return "旁路由 IP 已保存为 $value；尚未切换网络。"
}

function Get-Plan($Addresses,[string]$Target = (Get-ConfiguredGateway)) {
    $target = Assert-Gateway $Target
    $good = @($Addresses | Where-Object { [string]$_.AddressState -eq 'Preferred' })
    if (@($good | Where-Object { $_.IPAddress -eq $target }).Count -gt 0) { throw '旁路由 IP 不能与本机 IP 相同。' }
    $targetBytes = ([System.Net.IPAddress]::Parse($target)).GetAddressBytes()
    $matches = @()
    foreach ($address in $good) {
        $prefix = [int]$address.PrefixLength
        if ($prefix -lt 1 -or $prefix -gt 30) { continue }
        $ip = $null
        if (-not [System.Net.IPAddress]::TryParse([string]$address.IPAddress,[ref]$ip) -or $ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
        $local = $ip.GetAddressBytes(); $same = $true; $network = $true; $broadcast = $true
        for ($i=0; $i -lt 4; $i++) {
            $bits = [Math]::Max(0,[Math]::Min(8,$prefix - 8*$i))
            $mask = (255 -shl (8-$bits)) -band 255
            if (($local[$i] -band $mask) -ne ($targetBytes[$i] -band $mask)) { $same=$false }
            $hostMask = 255 -bxor $mask
            $hostBits = $targetBytes[$i] -band $hostMask
            if ($hostBits -ne 0) { $network=$false }
            if ($hostBits -ne $hostMask) { $broadcast=$false }
        }
        if ($same) {
            if ($network -or $broadcast) { throw '旁路由 IP 不能是当前子网的网络地址或广播地址。' }
            $matches += $address
        }
    }
    if ($matches.Count -eq 0) { throw "旁路由 $target 与此网卡不在同一 IPv4 子网。请检查 IP 和网卡选择。" }
    if ($matches.Count -gt 1) { throw '此网卡有多个匹配旁路由的 IPv4 地址，请先整理地址配置。' }
    return [pscustomobject]@{Gateway=$target; Network='自定义旁路由'; Address=$matches[0].IPAddress}
}

function Get-AdapterById([string]$Id) {
    $items = @(Get-NetAdapter -IncludeHidden | Where-Object { ([string]$_.InterfaceGuid).Trim('{}') -eq $Id.Trim('{}') })
    if ($items.Count -ne 1) { throw '找不到原来的网卡。请重新连接网卡后再还原；备份已保留。' }
    return $items[0]
}

function Get-Addresses($Adapter) {
    return @(Get-NetIPAddress -InterfaceIndex $Adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
}

function Get-IPv6Enabled($Adapter) {
    $escaped = [WildcardPattern]::Escape([string]$Adapter.Name)
    return [bool](Get-NetAdapterBinding -Name $escaped -ComponentID ms_tcpip6).Enabled
}

function Set-IPv6Enabled($Adapter,[bool]$Enabled) {
    $escaped = [WildcardPattern]::Escape([string]$Adapter.Name)
    if ($Enabled) { Enable-NetAdapterBinding -Name $escaped -ComponentID ms_tcpip6 -Confirm:$false | Out-Null }
    else { Disable-NetAdapterBinding -Name $escaped -ComponentID ms_tcpip6 -Confirm:$false | Out-Null }
}

function Read-State {
    if (Test-Path -LiteralPath $script:StateFile) {
        $state = Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($state.Schema -notin @(1,2) -or [string]::IsNullOrWhiteSpace([string]$state.Gateway)) { throw '还原备份格式异常，未修改网络。' }
        $null = Assert-Gateway ([string]$state.Gateway)
        if ($state.Schema -eq 2 -and (@($state.RoutePrefixes) -join ',') -ne ($script:Prefixes -join ',')) { throw '持久路由备份格式异常，未修改网络。' }
        return $state
    }
    return $null
}

function Write-State($State) {
    if (-not (Test-Path -LiteralPath $StateRoot)) { throw '备份目录不存在，请从 NetworkSwitch.exe 启动。' }
    $temp = Join-Path $StateRoot 'restore.tmp'
    $State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temp -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination $script:StateFile -Force
}

function Get-DnsSnapshot($Adapter) {
    $guid = ([guid]$Adapter.InterfaceGuid).ToString('B')
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$guid"
    $value = Get-ItemProperty -LiteralPath $key -Name NameServer -ErrorAction SilentlyContinue
    $raw = if ($null -ne $value) { [string]$value.NameServer } else { '' }
    return [pscustomobject]@{ Automatic=[string]::IsNullOrWhiteSpace($raw); Servers=@($raw -split '[,;\s]+' | Where-Object { $_ }) }
}

function Set-IPv4Dns($Adapter,$Dns) {
    $client = Get-DnsClientServerAddress -InterfaceIndex $Adapter.ifIndex -AddressFamily IPv4
    if ($Dns.Automatic) { $client | Set-DnsClientServerAddress -ResetServerAddresses }
    else { $client | Set-DnsClientServerAddress -ServerAddresses @($Dns.Servers) }
}

function Get-RouteTable([ValidateSet('ActiveStore','PersistentStore')][string]$Store='ActiveStore') {
    try { return @(Get-NetRoute -AddressFamily IPv4 -PolicyStore $Store -ErrorAction Stop) }
    catch {
        # Windows reports an empty filtered store as an ObjectNotFound error.
        # Only that result means empty; access/provider errors must still abort.
        if ($_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*') { return @() }
        throw
    }
}

function Get-OurRoutes($Adapter,$State,[ValidateSet('ActiveStore','PersistentStore')][string]$Store='ActiveStore') {
    $prefixes = if ($State.RoutePrefixes) { @($State.RoutePrefixes) } else { @('0.0.0.0/0') }
    return @(Get-RouteTable $Store |
        Where-Object { $_.InterfaceIndex -eq $Adapter.ifIndex -and $_.DestinationPrefix -in $prefixes -and $_.NextHop -eq $State.Gateway -and [int]$_.RouteMetric -eq 7 -and [string]$_.Protocol -eq 'NetMgmt' })
}

function Get-RouteStores($State) {
    if ($State.Schema -eq 2) { return @('PersistentStore','ActiveStore') }
    return @('ActiveStore')
}

function Remove-OwnedRoute($Adapter,$Route,[string]$Store) {
    Remove-NetRoute -InterfaceIndex $Adapter.ifIndex -AddressFamily IPv4 -DestinationPrefix $Route.DestinationPrefix -NextHop $Route.NextHop -RouteMetric 7 -Protocol NetMgmt -PolicyStore $Store -Confirm:$false -ErrorAction Stop
}

function Ensure-ProxyRoutes($Adapter,$State) {
    $active = @(Get-OurRoutes $Adapter $State)
    $saved = if ($State.Schema -eq 2) { @(Get-OurRoutes $Adapter $State 'PersistentStore') } else { @() }
    foreach ($prefix in $script:Prefixes) {
        $liveRoute = @($active | Where-Object { $_.DestinationPrefix -eq $prefix })
        $hasSaved = @($saved | Where-Object { $_.DestinationPrefix -eq $prefix }).Count -gt 0
        if ($State.Schema -eq 2 -and -not $hasSaved) {
            # New-NetRoute saves in BOTH stores when PolicyStore is omitted.
            # Remove only our active-only copy before recreating the saved pair.
            foreach ($route in $liveRoute) { Remove-OwnedRoute $Adapter $route 'ActiveStore' }
            New-NetRoute -InterfaceIndex $Adapter.ifIndex -DestinationPrefix $prefix -NextHop $State.Gateway -RouteMetric 7 -Protocol NetMgmt | Out-Null
        } elseif ($liveRoute.Count -eq 0) {
            # A saved route already exists (or this is a legacy temporary state).
            New-NetRoute -InterfaceIndex $Adapter.ifIndex -DestinationPrefix $prefix -NextHop $State.Gateway -RouteMetric 7 -Protocol NetMgmt -PolicyStore ActiveStore | Out-Null
        }
    }
}

function Assert-OwnerAlive {
    if ($OwnerProcessId -eq 0) { return }
    $owner = Get-Process -Id $OwnerProcessId -ErrorAction SilentlyContinue
    if (-not $owner -or $owner.StartTime.ToUniversalTime().Ticks -ne $OwnerStartTicks) {
        throw '主窗口已经退出，取消切换。'
    }
}

function Assert-CanSwitch($Adapter,$ExistingState=$null,[switch]$SkipConnectivity) {
    # Some Mellanox drivers report HardwareInterface=false even though Windows
    # includes the adapter in -Physical. Use the OS physical-adapter inventory.
    $physicalIds = @(Get-NetAdapter -Physical | ForEach-Object { ([string]$_.InterfaceGuid).Trim('{}') })
    if ([string]$Adapter.Status -ne 'Up' -or ([string]$Adapter.InterfaceGuid).Trim('{}') -notin $physicalIds) { throw '请选择已连接的实体有线或 Wi-Fi 网卡。' }
    $addresses = @(Get-Addresses $Adapter)
    if (@($addresses | Where-Object { [string]$_.AddressState -eq 'Duplicate' }).Count -gt 0) { throw '检测到 IPv4 地址冲突。请先改为自动获取 IP，由路由器分配地址。' }
    $target = if ($ExistingState) { [string]$ExistingState.Gateway } else { Get-ConfiguredGateway }
    $plan = Get-Plan $addresses $target
    $ipif = Get-NetIPInterface -InterfaceIndex $Adapter.ifIndex -AddressFamily IPv4
    if ([string]$ipif.Dhcp -ne 'Enabled') { throw '此网卡当前使用手动 IPv4。本工具不猜测空闲 IP；请先在 Windows 将 IP 分配改为自动(DHCP)，再切换。原设置未修改。' }
    $routes = @(Get-RouteTable 'ActiveStore')
    if (-not $ExistingState -and @($routes | Where-Object { $_.InterfaceIndex -eq $Adapter.ifIndex -and $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.NextHop -eq $plan.Gateway }).Count -gt 0) { throw '此网卡已经使用该旁路由作为默认网关，无需切换。' }
    $savedRoutes = @(Get-RouteTable 'PersistentStore')
    foreach ($table in @(@{Routes=$routes; Owned=($null -ne $ExistingState)},@{Routes=$savedRoutes; Owned=($ExistingState -and $ExistingState.Schema -eq 2)})) {
        if (@($table.Routes | Where-Object { $_.DestinationPrefix -in $script:Prefixes -and -not ($table.Owned -and $_.InterfaceIndex -eq $Adapter.ifIndex -and $_.NextHop -eq $ExistingState.Gateway -and [int]$_.RouteMetric -eq 7 -and [string]$_.Protocol -eq 'NetMgmt') }).Count -gt 0) { throw '检测到现有 VPN/半默认路由（含重启保留的路由）。请先退出电脑上的 VPN 并处理原路由，再切换。' }
    }
    $up = @(Get-NetAdapter -IncludeHidden | Where-Object { [string]$_.Status -eq 'Up' })
    $upIndices = @($up | ForEach-Object { [int]$_.ifIndex })
    $otherDefault = @($routes | Where-Object { $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.InterfaceIndex -ne $Adapter.ifIndex -and $_.InterfaceIndex -in $upIndices })
    $otherV6 = @(Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0' -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceIndex -ne $Adapter.ifIndex -and $_.InterfaceIndex -in $upIndices })
    if ($otherDefault.Count -gt 0 -or $otherV6.Count -gt 0) { throw '检测到另一个正在上网的网卡或 VPN。请暂时断开另一条网络，只保留选中的网卡，避免流量绕行。' }
    $virtual = @($up | Where-Object { -not $_.HardwareInterface -and $_.Name -match 'clash|mihomo|utun|wireguard|openvpn|tailscale' })
    if ($virtual.Count -gt 0) { throw '检测到活动的 VPN/TUN 网卡，请先退出电脑上的代理或 VPN。' }
    $proxy = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($proxy -and ($proxy.ProxyEnable -eq 1 -or -not [string]::IsNullOrWhiteSpace([string]$proxy.AutoConfigURL))) { throw 'Windows 系统代理或 PAC 仍在启用，请先关闭电脑上的代理软件/系统代理。工具不会覆盖原有代理设置。' }
    if (-not $SkipConnectivity) {
        try { Resolve-DnsName example.com -Server $plan.Gateway -Type A -DnsOnly -QuickTimeout -ErrorAction Stop | Out-Null }
        catch { throw '旁路由 DNS 没有响应，未切换。请检查填写的 IP 和旁路由 DNS 服务。' }
    }
    return $plan
}

function Restore-Network {
    $state = Read-State
    if ($null -eq $state) { return '没有待还原的修改，当前网络保持不变。' }
    if ($OwnerProcessId -ne 0 -and ($state.OwnerProcessId -ne $OwnerProcessId -or $state.OwnerStartTicks -ne $OwnerStartTicks)) {
        return '备份属于另一次运行，守护进程不修改它。'
    }
    # Persist restore intent BEFORE any network mutation. A retained recovery
    # backup must not be mistaken for permission to re-enable proxy routes.
    $state | Add-Member -NotePropertyName RestorePending -NotePropertyValue $true -Force
    Write-State $state
    $adapter = Get-AdapterById $state.AdapterId
    # Restore the previous DHCP-provided gateways before removing our override.
    $sameNetwork = $false
    try { $sameNetwork = (Get-Plan (Get-Addresses $adapter) $state.Gateway).Gateway -eq $state.Gateway } catch { }
    # Only legacy versions removed DHCP defaults. Never replay them on another LAN.
    foreach ($r in @($state.DefaultRoutes | Where-Object { -not $state.RoutePrefixes -and $sameNetwork })) {
        $exists = @(Get-RouteTable 'ActiveStore' | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.NextHop -eq $r.NextHop -and $_.RouteMetric -eq $r.RouteMetric })
        if ($exists.Count -eq 0) {
            New-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix '0.0.0.0/0' -NextHop $r.NextHop -RouteMetric $r.RouteMetric -PolicyStore ActiveStore | Out-Null
        }
    }
    $errors = New-Object 'System.Collections.Generic.List[string]'
    foreach ($store in @(Get-RouteStores $state)) {
        try {
            foreach ($route in @(Get-OurRoutes $adapter $state $store)) { Remove-OwnedRoute $adapter $route $store }
        } catch { $errors.Add($store + ' 路由：' + $_.Exception.Message) }
    }
    try { Set-IPv4Dns $adapter $state.Dns } catch { $errors.Add('DNS：' + $_.Exception.Message) }
    try { if ((Get-IPv6Enabled $adapter) -ne [bool]$state.IPv6Enabled) { Set-IPv6Enabled $adapter ([bool]$state.IPv6Enabled) } }
    catch { $errors.Add('IPv6：' + $_.Exception.Message) }
    try { Clear-DnsClientCache } catch { }
    if ($errors.Count -gt 0) { throw ('部分还原未完成，备份已保留，可再次点击还原。' + ($errors -join '；')) }
    foreach ($store in @(Get-RouteStores $state)) {
        if (@(Get-OurRoutes $adapter $state $store).Count -ne 0) { throw "$store 中的代理路由仍存在，备份已保留，请再次还原。" }
    }
    $dnsNow = Get-DnsSnapshot $adapter
    if ([bool]$dnsNow.Automatic -ne [bool]$state.Dns.Automatic -or
        ((@($dnsNow.Servers) -join ',') -ne (@($state.Dns.Servers) -join ','))) { throw 'DNS 还原校验未通过，备份已保留。' }
    if ((Get-IPv6Enabled $adapter) -ne [bool]$state.IPv6Enabled) { throw 'IPv6 还原校验未通过，备份已保留。' }
    Remove-Item -LiteralPath $script:StateFile -Force
    return '已还原切换前的上网路径、DNS 和 IPv6 设置。IPv4 地址始终由 DHCP 管理。'
}

function Enable-Proxy([string]$Id) {
    Assert-OwnerAlive
    $state = Read-State
    if ($null -ne $state) { throw '已有切换备份，请先点击一键还原，再重新代理。' }
    $adapter = Get-AdapterById $Id
    $plan = Assert-CanSwitch $adapter
    $state = [pscustomobject]@{
        Schema=2; RoutePrefixes=$script:Prefixes; AdapterId=([string]$adapter.InterfaceGuid).Trim('{}'); AdapterName=[string]$adapter.Name
        Gateway=$plan.Gateway; Address=$plan.Address; Started=(Get-Date).ToString('o')
        OwnerProcessId=$OwnerProcessId; OwnerStartTicks=$OwnerStartTicks
        Dns=(Get-DnsSnapshot $adapter); IPv6Enabled=(Get-IPv6Enabled $adapter)
        DefaultRoutes=@(Get-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 | Select-Object NextHop,RouteMetric)
    }
    Assert-OwnerAlive
    Write-State $state
    try {
        # The original DHCP address/default route are never removed. More specific
        # routes override only public IPv4 routing; connected LAN routes still win.
        # Schema 2 saves routes in both stores, matching the persistent DNS setting.
        # IPv6 is left unchanged.
        # Binding changes may briefly cycle the interface. Wait for the DHCP lease.
        $ready = $false
        for ($n=0; $n -lt 20; $n++) {
            try { $null = Get-Plan (Get-Addresses $adapter) $state.Gateway; $ready=$true; break } catch { }
            Start-Sleep -Milliseconds 500
        }
        if (-not $ready) { throw '切换期间网卡没有重新获得地址。' }
        Set-IPv4Dns $adapter ([pscustomobject]@{Automatic=$false; Servers=@($plan.Gateway)})
        Ensure-ProxyRoutes $adapter $state
        Clear-DnsClientCache
        foreach ($store in @(Get-RouteStores $state)) {
            if (@(Get-OurRoutes $adapter $state $store).Count -ne 2) { throw "$store 代理路由校验失败。" }
        }
        $dns = @(Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 | ForEach-Object { $_.ServerAddresses })
        if ($dns.Count -ne 1 -or $dns[0] -ne $plan.Gateway) { throw 'DNS 设置校验失败。' }
        try { Resolve-DnsName example.com -Server $plan.Gateway -Type A -DnsOnly -QuickTimeout -ErrorAction Stop | Out-Null }
        catch { throw '切换后的 DNS 检查失败。' }
        return "代理已开启并保存：重启电脑或退出程序后仍经 $($plan.Gateway) 分流，直到点击「恢复自动」。IPv4 继续自动获取。"
    } catch {
        $cause = $_.Exception.Message
        try { $null = Restore-Network; throw "切换失败，已自动还原。原因：$cause" }
        catch {
            if (Test-Path -LiteralPath $script:StateFile) { throw "切换失败：$cause。自动还原未完成，请点击一键还原。$($_.Exception.Message)" }
            throw
        }
    }
}

function Repair-Network {
    $state = Read-State
    if (-not $state) { return '' }
    if ($state.RestorePending) { return '上次还原尚未完成，已禁止重新添加代理路由。请点击「恢复自动」重试。' }
    if ($state.Schema -ne 2) { return '旧版临时配置：请先「恢复自动」，再「切到旁路由」以保存重启后的设置。' }
    $adapter = Get-AdapterById $state.AdapterId
    if ([string]$adapter.Status -ne 'Up') { return '' }
    $addresses = @(Get-Addresses $adapter)
    if (@($addresses | Where-Object { [string]$_.AddressState -eq 'Preferred' -and $_.IPAddress -notlike '169.254.*' }).Count -eq 0) { return '' }
    # Repair is an explicit user action. Check local topology, not the health of
    # the router's web panel/DNS: temporary service failures must not switch modes.
    try { $null = Assert-CanSwitch $adapter $state -SkipConnectivity }
    catch {
        $cause = $_.Exception.Message
        $null = Restore-Network
        return "网络环境发生冲突，已恢复原设置：$cause"
    }
    $routes = @(Get-OurRoutes $adapter $state)
    $savedRoutes = @(Get-OurRoutes $adapter $state 'PersistentStore')
    $dns = Get-DnsSnapshot $adapter
    $dnsOk = -not $dns.Automatic -and (@($dns.Servers) -join ',') -eq $state.Gateway
    if ($routes.Count -eq 2 -and $savedRoutes.Count -eq 2 -and $dnsOk) { return '' }
    try {
        Ensure-ProxyRoutes $adapter $state
        if (-not $dnsOk) { Set-IPv4Dns $adapter ([pscustomobject]@{Automatic=$false; Servers=@($state.Gateway)}) }
        $verified = Inspect-Network
        if (-not $verified.Active -or -not $verified.PersistentReady) { throw '修复后的当前/重启路由或 DNS 校验失败。' }
        Clear-DnsClientCache
        return '已按手动请求修复旁路由路由与 DNS。'
    } catch {
        $cause = $_.Exception.Message
        $null = Restore-Network
        throw "手动修复失败，已恢复原设置：$cause"
    }
}

function Inspect-Network {
    $state = Read-State
    $settingsError = ''
    try { $configured = Get-ConfiguredGateway } catch { $configured = ''; $settingsError = $_.Exception.Message }
    $target = if ($state) { [string]$state.Gateway } else { $configured }
    $items = @()
    foreach ($a in @(Get-NetAdapter -Physical | Where-Object { [string]$_.Status -eq 'Up' })) {
        $addresses = @(Get-Addresses $a)
        $v4 = @($addresses | Where-Object { $_.IPAddress -notlike '169.254.*' } | ForEach-Object { [string]$_.IPAddress })
        if ($v4.Count -eq 0) { continue }
        $plan = $null
        $targetError = ''
        try { $plan = Get-Plan $addresses $target } catch { $targetError = $_.Exception.Message }
        $dhcp = [string](Get-NetIPInterface -InterfaceIndex $a.ifIndex -AddressFamily IPv4).Dhcp
        $gw = @(Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.NextHop })
        $dns = @(Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 | ForEach-Object { $_.ServerAddresses })
        $items += [pscustomobject]@{
            Id=([string]$a.InterfaceGuid).Trim('{}'); Name=[string]$a.Name; Address=($v4 -join ', ')
            Dhcp=($dhcp -eq 'Enabled'); Gateway=($gw -join ', '); Dns=($dns -join ', ')
            TargetError=$targetError; Target=$(if ($plan) { $plan.Gateway } else { '' }); IPv6=(Get-IPv6Enabled $a)
        }
    }
    $active=$false
    $persistentReady=$false
    if ($state) {
        try {
            $a = Get-AdapterById $state.AdapterId
            $p = Get-Plan (Get-Addresses $a) $state.Gateway
            $dns = @(Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 | ForEach-Object { $_.ServerAddresses })
            $active = ([string]$a.Status -eq 'Up' -and $p.Gateway -eq $state.Gateway -and
                @(Get-OurRoutes $a $state).Count -eq $(if($state.RoutePrefixes){2}else{1}) -and
                $dns.Count -eq 1 -and $dns[0] -eq $state.Gateway)
            $persistentReady = ($state.Schema -eq 2 -and @(Get-OurRoutes $a $state 'PersistentStore').Count -eq 2)
        } catch { $active=$false }
    }
    return [pscustomobject]@{ ConfiguredGateway=$configured; SettingsError=$settingsError; BackupGateway=$(if($state){$state.Gateway}else{''}); Adapters=@($items); HasBackup=($null -ne $state); Active=$active; PersistentReady=$persistentReady; LegacyState=($null -ne $state -and $state.Schema -eq 1); RestorePending=($null -ne $state -and [bool]$state.RestorePending); BackupAdapter=$(if($state){$state.AdapterName}else{''}) }
}

if ($Mode -eq 'Library') { return }
$operationMutex = $null
$operationLock = $false
try {
    if ($Mode -in @('Proxy','Restore','Repair','SaveSettings')) {
        $operationMutex = New-Object System.Threading.Mutex($false,'Global\MAXsGatewaySwitch-operation-v1')
        try { $operationLock = $operationMutex.WaitOne(65000) }
        catch [System.Threading.AbandonedMutexException] { $operationLock=$true }
        if (-not $operationLock) { throw '另一个网络操作仍在执行，请稍后重试。' }
    }
    $message = switch ($Mode) {
        'SaveSettings' { Save-Settings $Gateway }
        'Proxy' { Enable-Proxy $AdapterId }
        'Restore' { Restore-Network }
        'Repair' { Repair-Network }
        default { '已读取当前网卡；没有修改网络。' }
    }
    [pscustomobject]@{Ok=$true; Message=$message; Data=(Inspect-Network)} | ConvertTo-Json -Depth 8 -Compress
} catch {
    [pscustomobject]@{Ok=$false; Message=$_.Exception.Message; Data=$null} | ConvertTo-Json -Depth 5 -Compress
    exit 1
} finally {
    if ($operationLock) { $operationMutex.ReleaseMutex() }
    if ($operationMutex) { $operationMutex.Dispose() }
}
