# Exercise the WPF click handlers and the actual mutex without starting services.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
$root = Split-Path -Parent $PSScriptRoot
. "$root\tools\5s-common.ps1"
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile("$root\5s-launcher.ps1", [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw $errors[0] }
$dispatcher = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-LauncherAction' }, $true)
. ([scriptblock]::Create($dispatcher.Extent.Text))

$window = [pscustomobject]@{ Cursor = $null }
$BtnTunnel = [Windows.Controls.Button]::new()
$BtnProxy = [Windows.Controls.Button]::new()
foreach ($button in 'BtnTunnel','BtnProxy') {
    $handler = $ast.Find({ param($node) $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Value -eq 'Add_Click' -and $node.Expression.VariablePath.UserPath -eq $button }, $true)
    . ([scriptblock]::Create($handler.Extent.Text))
}
function Log($Message) { $script:lastMessage = $Message }
function Refresh-Status {}
function Tunnel-Requested { $script:enabled }
function Test-ProxyStop { $script:enabled }
function Start-Tunnel { 'start-tunnel' }
function Stop-Tunnel { 'stop-tunnel' }
function Get-LauncherConfig { @{ routing = $true } }
function Start-ProxyPair([bool]$Routing) { if ($Routing) { 'start-proxy' } }
function Stop-ProxyPair { 'stop-proxy' }
function Switch-Tunnel { 'switch-tunnel' }
function Apply-Routing { 'apply-routing' }

foreach ($expected in 'start-tunnel','stop-tunnel','start-proxy','stop-proxy','switch-tunnel','apply-routing') {
    $script:enabled = $expected.StartsWith('stop')
    $script:lastMessage = ''
    if ($expected -in 'switch-tunnel','apply-routing') {
        Invoke-LauncherAction $expected
    } else {
        $control = if ($expected.EndsWith('tunnel')) { $BtnTunnel } else { $BtnProxy }
        $control.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
    }
    if ($lastMessage -ne $expected) { throw "Expected $expected, got $lastMessage" }
    Write-Host "PASS $expected"
}
