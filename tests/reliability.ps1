# Windows integration test using local Xray, gost and an isolated registry key.
$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools'
$id = [guid]::NewGuid().ToString('N')
$fixture = Join-Path $PSScriptRoot ".5S test $id"
$registry = "HKCU:\Software\5SLauncher-Test-$id"
$desktopStops = Join-Path $fixture 'claude-stops.txt'
$upstream = $null
$httpJob = $null
$foreign = $null

function New-LoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}

function Assert-True($Result, [string]$Message) {
    if (-not $Result) { throw $Message }
    Write-Host "PASS $Message"
}

function Wait-Until([scriptblock]$Condition, [int]$Seconds = 18) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        if (& $Condition) { return $true }
        Start-Sleep -Milliseconds 150
    } while ([DateTime]::UtcNow -lt $deadline)
    $false
}

function Start-Upstream {
    Start-Process -FilePath $XrayExe -ArgumentList "run -c `"$fixture\server.json`"" `
        -WorkingDirectory $fixture -WindowStyle Hidden -PassThru
}

function Read-ThroughProxy([string]$Path = '/') {
    & curl.exe --silent --max-time 4 --noproxy never.invalid --proxytunnel --proxy "http://127.0.0.1:$BridgePort" "http://127.0.0.1:$httpPort$Path"
}

try {
    foreach ($name in 'xray.exe', 'gost.exe') {
        if (-not (Test-Path -LiteralPath (Join-Path $source $name))) { throw "Missing tools/$name" }
    }
    $null = New-Item -ItemType Directory -Path $fixture
    $null = New-Item -Path $registry
    Copy-Item -LiteralPath (Join-Path $source 'start-tunnel.ps1'),(Join-Path $source 'vless-config.ps1'),
        (Join-Path $source 'proxy-smart.ps1'),(Join-Path $source 'bypass.txt'),(Join-Path $source 'xray.exe'),
        (Join-Path $source 'gost.exe') -Destination $fixture
    $ports = @(1..4 | ForEach-Object { New-LoopbackPort })
    if (($ports | Select-Object -Unique).Count -ne 4) { throw 'Fixture ports collided. Run the test again.' }
    $tunnelTestPort, $bridgeTestPort, $serverPort, $httpPort = $ports
    $common = Get-Content -LiteralPath (Join-Path $source '5s-common.ps1') -Encoding UTF8 -Raw
    $common = $common -replace '(?m)^\$TunnelPort\s*= 5555\r?$', ('$TunnelPort = ' + $tunnelTestPort)
    $common = $common -replace '(?m)^\$BridgePort\s*= 8118\r?$', ('$BridgePort = ' + $bridgeTestPort)
    # Redirect side effects for each PowerShell process, including the worker and CLI.
    $common += @"

`$ProxySettingsPath = '$registry'
function Send-SystemProxyChanged {}
function Stop-ClaudeApp { Add-Content -LiteralPath '$desktopStops' -Value 'called' }
"@
    # Windows PowerShell 5.1 will also load this copy.
    [IO.File]::WriteAllText("$fixture\5s-common.ps1", $common, [Text.UTF8Encoding]::new($true))
    . "$fixture\5s-common.ps1"
    if ($TunnelPort -ne $tunnelTestPort -or $BridgePort -ne $bridgeTestPort) { throw 'Test ports were not set.' }
    $token = [guid]::NewGuid().ToString()
    $connection = Add-Connection 'VLESS loopback' '' '' vless "vless://$token@127.0.0.1:$serverPort"
    if ($connection -is [string]) { throw $connection }
    $serverConfig = @{
        log = @{ loglevel = 'debug'; error = "$fixture\server.log"; access = 'none' }
        inbounds = @(@{ listen = '127.0.0.1'; port = $serverPort; protocol = 'vless'
            settings = @{ decryption = 'none'; clients = @(@{ id = $token }) } })
        outbounds = @(@{ protocol = 'freedom'; settings = @{
            finalRules = @(@{ action = 'allow'; network = 'tcp'; ip = @('127.0.0.1/32'); port = "$httpPort" },
                @{ action = 'block'; network = 'tcp,udp' })
        } })
    } | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText("$fixture\server.json", $serverConfig)

    $httpJob = Start-Job -ArgumentList $httpPort -ScriptBlock {
        param($Port)
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
        $listener.Start()
        try {
            while ($true) {
                if (-not $listener.Pending()) {
                    Start-Sleep -Milliseconds 50
                    continue
                }
                $connection = $listener.AcceptTcpClient()
                try {
                    $stream = $connection.GetStream()
                    $stream.ReadTimeout = 3000
                    $reader = [IO.StreamReader]::new($stream)
                    $request = $reader.ReadLine()
                    if ($request) {
                        if ($request -like 'GET /slow *') {
                            Start-Sleep -Milliseconds 1500
                        }
                        $response = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 9`r`nConnection: close`r`n`r`n5s-online")
                        $stream.Write($response, 0, $response.Length)
                    }
                } catch {} finally { $connection.Dispose() }
            }
        } finally { $listener.Stop() }
    }

    Set-ItemProperty -LiteralPath $registry -Name ProxyEnable -Value 1
    Set-ItemProperty -LiteralPath $registry -Name ProxyServer -Value '127.0.0.1:19001'
    Set-ItemProperty -LiteralPath $registry -Name ProxyOverride -Value 'existing.example'
    $start = Start-Tunnel
    Assert-True (Tunnel-Requested) "Tunnel worker started: $start"
    Assert-True (Wait-Until { (Read-LogTail $TunnelLog 1) -like '*unreachable*' }) 'Unavailable server marks the tunnel down'
    Assert-True ((Tunnel-Requested) -and -not (Tunnel-Up)) 'Initial failure keeps automatic retries active'
    Assert-True (-not (Test-Path -LiteralPath $desktopStops)) 'Initial connection failure leaves Claude open'
    $null = Start-ProxyPair
    Assert-True (-not (Gost-Up) -and -not (Proxy-On)) 'Proxy stays off before the tunnel is ready'

    $upstream = Start-Upstream
    Assert-True (Wait-Until { Test-Listen $serverPort } 8) 'Local VLESS test server is listening'
    Assert-True (Wait-Until { Tunnel-Up }) 'Tunnel connects automatically when the server becomes available'
    $null = Start-ProxyPair -Routing $false
    Assert-True (ProxyPair-On) 'gost and the test system proxy are enabled together'
    Assert-True (Wait-Until { (Read-ThroughProxy) -eq '5s-online' }) 'HTTP travels through real gost, SOCKS and VLESS'
    Assert-True ((Get-ItemProperty -LiteralPath $registry).ProxyOverride -eq ($InternalBypass -join ';')) 'Routing off still bypasses local addresses'
    Set-RoutingEnabled $true
    $null = Apply-Routing
    Assert-True ((Get-ItemProperty -LiteralPath $registry).ProxyOverride -like '*.ru*') 'Routing on applies the bypass list'

    $clientBefore = (Get-OwnedProcess $TunnelClient).Id
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    Assert-True ((Read-ThroughProxy '/slow') -eq '5s-online' -and $elapsed.ElapsedMilliseconds -ge 1400) 'A delayed HTTP response still travels through the full proxy stack'
    Assert-True ((Get-OwnedProcess $TunnelClient).Id -eq $clientBefore) 'A slow response does not trigger a tunnel restart'
    Stop-Process -InputObject $upstream -Force
    $upstream.WaitForExit()
    Start-Sleep -Milliseconds 2300
    $upstream = Start-Upstream
    Assert-True (Wait-Until { (Read-ThroughProxy) -eq '5s-online' }) 'Traffic recovers after a brief interruption'
    Assert-True (((Get-OwnedProcess $TunnelClient).Id -eq $clientBefore) -and -not (Test-Path -LiteralPath $desktopStops)) 'Brief interruption keeps the VLESS client and Claude running'

    Stop-Process -InputObject $upstream -Force
    $upstream.WaitForExit()
    $upstream = $null
    Assert-True (Wait-Until { -not (Tunnel-Up) -and (Test-Path -LiteralPath $desktopStops) }) 'Sustained upstream loss marks the tunnel down and requests one Claude shutdown'
    Assert-True (ProxyPair-On) 'The proxy stays configured during reconnects'
    Assert-True ((Read-ThroughProxy) -ne '5s-online') 'Requests through the proxy fail while the upstream is down'
    $upstream = Start-Upstream
    Assert-True (Wait-Until { (Tunnel-Up) -and (Read-ThroughProxy) -eq '5s-online' }) 'End-to-end traffic resumes after sustained upstream loss'
    Assert-True ((@(Get-Content -LiteralPath $desktopStops)).Count -eq 1) 'Retry attempts do not repeatedly request Claude shutdown'

    Stop-Process -InputObject (Get-OwnedProcess $TunnelClient) -Force
    Assert-True (Wait-Until { -not (Tunnel-Up) }) 'Tunnel process crash is detected'
    Assert-True (Wait-Until { (Tunnel-Up) -and (Read-ThroughProxy) -eq '5s-online' }) 'Tunnel process restarts and restores traffic'

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$fixture\proxy-smart.ps1" -Off
    Assert-True (($LASTEXITCODE -eq 0) -and (Tunnel-Up) -and -not (Gost-Up) -and -not (Proxy-On)) 'CLI -Off stops gost and the proxy while keeping the tunnel'
    $restored = Get-ItemProperty -LiteralPath $registry
    Assert-True ($restored.ProxyEnable -eq 1 -and $restored.ProxyServer -eq '127.0.0.1:19001' -and $restored.ProxyOverride -eq 'existing.example') 'Turning off restores the previous system proxy values'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$fixture\proxy-smart.ps1"
    Assert-True (($LASTEXITCODE -eq 0) -and (ProxyPair-On)) 'CLI enables the system proxy and gost again'
    $gost = Get-OwnedProcess $GostProcess
    Stop-Process -InputObject $gost -Force
    $gost.WaitForExit()
    Assert-True ((Proxy-On) -and -not (Gost-Up)) 'gost crash leaves a detectable partial proxy state'
    $null = Start-ProxyPair
    Assert-True ((ProxyPair-On) -and (Read-ThroughProxy) -eq '5s-online') 'Enabling proxy again repairs a crashed gost bridge'
    $secondProfile = Add-Connection 'Second VLESS profile' '' '' vless $connection.link
    $null = Set-ActiveConnection $secondProfile.id
    $bridgeBefore = (Get-OwnedProcess $GostProcess).Id
    $null = Invoke-NetworkChange { Switch-Tunnel }
    Assert-True (Wait-Until { (Tunnel-Up) -and (Read-ThroughProxy) -eq '5s-online' }) 'Switching profiles brings up the new tunnel'
    Assert-True (((Get-OwnedProcess $GostProcess).Id -eq $bridgeBefore) -and (ProxyPair-On)) 'Switching profiles keeps the running bridge and proxy settings'
    $count = @(Get-Content -LiteralPath $desktopStops).Count
    $null = Stop-Tunnel
    Assert-True (-not (Tunnel-Requested) -and -not (Tunnel-Up) -and -not (Gost-Up) -and -not (Proxy-On)) 'Manual tunnel stop shuts down all launcher components'
    Assert-True ((@(Get-Content -LiteralPath $desktopStops)).Count -eq $count) 'Manual stop leaves Claude open'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$fixture\proxy-smart.ps1"
    Assert-True (($LASTEXITCODE -eq 0) -and (Tunnel-Up) -and (ProxyPair-On)) 'CLI waits for the tunnel on a cold start before enabling proxy'
    $null = Stop-Tunnel

    $foreign = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $TunnelPort)
    $foreign.Start()
    [IO.File]::WriteAllText($TunnelClient, (@{id = $PID; started = 1} | ConvertTo-Json))
    Assert-True (-not (Tunnel-Up) -and -not (Get-OwnedProcess $TunnelClient)) 'Foreign listeners and reused process IDs are not treated as owned'
    $null = Start-Tunnel
    $null = Stop-Tunnel
    Assert-True ($foreign.Server.IsBound -and -not (Tunnel-Requested)) 'Port conflict does not start a second tunnel or stop the foreign listener'
    $foreign.Stop()
    $foreign = $null

    if ((Get-Command ssh.exe -ErrorAction SilentlyContinue) -and -not (Test-Listen 22)) {
        $foreign = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 22)
        $foreign.Start()
        $ssh = Add-Connection 'SSH handshake timeout' 'fixture@127.0.0.1' ''
        $null = Set-ActiveConnection $ssh.id
        $null = Start-Tunnel
        Assert-True (Wait-Until { (Get-OwnedProcess $TunnelClient).ProcessName -eq 'ssh' }) 'The real SSH client starts against the slow loopback peer'
        Assert-True ((Tunnel-Requested) -and -not (Tunnel-Up)) 'A stalled SSH handshake does not mark the tunnel ready'
        Assert-True (Wait-Until { (Read-LogTail $TunnelLog 1) -like '*client exited*' }) 'SSH client exits after a stalled handshake'
        Assert-True ((Tunnel-Requested) -and (Read-LogTail $TunnelClientLog 3) -match 'timed out') 'OpenSSH reports the timeout and automatic retries stay active'
        $null = Stop-Tunnel
        Assert-True (-not (Tunnel-Requested) -and @(Get-Content -LiteralPath $desktopStops).Count -eq $count) 'Stopping SSH retries leaves Claude open'
    } else {
        Write-Host 'SKIP SSH handshake timeout (requires ssh.exe and a free port 22)'
    }
} catch {
    foreach ($log in 'tunnel.log', 'tunnel-client.log', 'tunnel-worker.log', 'xray.log', 'gost.log', 'server.log') {
        if (Test-Path -LiteralPath "$fixture\$log") {
            Write-Host $log
            Get-Content -LiteralPath "$fixture\$log" -Tail 8 | Write-Host
        }
    }
    throw
} finally {
    if ($foreign) { $foreign.Stop() }
    if (Get-Command Stop-TunnelLoop -ErrorAction SilentlyContinue) {
        Stop-TunnelLoop
        Stop-Gost | Out-Null
    }
    if ($upstream -and -not $upstream.HasExited) { Stop-Process -InputObject $upstream -Force }
    if ($httpJob) { Remove-Job -Job $httpJob -Force }
    if (Test-Path -LiteralPath $registry) { Remove-Item -LiteralPath $registry }
    if (Test-Path -LiteralPath $fixture) {
        $resolved = (Resolve-Path -LiteralPath $fixture).ProviderPath
        $expected = Join-Path (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath ".5S test $id"
        if ($resolved -eq $expected) { Remove-Item -LiteralPath $resolved -Recurse -Force }
    }
}
