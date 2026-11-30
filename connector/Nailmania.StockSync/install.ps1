[CmdletBinding()]
param(
  [string]$InstallDirectory = "$env:ProgramFiles\Nailmania Stock Sync",
  [string]$DataDirectory = "$env:ProgramData\Nailmania\StockSync",
  [switch]$SkipSecretPrompt,
  [switch]$ValidateOnly
)

$ErrorActionPreference = 'Stop'
$serviceName = 'NailmaniaStockSync'
$serviceAccount = "NT SERVICE\$serviceName"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$artifact = Join-Path $root 'artifacts\Nailmania.StockSync.exe'
$artifactConfig = $artifact + '.config'
$artifactHashFile = $artifact + '.sha256'
$artifactConfigHashFile = $artifactConfig + '.sha256'
$configTemplate = Join-Path $root 'artifacts\config.example.json'
$configTemplateHashFile = $configTemplate + '.sha256'
$expectedEndpoint = 'https://nailmania.md/api/internal/stock-sync'

function Get-Sha256 {
  param([Parameter(Mandatory = $true)][string]$Path)
  return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToUpperInvariant()
}

function Assert-HasValidHash {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$HashPath,
    [Parameter(Mandatory = $true)][string]$Label
  )

  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Missing ${Label}: $Path" }
  if (-not (Test-Path -LiteralPath $HashPath -PathType Leaf)) { throw "Missing ${Label} hash: $HashPath" }
  $expected = (Get-Content -LiteralPath $HashPath -Raw).Trim().ToUpperInvariant()
  if ($expected -notmatch '^[0-9A-F]{64}$') { throw "The ${Label} hash is malformed." }
  $actual = Get-Sha256 -Path $Path
  if ($actual -ne $expected) { throw "${Label} SHA-256 mismatch. Expected $expected; got $actual." }
  return $actual
}

function Assert-SafeBootstrapConfig {
  param([Parameter(Mandatory = $true)][string]$Path)

  try { $bootstrap = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
  catch { throw "Configuration template is not valid JSON: $($_.Exception.Message)" }

  $violations = [Collections.Generic.List[string]]::new()
  if (-not [StringComparer]::Ordinal.Equals([string]$bootstrap.sqlServer, 'localhost')) { $violations.Add('sqlServer must be localhost') }
  if (-not [StringComparer]::Ordinal.Equals([string]$bootstrap.database, 'NAIL')) { $violations.Add('database must be NAIL') }
  if ($bootstrap.objectId -ne 2) { $violations.Add('objectId must be 2') }
  if (-not [StringComparer]::Ordinal.Equals([string]$bootstrap.expectedObjectName, 'MAGAZIN')) { $violations.Add('expectedObjectName must be MAGAZIN') }
  if (-not ($bootstrap.integratedSecurity -is [bool]) -or -not $bootstrap.integratedSecurity) { $violations.Add('integratedSecurity must be true') }
  if (-not [StringComparer]::Ordinal.Equals([string]$bootstrap.endpoint, $expectedEndpoint)) { $violations.Add("endpoint must be $expectedEndpoint") }
  if (-not ($bootstrap.transmitEnabled -is [bool]) -or $bootstrap.transmitEnabled) { $violations.Add('transmitEnabled must be false') }
  if (-not ($bootstrap.allowHttpForLocalTest -is [bool]) -or $bootstrap.allowHttpForLocalTest) { $violations.Add('allowHttpForLocalTest must be false') }
  if ($violations.Count -gt 0) { throw "Unsafe bootstrap configuration: $($violations -join '; ')." }
}

$actualArtifactHash = Assert-HasValidHash -Path $artifact -HashPath $artifactHashFile -Label 'prebuilt artifact'
$actualArtifactConfigHash = Assert-HasValidHash -Path $artifactConfig -HashPath $artifactConfigHashFile -Label 'prebuilt artifact config'
$actualConfigTemplateHash = Assert-HasValidHash -Path $configTemplate -HashPath $configTemplateHashFile -Label 'configuration template'
Assert-SafeBootstrapConfig -Path $configTemplate

$exe = Join-Path $InstallDirectory 'Nailmania.StockSync.exe'
$config = Join-Path $DataDirectory 'config.json'
$binPath = ('"{0}" service --config "{1}"' -f $exe, $config)

if ($ValidateOnly) {
  [pscustomobject]@{
    validation = 'ok'
    mutatesSystem = $false
    serviceName = $serviceName
    serviceAccount = $serviceAccount
    artifactSha256 = $actualArtifactHash
    artifactConfigSha256 = $actualArtifactConfigHash
    configTemplateSha256 = $actualConfigTemplateHash
    binaryPath = $binPath
  }
  return
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run install.ps1 from an elevated PowerShell window.'
}
if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) {
  throw "Service $serviceName already exists. Inspect it before any uninstall or retry."
}

New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
New-Item -ItemType Directory -Path $DataDirectory -Force | Out-Null
foreach ($rootPath in @($InstallDirectory, $DataDirectory)) {
  $rootItem = Get-Item -LiteralPath $rootPath -Force
  if (-not ($rootItem -is [IO.DirectoryInfo])) { throw "Install path is not a directory: $rootPath" }
  if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "Install paths must not be reparse points: $rootPath"
  }
}
Copy-Item -LiteralPath $artifact -Destination $exe -Force
Copy-Item -LiteralPath $artifactConfig -Destination ($exe + '.config') -Force
if ((Get-Sha256 -Path $exe) -ne $actualArtifactHash) { throw 'Installed executable hash mismatch after copy.' }
if ((Get-Sha256 -Path ($exe + '.config')) -ne $actualArtifactConfigHash) { throw 'Installed executable config hash mismatch after copy.' }
if (-not (Test-Path -LiteralPath $config)) {
  Copy-Item -LiteralPath $configTemplate -Destination $config
  if ((Get-Sha256 -Path $config) -ne $actualConfigTemplateHash) { throw 'Installed bootstrap config hash mismatch after copy.' }
}
$configItem = Get-Item -LiteralPath $config -Force
if (($configItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
  throw "Configuration file must not be a reparse point: $config"
}
Assert-SafeBootstrapConfig -Path $config

function Invoke-Sc {
  param([Parameter(Mandatory = $true)][string[]]$Arguments)
  $output = & "$env:SystemRoot\System32\sc.exe" @Arguments 2>&1
  $exitCode = $LASTEXITCODE
  if ($exitCode -ne 0) {
    throw "sc.exe $($Arguments[0]) failed with exit code ${exitCode}: $($output -join ' ')"
  }
}

function Get-DataAclTargets {
  param([Parameter(Mandatory = $true)][string]$RootPath)

  $rootItem = Get-Item -LiteralPath $RootPath -Force
  if (-not ($rootItem -is [IO.DirectoryInfo])) { throw "Data path is not a directory: $RootPath" }
  if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "Data directory must not be a reparse point: $RootPath"
  }

  $targets = [Collections.Generic.List[IO.FileSystemInfo]]::new()
  $pending = [Collections.Generic.Queue[IO.DirectoryInfo]]::new()
  $targets.Add($rootItem)
  $pending.Enqueue($rootItem)
  while ($pending.Count -gt 0) {
    $directory = $pending.Dequeue()
    foreach ($child in Get-ChildItem -LiteralPath $directory.FullName -Force) {
      if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Data directory contains a reparse point: $($child.FullName)"
      }
      $targets.Add($child)
      if ($child -is [IO.DirectoryInfo]) { $pending.Enqueue($child) }
    }
  }
  return $targets.ToArray()
}

function New-RestrictedFileSystemSecurity {
  param(
    [Parameter(Mandatory = $true)][bool]$IsDirectory,
    [Parameter(Mandatory = $true)][Security.Principal.SecurityIdentifier]$ServiceSid,
    [Parameter(Mandatory = $true)][Security.Principal.SecurityIdentifier]$SystemSid,
    [Parameter(Mandatory = $true)][Security.Principal.SecurityIdentifier]$AdministratorsSid
  )

  $security = if ($IsDirectory) {
    [Security.AccessControl.DirectorySecurity]::new()
  } else {
    [Security.AccessControl.FileSecurity]::new()
  }
  $security.SetAccessRuleProtection($true, $false)
  $security.SetOwner($AdministratorsSid)
  $inheritance = if ($IsDirectory) {
    [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
  } else {
    [Security.AccessControl.InheritanceFlags]::None
  }
  $propagation = [Security.AccessControl.PropagationFlags]::None
  $allow = [Security.AccessControl.AccessControlType]::Allow
  [void]$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
    $SystemSid, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance, $propagation, $allow))
  [void]$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
    $AdministratorsSid, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance, $propagation, $allow))
  [void]$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
    $ServiceSid, [Security.AccessControl.FileSystemRights]::Modify, $inheritance, $propagation, $allow))
  return $security
}

function Assert-RestrictedAcl {
  param(
    [Parameter(Mandatory = $true)][IO.FileSystemInfo]$Target,
    [Parameter(Mandatory = $true)][Security.Principal.SecurityIdentifier]$ServiceSid,
    [Parameter(Mandatory = $true)][Security.Principal.SecurityIdentifier]$SystemSid,
    [Parameter(Mandatory = $true)][Security.Principal.SecurityIdentifier]$AdministratorsSid
  )

  $acl = Get-Acl -LiteralPath $Target.FullName
  if (-not $acl.AreAccessRulesProtected) { throw "ACL inheritance is still enabled: $($Target.FullName)" }
  if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne $AdministratorsSid.Value) {
    throw "Unexpected ACL owner: $($Target.FullName)"
  }

  $expectedRights = @{
    $SystemSid.Value = [Security.AccessControl.FileSystemRights]::FullControl
    $AdministratorsSid.Value = [Security.AccessControl.FileSystemRights]::FullControl
    # Windows normalizes an allow ACE for Modify by adding Synchronize.
    $ServiceSid.Value = [Security.AccessControl.FileSystemRights]::Modify -bor [Security.AccessControl.FileSystemRights]::Synchronize
  }
  $expectedInheritance = if ($Target -is [IO.DirectoryInfo]) {
    [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
  } else {
    [Security.AccessControl.InheritanceFlags]::None
  }
  $rules = @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]))
  if ($rules.Count -ne $expectedRights.Count) { throw "Unexpected ACL entry count: $($Target.FullName)" }

  $seen = @{}
  foreach ($rule in $rules) {
    $sid = $rule.IdentityReference.Value
    if (-not $expectedRights.ContainsKey($sid)) { throw "Unexpected ACL principal ${sid}: $($Target.FullName)" }
    if ($seen.ContainsKey($sid)) { throw "Duplicate ACL principal ${sid}: $($Target.FullName)" }
    $seen[$sid] = $true
    if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
        [int64]$rule.FileSystemRights -ne [int64]$expectedRights[$sid] -or
        [int]$rule.InheritanceFlags -ne [int]$expectedInheritance -or
        $rule.PropagationFlags -ne [Security.AccessControl.PropagationFlags]::None -or
        $rule.IsInherited) {
      throw "Unexpected ACL rights for ${sid}: $($Target.FullName)"
    }
  }
}

$createdService = $false
try {
  $newService = New-Service -Name $serviceName -BinaryPathName $binPath -DisplayName 'Nailmania Stock Sync' -Description 'SELECT-only Microinvest reader; sends signed server dry-runs.' -StartupType Manual
  $createdService = $true
  $newService.Dispose()

  Invoke-Sc -Arguments @('config', $serviceName, 'obj=', $serviceAccount)
  Invoke-Sc -Arguments @('sidtype', $serviceName, 'unrestricted')
  Invoke-Sc -Arguments @('failure', $serviceName, 'reset=', '86400', 'actions=', 'restart/30000/restart/30000/restart/60000')

  $serviceSid = ([Security.Principal.NTAccount]$serviceAccount).Translate([Security.Principal.SecurityIdentifier])
  $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
  $administratorsSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
  foreach ($target in @(Get-DataAclTargets -RootPath $DataDirectory)) {
    $restrictedAcl = New-RestrictedFileSystemSecurity `
      -IsDirectory ($target -is [IO.DirectoryInfo]) `
      -ServiceSid $serviceSid `
      -SystemSid $systemSid `
      -AdministratorsSid $administratorsSid
    Set-Acl -LiteralPath $target.FullName -AclObject $restrictedAcl
  }
  foreach ($target in @(Get-DataAclTargets -RootPath $DataDirectory)) {
    Assert-RestrictedAcl `
      -Target $target `
      -ServiceSid $serviceSid `
      -SystemSid $systemSid `
      -AdministratorsSid $administratorsSid
  }

  $installedService = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'"
  if (-not $installedService) { throw 'The service was not found after installation.' }
  if ($installedService.State -ne 'Stopped') { throw "Unexpected service state: $($installedService.State)" }
  if ($installedService.StartMode -ne 'Manual') { throw "Unexpected service start mode: $($installedService.StartMode)" }
  if ($installedService.StartName -ine $serviceAccount) { throw "Unexpected service account: $($installedService.StartName)" }

  if (-not $SkipSecretPrompt) {
    & $exe configure-secrets --config $config
    if ($LASTEXITCODE -ne 0) { throw 'Secret configuration failed.' }
  }
} catch {
  $installError = $_
  if ($createdService) {
    $rollbackOutput = & "$env:SystemRoot\System32\sc.exe" delete $serviceName 2>&1
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "Rollback could not delete service ${serviceName}: $($rollbackOutput -join ' ')"
    }
  }
  throw $installError
}

Write-Host 'Installed stopped, manual-start service NailmaniaStockSync.'
Write-Host 'Next: run the SQL grant and audit, then use the local-dry-run service one-shot and inspect its log.'
