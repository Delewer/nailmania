[CmdletBinding()]
param(
  [string]$InstallDirectory = "$env:ProgramFiles\Nailmania Stock Sync",
  [string]$DataDirectory = "$env:ProgramData\Nailmania\StockSync",
  [switch]$ValidateOnly,
  [switch]$ValidatePackageOnly
)

$ErrorActionPreference = 'Stop'
$serviceName = 'NailmaniaStockSync'
$serviceAccount = "NT SERVICE\$serviceName"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$artifact = Join-Path $root 'artifacts\Nailmania.StockSync.exe'
$artifactConfig = $artifact + '.config'
$artifactHashFile = $artifact + '.sha256'
$artifactConfigHashFile = $artifactConfig + '.sha256'

function Get-Sha256 {
  param([Parameter(Mandatory = $true)][string]$Path)
  return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToUpperInvariant()
}

function Assert-ServiceDefinition {
  param(
    [Parameter(Mandatory = $true)]$Service,
    [Parameter(Mandatory = $true)][string]$ExpectedAccount,
    [Parameter(Mandatory = $true)][string]$ExpectedBinaryPath
  )

  if ($Service.State -ne 'Stopped') { throw "Service $serviceName must be stopped; current state is $($Service.State)." }
  if ($Service.StartMode -ne 'Manual') { throw "Service $serviceName must remain Manual; current mode is $($Service.StartMode)." }
  if ($Service.StartName -ine $ExpectedAccount) { throw "Unexpected service account: $($Service.StartName)" }
  if (-not [StringComparer]::OrdinalIgnoreCase.Equals($Service.PathName.Trim(), $ExpectedBinaryPath)) {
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
}

if (-not (Test-Path -LiteralPath $artifact -PathType Leaf)) { throw "Missing prebuilt artifact: $artifact" }
if (-not (Test-Path -LiteralPath $artifactConfig -PathType Leaf)) { throw "Missing prebuilt artifact config: $artifactConfig" }
if (-not (Test-Path -LiteralPath $artifactHashFile -PathType Leaf)) { throw "Missing prebuilt artifact hash: $artifactHashFile" }
if (-not (Test-Path -LiteralPath $artifactConfigHashFile -PathType Leaf)) { throw "Missing prebuilt artifact config hash: $artifactConfigHashFile" }

$expectedArtifactHash = (Get-Content -LiteralPath $artifactHashFile -Raw).Trim().ToUpperInvariant()
if ($expectedArtifactHash -notmatch '^[0-9A-F]{64}$') { throw 'The prebuilt artifact hash is malformed.' }
$expectedArtifactConfigHash = (Get-Content -LiteralPath $artifactConfigHashFile -Raw).Trim().ToUpperInvariant()
if ($expectedArtifactConfigHash -notmatch '^[0-9A-F]{64}$') { throw 'The prebuilt artifact config hash is malformed.' }
$actualArtifactHash = Get-Sha256 -Path $artifact
if ($actualArtifactHash -ne $expectedArtifactHash) {
  throw "Prebuilt artifact SHA-256 mismatch. Expected $expectedArtifactHash; got $actualArtifactHash."
}
$artifactConfigHash = Get-Sha256 -Path $artifactConfig
if ($artifactConfigHash -ne $expectedArtifactConfigHash) {
  throw "Prebuilt artifact config SHA-256 mismatch. Expected $expectedArtifactConfigHash; got $artifactConfigHash."
}

$installRoot = [IO.Path]::GetFullPath($InstallDirectory)
$dataRoot = [IO.Path]::GetFullPath($DataDirectory)
$exe = Join-Path $installRoot 'Nailmania.StockSync.exe'
$exeConfig = $exe + '.config'
$config = Join-Path $dataRoot 'config.json'
$expectedBinPath = ('"{0}" service --config "{1}"' -f $exe, $config)
$pendingDirectory = Join-Path $installRoot 'Nailmania.StockSync.pending-rollback'

if ($ValidatePackageOnly) {
  [pscustomobject]@{
    validation = 'package-ok'
    mutatesSystem = $false
    serviceName = $serviceName
    artifactSha256 = $actualArtifactHash
    artifactConfigSha256 = $artifactConfigHash
    expectedBinaryPath = $expectedBinPath
  }
  return
}

Assert-NormalItem -Path $installRoot -Directory $true
Assert-NormalItem -Path $dataRoot -Directory $true
Assert-NormalItem -Path $exe -Directory $false
Assert-NormalItem -Path $exeConfig -Directory $false
Assert-NormalItem -Path $config -Directory $false

$installedService = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
if (-not $installedService) { throw "Service $serviceName is not installed." }
Assert-ServiceDefinition -Service $installedService -ExpectedAccount $serviceAccount -ExpectedBinaryPath $expectedBinPath

$installedHash = Get-Sha256 -Path $exe
$installedConfigHash = Get-Sha256 -Path $exeConfig
$dataConfigHash = Get-Sha256 -Path $config
if ($ValidateOnly) {
  [pscustomobject]@{
    validation = 'ok'
    mutatesSystem = $false
    serviceName = $serviceName
    serviceState = $installedService.State
    serviceStartMode = $installedService.StartMode
    serviceAccount = $installedService.StartName
    installedSha256 = $installedHash
    installedConfigSha256 = $installedConfigHash
    dataConfigSha256 = $dataConfigHash
    targetSha256 = $actualArtifactHash
    targetConfigSha256 = $artifactConfigHash
    pendingRollbackExists = (Test-Path -LiteralPath $pendingDirectory)
    preservesDataConfig = $config
  }
  return
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run update.ps1 from an elevated PowerShell window.'
}

# Recheck immediately before changing files so a concurrently started or
# reconfigured service cannot race the validation above.
$installedService = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
if (-not $installedService) { throw "Service $serviceName disappeared before update." }
Assert-ServiceDefinition -Service $installedService -ExpectedAccount $serviceAccount -ExpectedBinaryPath $expectedBinPath

if (Test-Path -LiteralPath $pendingDirectory) {
  throw "A pending rollback already exists at $pendingDirectory. Run rollback.ps1 or confirm the previous update before updating again."
}

$token = [Guid]::NewGuid().ToString('N')
$stageExe = Join-Path $installRoot ("Nailmania.StockSync.exe.update-stage-$token")
$stageConfig = Join-Path $installRoot ("Nailmania.StockSync.exe.config.update-stage-$token")
$backupExe = Join-Path $pendingDirectory 'Nailmania.StockSync.exe.previous'
$backupConfig = Join-Path $pendingDirectory 'Nailmania.StockSync.exe.config.previous'
$rejectedExe = Join-Path $pendingDirectory 'Nailmania.StockSync.exe.rejected'
$rejectedConfig = Join-Path $pendingDirectory 'Nailmania.StockSync.exe.config.rejected'
$manifestPath = Join-Path $pendingDirectory 'manifest.json'
$rollbackProblems = [Collections.Generic.List[string]]::new()
$pendingDirectorySafe = $false

function Write-PendingManifest {
  param([Parameter(Mandatory = $true)][string]$Status)

  $manifest = [ordered]@{
    schemaVersion = 1
    status = $Status
    createdUtc = [DateTime]::UtcNow.ToString('o')
    serviceName = $serviceName
    serviceAccount = $serviceAccount
    expectedBinaryPath = $expectedBinPath
    dataConfigPath = $config
    dataConfigSha256 = $dataConfigHash
    backupExeFile = [IO.Path]::GetFileName($backupExe)
    backupExeConfigFile = [IO.Path]::GetFileName($backupConfig)
    oldExeSha256 = $installedHash
    oldExeConfigSha256 = $installedConfigHash
    targetExeSha256 = $actualArtifactHash
    targetExeConfigSha256 = $artifactConfigHash
  }
  $json = $manifest | ConvertTo-Json -Depth 4
  [IO.File]::WriteAllText($manifestPath, $json, [Text.UTF8Encoding]::new($false))
}

try {
  New-Item -ItemType Directory -Path $pendingDirectory | Out-Null
  $pendingItem = Get-Item -LiteralPath $pendingDirectory -Force
  if (-not ($pendingItem -is [IO.DirectoryInfo]) -or
      ($pendingItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "Pending rollback path is not a normal directory: $pendingDirectory"
  }
  $pendingDirectorySafe = $true
  Write-PendingManifest -Status 'preparing-update'

  Copy-Item -LiteralPath $artifact -Destination $stageExe
  Copy-Item -LiteralPath $artifactConfig -Destination $stageConfig
  if ((Get-Sha256 -Path $stageExe) -ne $actualArtifactHash) { throw 'Staged executable hash mismatch.' }
  if ((Get-Sha256 -Path $stageConfig) -ne $artifactConfigHash) { throw 'Staged executable config hash mismatch.' }

  [IO.File]::Replace($stageConfig, $exeConfig, $backupConfig, $true)
  [IO.File]::Replace($stageExe, $exe, $backupExe, $true)

  if ((Get-Sha256 -Path $exe) -ne $actualArtifactHash) { throw 'Installed executable hash mismatch after replacement.' }
  if ((Get-Sha256 -Path $exeConfig) -ne $artifactConfigHash) { throw 'Installed executable config hash mismatch after replacement.' }
  if ((Get-Sha256 -Path $backupExe) -ne $installedHash) { throw 'Rollback executable hash mismatch after replacement.' }
  if ((Get-Sha256 -Path $backupConfig) -ne $installedConfigHash) { throw 'Rollback executable config hash mismatch after replacement.' }
  if ((Get-Sha256 -Path $config) -ne $dataConfigHash) { throw 'Existing data config changed during update.' }

  $postService = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
  if (-not $postService) { throw "Service $serviceName disappeared during update." }
  Assert-ServiceDefinition -Service $postService -ExpectedAccount $serviceAccount -ExpectedBinaryPath $expectedBinPath
  Write-PendingManifest -Status 'pending-local-dry-run'
} catch {
  $updateError = $_

  if (Test-Path -LiteralPath $backupExe -PathType Leaf) {
    try { [IO.File]::Replace($backupExe, $exe, $rejectedExe, $true) }
    catch { $rollbackProblems.Add("executable rollback failed: $($_.Exception.Message)") }
  }
  if (Test-Path -LiteralPath $backupConfig -PathType Leaf) {
    try { [IO.File]::Replace($backupConfig, $exeConfig, $rejectedConfig, $true) }
    catch { $rollbackProblems.Add("config rollback failed: $($_.Exception.Message)") }
  }
  try {
    if ((Get-Sha256 -Path $exe) -ne $installedHash) { $rollbackProblems.Add('executable rollback hash mismatch') }
    if ((Get-Sha256 -Path $exeConfig) -ne $installedConfigHash) { $rollbackProblems.Add('config rollback hash mismatch') }
  } catch {
    $rollbackProblems.Add("rollback verification failed: $($_.Exception.Message)")
  }

  if ($rollbackProblems.Count -eq 0 -and $pendingDirectorySafe -and (Test-Path -LiteralPath $pendingDirectory -PathType Container)) {
    try {
      foreach ($pendingFile in @($backupExe, $backupConfig, $rejectedExe, $rejectedConfig, $manifestPath)) {
        [IO.File]::Delete($pendingFile)
      }
      [IO.Directory]::Delete($pendingDirectory, $false)
    } catch {
      Write-Warning "Automatic rollback succeeded, but pending-directory cleanup failed: $($_.Exception.Message)"
    }
  }
  if ($rollbackProblems.Count -gt 0) {
    Write-Warning ($rollbackProblems -join '; ')
    Write-Warning "Recovery files, if present, remain under $pendingDirectory."
  }
  throw $updateError
} finally {
  foreach ($temporaryPath in @($stageExe, $stageConfig)) {
    try { [IO.File]::Delete($temporaryPath) }
    catch { Write-Warning "Temporary-file cleanup failed for ${temporaryPath}: $($_.Exception.Message)" }
  }
}

Write-Host "Updated stopped, manual-start service $serviceName."
Write-Host "Installed SHA-256: $actualArtifactHash"
Write-Host 'Existing data config, encrypted secrets, and logs were preserved.'
Write-Host "Rollback backup retained at $pendingDirectory until the local service dry-run is accepted."
Write-Host 'If the dry-run fails, run rollback.ps1. If it passes, run rollback.ps1 -ConfirmUpdate.'
