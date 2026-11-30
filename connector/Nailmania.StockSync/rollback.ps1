[CmdletBinding()]
param(
  [string]$InstallDirectory = "$env:ProgramFiles\Nailmania Stock Sync",
  [string]$DataDirectory = "$env:ProgramData\Nailmania\StockSync",
  [switch]$ConfirmUpdate,
  [switch]$ValidatePendingOnly
)

$ErrorActionPreference = 'Stop'
$serviceName = 'NailmaniaStockSync'
$serviceAccount = "NT SERVICE\$serviceName"
$installRoot = [IO.Path]::GetFullPath($InstallDirectory)
$dataRoot = [IO.Path]::GetFullPath($DataDirectory)
$exe = Join-Path $installRoot 'Nailmania.StockSync.exe'
$exeConfig = $exe + '.config'
$dataConfig = Join-Path $dataRoot 'config.json'
$expectedBinPath = ('"{0}" service --config "{1}"' -f $exe, $dataConfig)
$pendingDirectory = Join-Path $installRoot 'Nailmania.StockSync.pending-rollback'
$manifestPath = Join-Path $pendingDirectory 'manifest.json'
$backupExeName = 'Nailmania.StockSync.exe.previous'
$backupConfigName = 'Nailmania.StockSync.exe.config.previous'
$backupExe = Join-Path $pendingDirectory $backupExeName
$backupConfig = Join-Path $pendingDirectory $backupConfigName
$rejectedExeName = 'Nailmania.StockSync.exe.rejected'
$rejectedConfigName = 'Nailmania.StockSync.exe.config.rejected'
$rejectedExe = Join-Path $pendingDirectory $rejectedExeName
$rejectedConfig = Join-Path $pendingDirectory $rejectedConfigName

function Get-Sha256 {
  param([Parameter(Mandatory = $true)][string]$Path)
  return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToUpperInvariant()
}

function Assert-ServiceDefinition {
  param([Parameter(Mandatory = $true)]$Service)

  if ($Service.State -ne 'Stopped') { throw "Service $serviceName must be stopped; current state is $($Service.State)." }
  if ($Service.StartMode -ne 'Manual') { throw "Service $serviceName must remain Manual; current mode is $($Service.StartMode)." }
  if ($Service.StartName -ine $serviceAccount) { throw "Unexpected service account: $($Service.StartName)" }
  if (-not [StringComparer]::OrdinalIgnoreCase.Equals($Service.PathName.Trim(), $expectedBinPath)) {
    throw "Unexpected service binary path: $($Service.PathName)"
  }
}

function Assert-NormalItem {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][bool]$Directory
  )

  $item = Get-Item -LiteralPath $Path -Force
  if ($Directory -and -not ($item -is [IO.DirectoryInfo])) { throw "Expected directory: $Path" }
  if (-not $Directory -and -not ($item -is [IO.FileInfo])) { throw "Expected file: $Path" }
  if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Reparse points are not allowed: $Path" }
  return $item
}

function Assert-ManifestHash {
  param(
    [Parameter(Mandatory = $true)][string]$Value,
    [Parameter(Mandatory = $true)][string]$Label
  )
  if ($Value -notmatch '^[0-9A-Fa-f]{64}$') { throw "Malformed ${Label} in rollback manifest." }
  return $Value.ToUpperInvariant()
}

function Move-And-RemovePending {
  param([Parameter(Mandatory = $true)][string[]]$AllowedNames)

  $allowed = @{}
  foreach ($name in $AllowedNames) { $allowed[$name] = $true }
  foreach ($child in Get-ChildItem -LiteralPath $pendingDirectory -Force) {
    if (-not ($child -is [IO.FileInfo]) -or
        ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
        -not $allowed.ContainsKey($child.Name)) {
      throw "Unexpected item in pending rollback directory: $($child.FullName)"
    }
  }

  $resolvedDirectory = Join-Path $installRoot ('Nailmania.StockSync.resolved-' + [Guid]::NewGuid().ToString('N'))
  if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($resolvedDirectory)) -ine $installRoot) {
    throw 'Resolved cleanup directory escaped the installation root.'
  }
  [IO.Directory]::Move($pendingDirectory, $resolvedDirectory)
  try {
    foreach ($name in $AllowedNames) { [IO.File]::Delete((Join-Path $resolvedDirectory $name)) }
    [IO.Directory]::Delete($resolvedDirectory, $false)
  } catch {
    Write-Warning "Rollback state was resolved, but cleanup remains at ${resolvedDirectory}: $($_.Exception.Message)"
  }
}

Assert-NormalItem -Path $installRoot -Directory $true | Out-Null
Assert-NormalItem -Path $pendingDirectory -Directory $true | Out-Null
Assert-NormalItem -Path $manifestPath -Directory $false | Out-Null
Assert-NormalItem -Path $exe -Directory $false | Out-Null
Assert-NormalItem -Path $exeConfig -Directory $false | Out-Null
if (-not (Test-Path -LiteralPath $dataConfig -PathType Leaf)) { throw "Existing data config is missing: $dataConfig" }

try { $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json }
catch { throw "Rollback manifest is not valid JSON: $($_.Exception.Message)" }

if ($manifest.schemaVersion -ne 1) { throw 'Unsupported rollback manifest schema.' }
if ([string]$manifest.status -notin @('preparing-update', 'pending-local-dry-run')) { throw 'Unexpected rollback manifest status.' }
if (-not [StringComparer]::Ordinal.Equals([string]$manifest.serviceName, $serviceName)) { throw 'Rollback manifest service name mismatch.' }
if (-not [StringComparer]::OrdinalIgnoreCase.Equals([string]$manifest.serviceAccount, $serviceAccount)) { throw 'Rollback manifest service account mismatch.' }
if (-not [StringComparer]::OrdinalIgnoreCase.Equals([string]$manifest.expectedBinaryPath, $expectedBinPath)) { throw 'Rollback manifest binary path mismatch.' }
if (-not [StringComparer]::OrdinalIgnoreCase.Equals([string]$manifest.dataConfigPath, $dataConfig)) { throw 'Rollback manifest data config path mismatch.' }
if (-not [StringComparer]::Ordinal.Equals([string]$manifest.backupExeFile, $backupExeName)) { throw 'Rollback manifest executable filename mismatch.' }
if (-not [StringComparer]::Ordinal.Equals([string]$manifest.backupExeConfigFile, $backupConfigName)) { throw 'Rollback manifest config filename mismatch.' }

$oldExeHash = Assert-ManifestHash -Value ([string]$manifest.oldExeSha256) -Label 'old executable hash'
$oldConfigHash = Assert-ManifestHash -Value ([string]$manifest.oldExeConfigSha256) -Label 'old executable config hash'
$targetExeHash = Assert-ManifestHash -Value ([string]$manifest.targetExeSha256) -Label 'target executable hash'
$targetConfigHash = Assert-ManifestHash -Value ([string]$manifest.targetExeConfigSha256) -Label 'target executable config hash'
$dataConfigHashAtUpdate = Assert-ManifestHash -Value ([string]$manifest.dataConfigSha256) -Label 'data config hash'

$currentExeHash = Get-Sha256 -Path $exe
$currentConfigHash = Get-Sha256 -Path $exeConfig
$currentDataConfigHash = Get-Sha256 -Path $dataConfig
$backupExeExists = Test-Path -LiteralPath $backupExe -PathType Leaf
$backupConfigExists = Test-Path -LiteralPath $backupConfig -PathType Leaf
if ($backupExeExists) {
  Assert-NormalItem -Path $backupExe -Directory $false | Out-Null
  if ((Get-Sha256 -Path $backupExe) -ne $oldExeHash) { throw 'Rollback executable hash mismatch.' }
}
if ($backupConfigExists) {
  Assert-NormalItem -Path $backupConfig -Directory $false | Out-Null
  if ((Get-Sha256 -Path $backupConfig) -ne $oldConfigHash) { throw 'Rollback executable config hash mismatch.' }
}

$exeNeedsRollback = $currentExeHash -eq $targetExeHash
$configNeedsRollback = $currentConfigHash -eq $targetConfigHash
if (-not $exeNeedsRollback -and $currentExeHash -ne $oldExeHash) { throw 'Installed executable matches neither rollback nor target hash.' }
if (-not $configNeedsRollback -and $currentConfigHash -ne $oldConfigHash) { throw 'Installed executable config matches neither rollback nor target hash.' }
if ($exeNeedsRollback -and -not $backupExeExists) { throw 'Rollback executable is missing.' }
if ($configNeedsRollback -and -not $backupConfigExists) { throw 'Rollback executable config is missing.' }

if ($ValidatePendingOnly) {
  [pscustomobject]@{
    validation = 'pending-ok'
    mutatesSystem = $false
    status = [string]$manifest.status
    currentExeSha256 = $currentExeHash
    currentConfigSha256 = $currentConfigHash
    rollbackExeSha256 = $oldExeHash
    rollbackConfigSha256 = $oldConfigHash
    dataConfigSha256 = $currentDataConfigHash
    dataConfigUnchanged = ($currentDataConfigHash -eq $dataConfigHashAtUpdate)
    canRollback = $true
  }
  return
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run rollback.ps1 from an elevated PowerShell window.'
}

$installedService = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
if (-not $installedService) { throw "Service $serviceName is not installed." }
Assert-ServiceDefinition -Service $installedService

if ($ConfirmUpdate) {
  if ([string]$manifest.status -ne 'pending-local-dry-run') { throw 'The update was not fully installed; confirmation is refused.' }
  if ($currentExeHash -ne $targetExeHash -or $currentConfigHash -ne $targetConfigHash) {
    throw 'Installed files do not match the accepted update; confirmation is refused.'
  }
  if ($currentDataConfigHash -ne $dataConfigHashAtUpdate) {
    throw 'Data config changed while the update was pending; confirmation is refused.'
  }
  if (-not $backupExeExists -or -not $backupConfigExists) { throw 'Rollback backup is incomplete; confirmation is refused.' }
  Move-And-RemovePending -AllowedNames @('manifest.json', $backupExeName, $backupConfigName)
  Write-Host 'Update confirmed. Pending rollback files were removed.'
  return
}

$exeRolledBack = $false
$configRolledBack = $false
$rollForwardProblems = [Collections.Generic.List[string]]::new()
try {
  if ($configNeedsRollback) {
    [IO.File]::Replace($backupConfig, $exeConfig, $rejectedConfig, $true)
    $configRolledBack = $true
  }
  if ($exeNeedsRollback) {
    [IO.File]::Replace($backupExe, $exe, $rejectedExe, $true)
    $exeRolledBack = $true
  }
  if ((Get-Sha256 -Path $exe) -ne $oldExeHash) { throw 'Executable hash mismatch after rollback.' }
  if ((Get-Sha256 -Path $exeConfig) -ne $oldConfigHash) { throw 'Executable config hash mismatch after rollback.' }
} catch {
  $rollbackError = $_
  if ($exeRolledBack -and (Test-Path -LiteralPath $rejectedExe -PathType Leaf)) {
    try { [IO.File]::Replace($rejectedExe, $exe, $backupExe, $true) }
    catch { $rollForwardProblems.Add("executable roll-forward failed: $($_.Exception.Message)") }
  }
  if ($configRolledBack -and (Test-Path -LiteralPath $rejectedConfig -PathType Leaf)) {
    try { [IO.File]::Replace($rejectedConfig, $exeConfig, $backupConfig, $true) }
    catch { $rollForwardProblems.Add("config roll-forward failed: $($_.Exception.Message)") }
  }
  if ($rollForwardProblems.Count -gt 0) {
    Write-Warning ($rollForwardProblems -join '; ')
    Write-Warning "Recovery files remain under $pendingDirectory."
  }
  throw $rollbackError
}

Move-And-RemovePending -AllowedNames @(
  'manifest.json', $backupExeName, $backupConfigName, $rejectedExeName, $rejectedConfigName
)
Write-Host "Rolled back stopped, manual-start service $serviceName."
Write-Host 'Existing data config, encrypted secrets, and logs were preserved. The service was not started.'
