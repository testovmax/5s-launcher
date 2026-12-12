# 5s-common.ps1 - shared settings and logic for 5S Launcher.
# Dot-source it:  . "$PSScriptRoot\tools\5s-common.ps1"
#
# Servers live in tools\connections.json (gitignored). The first launch
# imports tools\tunnel.local.cmd once, if the json file is not there yet.

$BaseDir     = Split-Path -Parent $PSScriptRoot
$ToolsDir    = $PSScriptRoot
$TunnelCfg   = "$ToolsDir\tunnel.local.cmd"
$ConfigFile  = "$ToolsDir\connections.json"
$TunnelLog   = "$ToolsDir\tunnel.log"
$TunnelClientLog = "$ToolsDir\tunnel-client.log"
$TunnelWorkerLog = "$ToolsDir\tunnel-worker.log"
$TunnelWorker = "$ToolsDir\start-tunnel.ps1"
$TunnelProcess = "$ToolsDir\tunnel-worker.json"
$TunnelClient  = "$ToolsDir\tunnel-client.json"
$TunnelReady   = "$ToolsDir\tunnel.ready"
$TunnelUserStop = "$ToolsDir\tunnel.userstop"
$GostExe     = "$ToolsDir\gost.exe"
$GostProcess = "$ToolsDir\gost-process.json"
$XrayExe     = "$ToolsDir\xray.exe"
$VlessJson   = "$ToolsDir\vless.json"
$GostLog     = "$ToolsDir\gost.log"
$ProxyBackup = "$ToolsDir\proxy-backup.json"
$ProxySettingsPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$IconFile    = "$ToolsDir\icon-1a.ico"
$LogoFile    = "$ToolsDir\logo.png"
$TunnelPort  = 5555
$BridgePort  = 8118
$Socks5      = "socks5://127.0.0.1:$TunnelPort"

# Site list for smart routing. Re-read every time the proxy is switched on.
$BypassFile = "$ToolsDir\bypass.txt"
$DefaultBypass = @(
    "*.ru"; "*.su"; "*.by"; "*.xn--p1ai"
    "vk.com"; "*.vk.com"; "*.userapi.com"
    "*.yandex.net"; "*.yastatic.net"; "*.yandex.com"
)

# Local network and the machine itself always skip the proxy, so the
# bridge cannot loop back into itself.
$InternalBypass = @("172.20.*"; "localhost"; "127.0.0.1"; "<local>")

function Get-DirectSourceIp {
    # Skip the Clash/VPN tunnel so SSH and VLESS dial the server directly.
    $skip = 'clash|meta|tun|wsl|radmin|vpn|tap|loopback|vethernet|bluetooth|teredo'
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object {
            $_.NextHop -and $_.NextHop -ne '0.0.0.0' -and $_.InterfaceAlias -notmatch $skip
        } |
        Sort-Object RouteMetric, InterfaceMetric |
        Select-Object -First 1
    if (-not $route) { return $null }
    $ip = Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -notlike '198.18.*' -and $_.IPAddress -notlike '198.19.*' } |
        Select-Object -First 1
    if ($ip) { return [string]$ip.IPAddress }
    $null
}

function Read-LogTail([string]$Path, [int]$Lines) {
    if (-not (Test-Path -LiteralPath $Path)) { return "" }
    try { $bytes = [System.IO.File]::ReadAllBytes($Path) } catch [System.IO.IOException] { return "" }
    if ($bytes.Length -eq 0) { return "" }
    $text = $null
    $utf8 = New-Object System.Text.UTF8Encoding $false, $true
    try { $text = $utf8.GetString($bytes) } catch { $text = $null }
    if (-not $text) {
        $text = [System.Text.Encoding]::GetEncoding(866).GetString($bytes)
    }
    $rows = @($text -split "`r?`n" | Where-Object { $_.Trim() })
    if ($rows.Count -eq 0) { return "" }
    $take = $rows | Select-Object -Last $Lines
    ($take -join " | ").Trim()
}

function Test-Listen([int]$Port) {
    $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
    foreach ($ep in $listeners) {
        if ($ep.Port -eq $Port) { return $true }
    }
    $false
}

function Get-Bypass {
    if (Test-Path -LiteralPath $BypassFile) {
        $masks = Get-Content -LiteralPath $BypassFile -Encoding UTF8 |
                 ForEach-Object { $_.Trim() } |
                 Where-Object { $_ -and -not $_.StartsWith("#") }
        if ($masks) { return @($masks) }
    }
    $DefaultBypass
}

function New-ConnObject([string]$Id, [string]$Name, [string]$Target, [string]$Identity, [string]$Protocol = "ssh", [string]$Link = "") {
    $proto = if ($Protocol -eq "vless") { "vless" } else { "ssh" }
    [pscustomobject]@{
        id       = $Id
        name     = $Name
        protocol = $proto
        target   = $Target
        identity = $(if ($Identity) { $Identity } else { "" })
        link     = $(if ($Link) { $Link } else { "" })
    }
}

function Get-VlessEndpoint([string]$Link) {
    $u = $Link.Trim()
    if ($u -match '^vless://[^@\s]+@([^:?/#\s]+):(\d+)') { return "$($Matches[1]):$($Matches[2])" }
    $null
}

# Always a new List. Write-Output -NoEnumerate keeps a 1-item list from
# unrolling into a single object — PowerShell += on those objects merges fields.
function ConvertTo-ConnList($Connections) {
    $items = New-Object System.Collections.Generic.List[object]
    if ($null -ne $Connections) {
        foreach ($c in $Connections) {
            if (-not $c -or -not $c.id) { continue }
            if ([string]$c.id -match '\s') { continue }
            $items.Add((New-ConnObject ([string]$c.id) ([string]$c.name) ([string]$c.target) ([string]$c.identity) ([string]$c.protocol) ([string]$c.link)))
        }
    }
    Write-Output -NoEnumerate $items
}

function Find-Connection($Connections, [string]$Id) {
    if (-not $Id) { return $null }
    foreach ($c in (ConvertTo-ConnList $Connections)) {
        if ($c.id -eq $Id) { return $c }
    }
    $null
}

function Test-HasConnection($Connections, [string]$Id) {
    $null -ne (Find-Connection $Connections $Id)
}

function ConvertTo-JsonArray($Items) {
    $list = ConvertTo-ConnList $Items
    if ($list.Count -eq 0) { return "[]" }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($item in $list) { $parts.Add(($item | ConvertTo-Json -Depth 4 -Compress)) }
    "[" + ($parts -join ",") + "]"
}

function Parse-SshTargetValue([string]$Value) {
    $v = $Value.Trim().Trim('"')
    if (-not $v) { return $null }
    $identity = ""
    if ($v -match '-i\s+"([^"]+)"') {
        $identity = $Matches[1]
        $v = ($v -replace '-i\s+"[^"]+"', "").Trim()
    } elseif ($v -match '-i\s+(\S+)') {
        $identity = $Matches[1]
        $v = ($v -replace '-i\s+\S+', "").Trim()
    }
    $target = @($v -split '\s+' | Where-Object { $_ -and $_ -notlike '-*' } | Select-Object -Last 1)
    if (-not $target -or $target[0] -notmatch '@') { return $null }
    [pscustomobject]@{ target = [string]$target[0]; identity = $identity }
}

function Import-LegacyConnections {
    if (-not (Test-Path -LiteralPath $TunnelCfg)) {
        return [pscustomobject]@{ activeId = $null; connections = @() }
    }
    $lines = @(Get-Content -LiteralPath $TunnelCfg -Encoding UTF8)
    $list = New-Object System.Collections.Generic.List[object]
    $pendingName = $null
    $activeId = $null
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -match '^rem\s+New server:\s*([^,(]+)') {
            $pendingName = $Matches[1].Trim()
            continue
        }
        if ($t -match '^rem\s+Old server\b') {
            $pendingName = "Старый сервер"
            continue
        }
        $commented = $t -match '^rem\s+'
        $body = if ($commented) { ($t -replace '^rem\s+', '').Trim() } else { $t }
        if ($body -notmatch '^set\s+SSH_TARGET\s*=\s*(.*)$') { continue }
        $parsed = Parse-SshTargetValue $Matches[1]
        if (-not $parsed) { $pendingName = $null; continue }
        $id = [guid]::NewGuid().ToString("n").Substring(0, 8)
        $name = $pendingName
        if (-not $name) { $name = ($parsed.target -split '@', 2)[1] }
        $list.Add((New-ConnObject $id $name $parsed.target $parsed.identity))
        if (-not $commented) { $activeId = $id }
        $pendingName = $null
    }
    [pscustomobject]@{ activeId = $activeId; connections = $list }
}

function Write-ConfigFile($Cfg) {
    $conns = ConvertTo-ConnList $Cfg.connections
    $active = [string]$Cfg.activeId
    if ($active -and -not (Test-HasConnection $conns $active)) { $active = "" }
    if (-not $active -and $conns.Count -gt 0) { $active = [string]$conns[0].id }
    $routing = [bool]$Cfg.routing
    $idJson = if ($active) { $active | ConvertTo-Json -Compress } else { "null" }
    $json = @"
{
  "routing": $($routing.ToString().ToLower()),
  "activeId": $idJson,
  "connections": $(ConvertTo-JsonArray $conns)
}
"@
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($ConfigFile, $json.Replace("`n", "`r`n"), $utf8)
    [pscustomobject]@{ routing = $routing; activeId = $(if ($active) { $active } else { $null }); connections = (ConvertTo-ConnList $conns) }
}

function Read-LauncherConfig {
    if (-not (Test-Path -LiteralPath $ConfigFile)) { return $null }
    $raw = [System.IO.File]::ReadAllText($ConfigFile)
    if (-not $raw.Trim()) { return $null }
    $cfg = $raw | ConvertFrom-Json
    $conns = ConvertTo-ConnList $cfg.connections
    $active = [string]$cfg.activeId
    if ($active -and -not (Test-HasConnection $conns $active)) { $active = "" }
    if (-not $active -and $conns.Count -gt 0) { $active = [string]$conns[0].id }
    [pscustomobject]@{
        routing     = [bool]$cfg.routing
        activeId    = $(if ($active) { $active } else { $null })
        connections = $conns
    }
}

function Get-LauncherConfig {
    $cfg = $null
    try { $cfg = Read-LauncherConfig } catch {
        $bak = "$ConfigFile.bak"
        if (Test-Path -LiteralPath $ConfigFile) {
            Move-Item -LiteralPath $ConfigFile -Destination $bak -Force
        }
        $cfg = $null
    }
    if ($cfg) { return $cfg }
    $legacy = Import-LegacyConnections
    $fresh = [pscustomobject]@{
        routing     = $true
        activeId    = $legacy.activeId
        connections = $legacy.connections
    }
    Write-ConfigFile $fresh
}

function Save-LauncherConfig($Cfg) {
    Write-ConfigFile $Cfg
}

function Get-ActiveConnection {
    $cfg = Get-LauncherConfig
    if (-not $cfg.activeId) { return $null }
    Find-Connection $cfg.connections ([string]$cfg.activeId)
}

function Set-ActiveConnection([string]$Id) {
    $cfg = Get-LauncherConfig
    $found = Find-Connection $cfg.connections $Id
    if (-not $found) { return "Подключение не найдено." }
    Save-LauncherConfig ([pscustomobject]@{
        routing     = [bool]$cfg.routing
        activeId    = $Id
        connections = $cfg.connections
    }) | Out-Null
    "Активный сервер: $($found.name)"
}

function Set-RoutingEnabled([bool]$On) {
    $cfg = Get-LauncherConfig
    Save-LauncherConfig ([pscustomobject]@{
        routing     = $On
        activeId    = $cfg.activeId
        connections = $cfg.connections
    }) | Out-Null
}

function Test-ConnectionFields([string]$Name, [string]$Target, [string]$Identity, [string]$Protocol = "ssh", [string]$Link = "") {
    if ([string]::IsNullOrWhiteSpace($Name)) { return "Введите имя подключения." }
    if ($Name -match '[&|<>^%"]') { return "В имени есть недопустимый символ." }
    if ($Protocol -eq "vless") {
        if ($Link.Trim() -notmatch '^vless://') { return "Вставьте ссылку, которая начинается с vless://" }
        if (-not (Get-VlessEndpoint $Link)) { return "В ссылке не найден адрес вида host:port." }
        return $null
    }
    if ($Target -notmatch '^[^@\s]+@[^@\s]+$') { return "Сервер нужен в виде login@host." }
    if ($Target -match '[&|<>^%"]') { return "В адресе есть недопустимый символ." }
    if ($Identity) {
        if ($Identity -match '[&|<>^%"]') { return "В пути к ключу есть недопустимый символ." }
        if (-not (Test-Path -LiteralPath $Identity)) { return "Файл ключа не найден." }
    }
    $null
}

function Add-Connection([string]$Name, [string]$Target, [string]$Identity, [string]$Protocol = "ssh", [string]$Link = "") {
    $err = Test-ConnectionFields $Name $Target $Identity $Protocol $Link
    if ($err) { return $err }
    $cfg = Get-LauncherConfig
    $list = ConvertTo-ConnList $cfg.connections
    $shown = if ($Protocol -eq "vless") { Get-VlessEndpoint $Link } else { $Target.Trim() }
    $item = New-ConnObject ([guid]::NewGuid().ToString("n").Substring(0, 8)) $Name.Trim() $shown $(if ($Identity) { $Identity.Trim() } else { "" }) $Protocol $Link.Trim()
    $list.Add($item)
    $active = if ($cfg.activeId) { [string]$cfg.activeId } else { $item.id }
    Save-LauncherConfig ([pscustomobject]@{
        routing     = [bool]$cfg.routing
        activeId    = $active
        connections = $list
    }) | Out-Null
    $item
}

function Update-Connection([string]$Id, [string]$Name, [string]$Target, [string]$Identity, [string]$Protocol = "ssh", [string]$Link = "") {
    $err = Test-ConnectionFields $Name $Target $Identity $Protocol $Link
    if ($err) { return $err }
    $cfg = Get-LauncherConfig
    $list = New-Object System.Collections.Generic.List[object]
    $found = $false
    $shown = if ($Protocol -eq "vless") { Get-VlessEndpoint $Link } else { $Target.Trim() }
    foreach ($c in (ConvertTo-ConnList $cfg.connections)) {
        if ($c.id -eq $Id) {
            $found = $true
            $list.Add((New-ConnObject $c.id $Name.Trim() $shown $(if ($Identity) { $Identity.Trim() } else { "" }) $Protocol $Link.Trim()))
        } else { $list.Add($c) }
    }
    if (-not $found) { return "Подключение не найдено." }
    Save-LauncherConfig ([pscustomobject]@{
        routing     = [bool]$cfg.routing
        activeId    = $cfg.activeId
        connections = $list
    }) | Out-Null
    "Подключение сохранено."
}

function Remove-Connection([string]$Id) {
    $cfg = Get-LauncherConfig
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($c in (ConvertTo-ConnList $cfg.connections)) {
        if ($c.id -ne $Id) { $list.Add($c) }
    }
    $active = [string]$cfg.activeId
    if ($active -eq $Id) {
        $active = if ($list.Count -gt 0) { [string]$list[0].id } else { "" }
    }
    Save-LauncherConfig ([pscustomobject]@{
        routing     = [bool]$cfg.routing
        activeId    = $(if ($active) { $active } else { $null })
        connections = $list
    }) | Out-Null
    "Подключение удалено."
}

function Save-ProcessIdentity([string]$Path, [System.Diagnostics.Process]$Process) {
    $identity = @{ id = $Process.Id; started = $Process.StartTime.ToUniversalTime().Ticks }
    [System.IO.File]::WriteAllText($Path, ($identity | ConvertTo-Json -Compress))
}

function Get-OwnedProcess([string]$Path) {
    try {
        $identity = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
        $process = Get-Process -Id $identity.id -ErrorAction Stop
        if ($process.StartTime.ToUniversalTime().Ticks -eq $identity.started) { $process }
    } catch {}
}

function Invoke-NetworkChange([scriptblock]$Action, [object[]]$ArgumentList = @()) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $pathBytes = [Text.Encoding]::UTF8.GetBytes($ToolsDir.ToUpperInvariant())
        $mutexName = 'Local\5SLauncher-' + [BitConverter]::ToString($hash.ComputeHash($pathBytes))
    } finally {
        $hash.Dispose()
    }
    $mutex = [Threading.Mutex]::new($false, $mutexName)
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(8000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Другая операция с туннелем или прокси ещё выполняется.' }
        & $Action @ArgumentList
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-ListenerProcessId([int]$Port) {
    $endpoint = "127.0.0.1:$Port"
    foreach ($line in @(netstat.exe -ano -p tcp)) {
        $fields = $line.Trim() -split '\s+'
        # A listening socket has no remote endpoint. Avoid localized state names.
        if ($fields.Count -eq 5 -and $fields[1] -eq $endpoint -and $fields[2] -eq '0.0.0.0:0') {
            return [int]$fields[4]
        }
    }
}

function Tunnel-Requested { [bool](Get-OwnedProcess $TunnelProcess) }

function Tunnel-Up {
    if (-not (Test-Path -LiteralPath $TunnelReady) -or -not (Tunnel-Requested)) { return $false }
    $client = Get-OwnedProcess $TunnelClient
    [bool]($client -and (Test-Listen $TunnelPort) -and (Get-ListenerProcessId $TunnelPort) -eq $client.Id)
}

function Gost-Up {
    $process = Get-OwnedProcess $GostProcess
    [bool]($process -and (Test-Listen $BridgePort) -and (Get-ListenerProcessId $BridgePort) -eq $process.Id)
}

function Proxy-On {
    $reg = Get-ItemProperty -LiteralPath $ProxySettingsPath -ErrorAction Stop
    ($reg.ProxyEnable -eq 1) -and ($reg.ProxyServer -eq "127.0.0.1:$BridgePort")
}

function ProxyPair-On { (Gost-Up) -and (Proxy-On) }

function Send-SystemProxyChanged {
    if (-not ("PInvoke.WinINet" -as [type])) {
        $sig = '[DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Auto)] public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);'
        Add-Type -MemberDefinition $sig -Name WinINet -Namespace PInvoke | Out-Null
    }
    [PInvoke.WinINet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0) | Out-Null
    [PInvoke.WinINet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0) | Out-Null
}

function Restore-SystemProxy($Settings) {
    $current = Get-ItemProperty -LiteralPath $ProxySettingsPath -ErrorAction Stop
    foreach ($name in 'ProxyEnable', 'ProxyServer', 'ProxyOverride') {
        if ($null -ne $Settings.$name) {
            Set-ItemProperty -LiteralPath $ProxySettingsPath -Name $name -Value $Settings.$name -ErrorAction Stop
        } elseif ($current.PSObject.Properties[$name]) {
            Remove-ItemProperty -LiteralPath $ProxySettingsPath -Name $name -ErrorAction Stop
        }
    }
}

function Set-SystemProxy([bool]$On, [bool]$Routing) {
    $current = Get-ItemProperty -LiteralPath $ProxySettingsPath -ErrorAction Stop
    if (-not $On) {
        if ($current.ProxyServer -eq "127.0.0.1:$BridgePort") {
            if (Test-Path -LiteralPath $ProxyBackup) {
                Restore-SystemProxy ([System.IO.File]::ReadAllText($ProxyBackup) | ConvertFrom-Json)
            } else {
                Set-ItemProperty -LiteralPath $ProxySettingsPath -Name ProxyEnable -Value 0 -ErrorAction Stop
            }
            Send-SystemProxyChanged
        }
        Remove-Item -LiteralPath $ProxyBackup -Force -ErrorAction SilentlyContinue
        return
    }

    $previous = $current | Select-Object ProxyEnable, ProxyServer, ProxyOverride
    if (-not (Proxy-On)) {
        [System.IO.File]::WriteAllText($ProxyBackup, ($previous | ConvertTo-Json -Compress))
    }
    $masks = @($InternalBypass)
    if ($Routing) { $masks = @(@(Get-Bypass) + $masks) }
    try {
        Set-ItemProperty -LiteralPath $ProxySettingsPath -Name ProxyServer -Value "127.0.0.1:$BridgePort" -ErrorAction Stop
        Set-ItemProperty -LiteralPath $ProxySettingsPath -Name ProxyOverride -Value (($masks | Select-Object -Unique) -join ';') -ErrorAction Stop
        Set-ItemProperty -LiteralPath $ProxySettingsPath -Name ProxyEnable -Value 1 -ErrorAction Stop
    } catch {
        Restore-SystemProxy $previous
        throw
    }
    Send-SystemProxyChanged
}

function Start-Tunnel {
    $conn = Get-ActiveConnection
    if (-not $conn) { return "Нет сервера. Добавьте подключение в пульте." }
    if (Tunnel-Requested) { return "Туннель уже запущен или подключается." }
    if ($conn.protocol -eq 'vless') {
        if (-not (Test-Path -LiteralPath $XrayExe)) { return "Не найден tools\xray.exe." }
        if (-not (Get-VlessEndpoint $conn.link)) { return "Ссылка vless:// неполная." }
    } elseif (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        return "Не найден клиент OpenSSH (ssh.exe)."
    } elseif ($conn.identity -and -not (Test-Path -LiteralPath $conn.identity -PathType Leaf)) {
        return "Ключ не найден: $($conn.identity)"
    }
    Stop-TunnelLoop
    if (Test-Listen $TunnelPort) { return "Порт $TunnelPort занят другим процессом." }
    Remove-Item -LiteralPath $TunnelUserStop,$TunnelLog,$TunnelClientLog -Force -ErrorAction SilentlyContinue
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$TunnelWorker`"" `
        -WorkingDirectory $ToolsDir -WindowStyle Hidden -RedirectStandardError $TunnelWorkerLog -PassThru -ErrorAction Stop
    try {
        Save-ProcessIdentity $TunnelProcess $proc
    } catch {
        Stop-Process -InputObject $proc -Force -ErrorAction SilentlyContinue
        throw
    }
    "Подключение к $($conn.name). При сбое туннель попробует подключиться снова."
}

function Wait-Tunnel {
    $until = [DateTime]::UtcNow.AddSeconds(20)
    while (Tunnel-Requested) {
        if (Tunnel-Up) { return $true }
        if ([DateTime]::UtcNow -ge $until) { break }
        Start-Sleep -Milliseconds 250
    }
    $false
}

function Stop-ClaudeApp {
    # Desktop app from the WindowsApps package. The claude.exe CLI keeps a
    # readable path outside that package and is not closed.
    # Packaged processes often hide ExecutablePath; a blank path on Claude.exe
    # or cowork-svc.exe is still the desktop app.
    $ids = New-Object System.Collections.Generic.List[int]
    Get-CimInstance Win32_Process -Filter "Name='Claude.exe' OR Name='cowork-svc.exe'" -ErrorAction SilentlyContinue |
        ForEach-Object {
            $path = [string]$_.ExecutablePath
            $desktop = $path -like "*\WindowsApps\Claude_*\*"
            $hidden = -not $path
            $cli = $path -and -not $desktop
            if ($cli) { return }
            if ($desktop -or $hidden) { [void]$ids.Add([int]$_.ProcessId) }
        }
    if ($ids.Count -eq 0) { return $null }
    foreach ($procId in ($ids | Select-Object -Unique)) {
        & taskkill.exe /PID $procId /T /F 2>$null | Out-Null
    }
    "Туннель упал. Приложение Claude закрыто."
}

function Stop-TunnelLoop {
    $worker = Get-OwnedProcess $TunnelProcess
    if ($worker) {
        [System.IO.File]::WriteAllText($TunnelUserStop, '1')
        if (-not $worker.WaitForExit(2500)) {
            Stop-Process -InputObject $worker -Force -ErrorAction Stop
            $worker.WaitForExit()
        }
    }
    $client = Get-OwnedProcess $TunnelClient
    if ($client) {
        Stop-Process -InputObject $client -Force -ErrorAction Stop
        $client.WaitForExit()
    }
    Remove-Item -LiteralPath $TunnelProcess,$TunnelClient,$TunnelReady -Force -ErrorAction SilentlyContinue
}

function Stop-Tunnel {
    $proxy = Stop-ProxyPair
    Stop-TunnelLoop
    "$proxy Туннель остановлен."
}

function Switch-Tunnel {
    Stop-TunnelLoop
    $started = Start-Tunnel
    if (-not (Tunnel-Requested)) { return "$started $(Stop-ProxyPair)" }
    $started
}

function Start-Gost {
    if (-not (Test-Path -LiteralPath $GostExe)) { return "Не найден $GostExe." }
    if (Gost-Up) { return "Мост gost уже запущен." }
    if (Test-Listen $BridgePort) { return "Порт $BridgePort занят другим процессом." }
    Remove-Item -LiteralPath $GostLog -ErrorAction SilentlyContinue
    try {
        $process = Start-Process -FilePath $GostExe -ArgumentList @("-L", "http://127.0.0.1:$BridgePort", "-F", $Socks5) `
            -WorkingDirectory $ToolsDir -WindowStyle Hidden -RedirectStandardError $GostLog -PassThru -ErrorAction Stop
        Save-ProcessIdentity $GostProcess $process
        $until = [DateTime]::UtcNow.AddSeconds(4)
        do {
            if (Gost-Up) { return "Мост gost запущен (127.0.0.1:$BridgePort)." }
            if ($process.WaitForExit(100)) { break }
        } while ([DateTime]::UtcNow -lt $until)
    } catch {
        if ($process) { Stop-Process -InputObject $process -Force -ErrorAction SilentlyContinue }
        return "Ошибка запуска gost: $($_.Exception.Message)"
    }
    Stop-Gost | Out-Null
    $tail = ""
    if (Test-Path -LiteralPath $GostLog) {
        $tail = Read-LogTail $GostLog 3
    }
    if (-not $tail) { $tail = "лог пуст" }
    "gost не запустился ($tail)."
}

function Stop-Gost {
    $process = Get-OwnedProcess $GostProcess
    if ($process) {
        Stop-Process -InputObject $process -Force -ErrorAction Stop
        if (-not $process.WaitForExit(2000)) { throw "Мост gost ещё работает." }
    }
    Remove-Item -LiteralPath $GostProcess -Force -ErrorAction SilentlyContinue
    "Мост gost остановлен."
}

function Start-ProxyPair {
    param([bool]$Routing = $true)
    if (-not (Tunnel-Up)) { return "Сначала запустите туннель — без него прокси некуда вести." }
    $msgs = New-Object System.Collections.Generic.List[string]
    $hadBridge = Gost-Up
    $bridge = Start-Gost
    if ($bridge -ne "Мост gost уже запущен.") { $msgs.Add($bridge) }
    if (-not (Gost-Up)) { return ($msgs -join " ") }
    try { Set-SystemProxy $true $Routing } catch {
        if (-not $hadBridge) { Stop-Gost | Out-Null }
        throw
    }
    $mode = if ($Routing) { "исключения из списка включены" } else { "весь внешний трафик через прокси" }
    $msgs.Add("Прокси включён -> 127.0.0.1:${BridgePort} ($mode).")
    $msgs -join " "
}

function Stop-ProxyPair {
    Set-SystemProxy $false $false
    $bridge = Stop-Gost
    "Системный прокси выключен. $bridge"
}

function Apply-Routing {
    $cfg = Get-LauncherConfig
    if (-not (Proxy-On)) { return "Настройка сохранена. Применится при включении прокси." }
    Set-SystemProxy $true ([bool]$cfg.routing)
    if ($cfg.routing) { "Маршрутизация включена: сайты из списка идут напрямую." }
    else { "Маршрутизация выключена: внешние сайты идут через прокси." }
}
