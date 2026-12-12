# proxy-smart.ps1 - turn the proxy pair on or off from the command line.
# ON  waits for the selected tunnel, then starts gost and the system proxy.
# OFF turns the system proxy off and stops gost. The tunnel stays up.
# Routing follows tools\connections.json (the checkbox in the launcher).
#
#   powershell -ExecutionPolicy Bypass -File tools\proxy-smart.ps1
#   powershell -ExecutionPolicy Bypass -File tools\proxy-smart.ps1 -Off

param([switch]$Off)

. "$PSScriptRoot\5s-common.ps1"

$ErrorActionPreference = "Stop"

if ($Off) {
    Write-Host (Invoke-NetworkChange { Stop-ProxyPair })
    exit 0
}

if (-not (Tunnel-Up)) {
    $start = Invoke-NetworkChange { if (-not (Tunnel-Requested)) { Start-Tunnel } }
    if ($start) { Write-Host $start }
    if (-not (Wait-Tunnel)) {
        Write-Host (Read-LogTail $TunnelLog 1)
        Write-Host (Read-LogTail $TunnelClientLog 2)
        if (-not (Tunnel-Requested)) { Write-Host (Read-LogTail $TunnelWorkerLog 2) }
        exit 1
    }
}

$enabled = Invoke-NetworkChange {
    $cfg = Get-LauncherConfig
    Write-Host (Start-ProxyPair -Routing ([bool]$cfg.routing))
    ProxyPair-On
}
if (-not $enabled) { exit 1 }
