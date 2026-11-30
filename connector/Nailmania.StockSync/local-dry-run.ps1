[CmdletBinding()]
param(
  [string]$InstallDirectory = "$env:ProgramFiles\Nailmania Stock Sync",
  [string]$DataDirectory = "$env:ProgramData\Nailmania\StockSync",
  [int]$TimeoutSeconds = 90
)

$ErrorActionPreference = 'Stop'
$serviceName = 'NailmaniaStockSync'
$serviceAccount = "NT SERVICE\$serviceName"
$installRoot = [IO.Path]::GetFullPath($InstallDirectory)
$dataRoot = [IO.Path]::GetFullPath($DataDirectory)
$exe = Join-Path $installRoot 'Nailmania.StockSync.exe'
$config = Join-Path $dataRoot 'config.json'
$logDirectory = Join-Path $dataRoot 'logs'
$expectedBinPath = ('"{0}" service --config "{1}"' -f $exe, $config)

if ($TimeoutSeconds -lt 30 -or $TimeoutSeconds -gt 300) {
  throw 'TimeoutSeconds must be between 30 and 300.'
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run local-dry-run.ps1 from an elevated PowerShell window.'
}

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
if (-not $service) { throw "Service $serviceName is not installed." }
if ($service.State -ne 'Stopped') { throw "Service must be stopped; current state is $($service.State)." }
if ($service.StartMode -ne 'Manual') { throw "Service must remain Manual; current mode is $($service.StartMode)." }
if ($service.StartName -ine $serviceAccount) { throw "Unexpected service account: $($service.StartName)" }
if (-not [StringComparer]::OrdinalIgnoreCase.Equals($service.PathName.Trim(), $expectedBinPath)) {
  throw "Unexpected service binary path: $($service.PathName)"
}
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Installed executable is missing: $exe" }
if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { throw "Connector config is missing: $config" }

$startedUtc = [DateTime]::UtcNow
$startOutput = & "$env:SystemRoot\System32\sc.exe" start $serviceName 'local-dry-run' 2>&1
$startExitCode = $LASTEXITCODE
if ($startExitCode -ne 0) {
  throw "Local dry-run service start failed with exit code ${startExitCode}: $($startOutput -join ' ')"
}

$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
do {
  Start-Sleep -Seconds 1
  $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
  if (-not $service) { throw "Service $serviceName disappeared during the local dry-run." }
} while ($service.State -ne 'Stopped' -and (Get-Date) -lt $deadline)

if ($service.State -ne 'Stopped') {
  & "$env:SystemRoot\System32\sc.exe" stop $serviceName | Out-Null
  throw "Local dry-run did not stop within $TimeoutSeconds seconds. A stop was requested."
}
if ($service.StartMode -ne 'Manual') { throw 'Service start mode changed during the local dry-run.' }

if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
  throw "The connector log directory was not created: $logDirectory"
}

$events = [Collections.Generic.List[object]]::new()
foreach ($logFile in @(Get-ChildItem -LiteralPath $logDirectory -Filter 'stocksync-*.log' -File | Sort-Object LastWriteTimeUtc)) {
  foreach ($line in @(Get-Content -LiteralPath $logFile.FullName)) {
    try { $eventRecord = $line | ConvertFrom-Json }
    catch { continue }
    if (-not $eventRecord.timestamp) { continue }
    try { $timestamp = [DateTime]::Parse([string]$eventRecord.timestamp).ToUniversalTime() }
    catch { continue }
    if ($timestamp -ge $startedUtc.AddSeconds(-2)) { $events.Add($eventRecord) }
  }
}

$success = @($events | Where-Object { $_.event -eq 'snapshot.dry_run' })
$failure = @($events | Where-Object { $_.event -eq 'snapshot.failed' })
if ($failure.Count -gt 0) {
  $messages = @($failure | ForEach-Object { [string]$_.message }) -join '; '
  throw "Local dry-run logged snapshot.failed: $messages"
}
if ($success.Count -ne 1) {
  throw "Expected exactly one snapshot.dry_run event; found $($success.Count)."
}

$result = $success[0]
if ([int64]$result.rowCount -le 0) { throw 'Local dry-run returned an empty snapshot.' }
if (([int64]$result.positiveCount + [int64]$result.zeroCount) -ne [int64]$result.rowCount) {
  throw 'Local dry-run counters do not add up to rowCount.'
}
$fieldNames = @($result.PSObject.Properties.Name)
if ($fieldNames -contains 'httpStatus' -or @($fieldNames | Where-Object { $_ -like 'server*' }).Count -gt 0) {
  throw 'Local dry-run unexpectedly contains HTTP/server response fields.'
}

[pscustomobject]@{
  validation = 'local-dry-run-ok'
  serviceState = $service.State
  serviceStartMode = $service.StartMode
  rowCount = [int64]$result.rowCount
  positiveCount = [int64]$result.positiveCount
  zeroCount = [int64]$result.zeroCount
  snapshotPrefix = [string]$result.snapshotPrefix
  networkRequest = $false
  databaseWrite = $false
}
