$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\5s-common.ps1"
. "$PSScriptRoot\vless-config.ps1"

function Test-Upstream([string]$Server, [int]$Port, [string]$BindAddress) {
    $socket = [System.Net.Sockets.TcpClient]::new()
    try {
        if ($BindAddress) {
            $socket.Client.Bind([System.Net.IPEndPoint]::new([ipaddress]$BindAddress, 0))
        }
        $connect = $socket.ConnectAsync($Server, $Port)
        $connect.Wait(1200) -and $socket.Connected
    } catch {
        $false
    } finally {
        $socket.Dispose()
    }
}

$conn = Get-ActiveConnection
if (-not $conn) { exit 1 }
$vless = $conn.protocol -eq 'vless'
$server = ($conn.target -split '@', 2)[-1]
if ($vless) {
    $endpoint = Get-VlessEndpoint $conn.link
    if (-not $endpoint) { exit 1 }
    $server, $port = $endpoint -split ':', 2
}

while (-not (Test-Path -LiteralPath $TunnelUserStop)) {
    $client = $null
    $wasReady = $false
    $reason = ''
    try {
        $bindAddress = if ($server -notmatch '^(localhost|127\..+|\[?::1\]?)$') { Get-DirectSourceIp }
        if ($vless) {
            Write-XrayConfig $conn.link $bindAddress
            $program = $XrayExe
            $arguments = @('run', '-c', ('"{0}"' -f $VlessJson))
        } else {
            $program = (Get-Command ssh.exe -ErrorAction Stop).Source
            $arguments = @('-D', "127.0.0.1:$TunnelPort", '-N', '-C', '-o', 'BatchMode=yes',
                '-o', 'ExitOnForwardFailure=yes', '-o', 'ConnectTimeout=10',
                '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=3')
            if ($bindAddress) { $arguments += @('-b', $bindAddress) }
            if ($conn.identity) { $arguments += @('-i', ('"{0}"' -f $conn.identity), '-o', 'IdentitiesOnly=yes') }
            $arguments += @('--', ('"{0}"' -f $conn.target))
        }
        $client = Start-Process -FilePath $program -ArgumentList $arguments -WorkingDirectory $ToolsDir `
            -WindowStyle Hidden -RedirectStandardError $TunnelClientLog -PassThru -ErrorAction Stop
        Save-ProcessIdentity $TunnelClient $client
        $startDeadline = [DateTime]::UtcNow.AddSeconds(15)
        $probeAfter = [DateTime]::MinValue
        $failures = 0
        while (-not $client.WaitForExit(250) -and -not (Test-Path -LiteralPath $TunnelUserStop)) {
            if ([DateTime]::UtcNow -lt $probeAfter) { continue }
            $probeAfter = [DateTime]::UtcNow.AddSeconds(2)
            if (-not $wasReady -and ((Get-ListenerProcessId $TunnelPort) -ne $client.Id)) {
                if ([DateTime]::UtcNow -ge $startDeadline) { throw 'Local SOCKS listener did not start.' }
                continue
            }
            if ($vless -and -not (Test-Upstream $server ([int]$port) $bindAddress)) {
                $failures++
                if ($failures -ge 3) { throw 'VLESS server TCP endpoint is unreachable.' }
                continue
            }
            $failures = 0
            if (-not $wasReady) {
                Remove-Item -LiteralPath $TunnelLog -Force -ErrorAction SilentlyContinue
                [System.IO.File]::WriteAllText($TunnelReady, '1')
                $wasReady = $true
            }
        }
        if ($client.HasExited) { $reason = "Tunnel client exited (code $($client.ExitCode))." }
    } catch {
        $reason = $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $TunnelReady -Force -ErrorAction SilentlyContinue
        if ($client -and -not $client.HasExited) {
            Stop-Process -InputObject $client -Force -ErrorAction SilentlyContinue
            $client.WaitForExit()
        }
        Remove-Item -LiteralPath $TunnelClient -Force -ErrorAction SilentlyContinue
    }

    if (Test-Path -LiteralPath $TunnelUserStop) { break }
    if ($reason) { [System.IO.File]::WriteAllText($TunnelLog, $reason) }
    if ($wasReady) {
        try { Stop-ClaudeApp | Out-Null } catch { Write-Warning $_.Exception.Message }
    }
    for ($tick = 0; $tick -lt 20 -and -not (Test-Path -LiteralPath $TunnelUserStop); $tick++) {
        Start-Sleep -Milliseconds 250
    }
}
