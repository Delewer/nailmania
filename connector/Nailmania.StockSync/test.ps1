[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
foreach ($scriptFile in @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File)) {
  $tokens = $null
  $syntaxErrors = $null
  [void][Management.Automation.Language.Parser]::ParseFile($scriptFile.FullName, [ref]$tokens, [ref]$syntaxErrors)
  if ($syntaxErrors.Count -gt 0) {
    throw "PowerShell syntax error in $($scriptFile.Name): $($syntaxErrors[0].Message)"
  }
}
Write-Host 'PASS PowerShell syntax validation'
& (Join-Path $root 'build.ps1')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& (Join-Path $root 'artifacts\Nailmania.StockSync.exe') self-test
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& (Join-Path $root 'install.ps1') -ValidateOnly -SkipSecretPrompt | Out-Host
& (Join-Path $root 'update.ps1') -ValidatePackageOnly | Out-Host

function Assert-InstallValidationRejected {
  param(
    [Parameter(Mandatory = $true)][string]$PackageRoot,
    [Parameter(Mandatory = $true)][string]$ExpectedMessage,
    [Parameter(Mandatory = $true)][string]$Name
  )

  $rejected = $false
  try {
    & (Join-Path $PackageRoot 'install.ps1') -ValidateOnly -SkipSecretPrompt | Out-Null
  } catch {
    if ($_.Exception.Message.IndexOf($ExpectedMessage, [StringComparison]::OrdinalIgnoreCase) -lt 0) { throw }
    $rejected = $true
  }
  if (-not $rejected) { throw "Validation accepted unsafe test package: $Name" }
  Write-Host "PASS package rejection: $Name"
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('Nailmania.StockSync.Tests.' + [Guid]::NewGuid().ToString('N'))
$testArtifacts = Join-Path $testRoot 'artifacts'
try {
  New-Item -ItemType Directory -Path $testArtifacts -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $root 'install.ps1') -Destination (Join-Path $testRoot 'install.ps1')
  Copy-Item -Path (Join-Path $root 'artifacts\*') -Destination $testArtifacts

  $testTemplate = Join-Path $testArtifacts 'config.example.json'
  $testTemplateHash = $testTemplate + '.sha256'
  [IO.File]::AppendAllText($testTemplate, [Environment]::NewLine)
  Assert-InstallValidationRejected -PackageRoot $testRoot -ExpectedMessage 'configuration template SHA-256 mismatch' -Name 'template content tamper'

  Copy-Item -LiteralPath (Join-Path $root 'artifacts\config.example.json') -Destination $testTemplate -Force
  Remove-Item -LiteralPath $testTemplateHash -Force
  Assert-InstallValidationRejected -PackageRoot $testRoot -ExpectedMessage 'Missing configuration template hash' -Name 'missing template sidecar'

  $semanticCases = @(
    @{ Name = 'remote SQL server'; Property = 'sqlServer'; Value = 'remote.invalid' },
    @{ Name = 'wrong database'; Property = 'database'; Value = 'OTHER' },
    @{ Name = 'wrong object'; Property = 'objectId'; Value = 3 },
    @{ Name = 'wrong object name'; Property = 'expectedObjectName'; Value = 'OTHER' },
    @{ Name = 'SQL authentication'; Property = 'integratedSecurity'; Value = $false },
    @{ Name = 'alternate endpoint'; Property = 'endpoint'; Value = 'https://attacker.invalid/collect' },
    @{ Name = 'transmission pre-enabled'; Property = 'transmitEnabled'; Value = $true },
    @{ Name = 'loopback HTTP allowed'; Property = 'allowHttpForLocalTest'; Value = $true }
  )
  $utf8NoBom = [Text.UTF8Encoding]::new($false)
  foreach ($case in $semanticCases) {
    $unsafe = Get-Content -LiteralPath (Join-Path $root 'artifacts\config.example.json') -Raw | ConvertFrom-Json
    $unsafe.($case.Property) = $case.Value
    [IO.File]::WriteAllText($testTemplate, ($unsafe | ConvertTo-Json -Depth 10), $utf8NoBom)
    $unsafeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $testTemplate).Hash.ToUpperInvariant()
    [IO.File]::WriteAllText($testTemplateHash, $unsafeHash + [Environment]::NewLine, [Text.Encoding]::ASCII)
    Assert-InstallValidationRejected -PackageRoot $testRoot -ExpectedMessage 'Unsafe bootstrap configuration' -Name $case.Name
  }

  $rollbackInstall = Join-Path $testRoot 'rollback-install'
  $rollbackData = Join-Path $testRoot 'rollback-data'
  $rollbackPending = Join-Path $rollbackInstall 'Nailmania.StockSync.pending-rollback'
  New-Item -ItemType Directory -Path $rollbackPending -Force | Out-Null
  New-Item -ItemType Directory -Path $rollbackData -Force | Out-Null

  $rollbackExe = Join-Path $rollbackInstall 'Nailmania.StockSync.exe'
  $rollbackExeConfig = $rollbackExe + '.config'
  $rollbackDataConfig = Join-Path $rollbackData 'config.json'
  $previousExe = Join-Path $rollbackPending 'Nailmania.StockSync.exe.previous'
  $previousExeConfig = Join-Path $rollbackPending 'Nailmania.StockSync.exe.config.previous'
  [IO.File]::WriteAllText($rollbackExe, 'target-exe', $utf8NoBom)
  [IO.File]::WriteAllText($rollbackExeConfig, 'target-config', $utf8NoBom)
  [IO.File]::WriteAllText($rollbackDataConfig, '{"transmitEnabled":false}', $utf8NoBom)
  [IO.File]::WriteAllText($previousExe, 'previous-exe', $utf8NoBom)
  [IO.File]::WriteAllText($previousExeConfig, 'previous-config', $utf8NoBom)

  $rollbackManifest = [ordered]@{
    schemaVersion = 1
    status = 'pending-local-dry-run'
    createdUtc = [DateTime]::UtcNow.ToString('o')
    serviceName = 'NailmaniaStockSync'
    serviceAccount = 'NT SERVICE\NailmaniaStockSync'
    expectedBinaryPath = ('"{0}" service --config "{1}"' -f $rollbackExe, $rollbackDataConfig)
    dataConfigPath = $rollbackDataConfig
    dataConfigSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $rollbackDataConfig).Hash.ToUpperInvariant()
    backupExeFile = 'Nailmania.StockSync.exe.previous'
    backupExeConfigFile = 'Nailmania.StockSync.exe.config.previous'
    oldExeSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $previousExe).Hash.ToUpperInvariant()
    oldExeConfigSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $previousExeConfig).Hash.ToUpperInvariant()
    targetExeSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $rollbackExe).Hash.ToUpperInvariant()
    targetExeConfigSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $rollbackExeConfig).Hash.ToUpperInvariant()
  }
  [IO.File]::WriteAllText(
    (Join-Path $rollbackPending 'manifest.json'),
    ($rollbackManifest | ConvertTo-Json -Depth 4),
    $utf8NoBom
  )

  $pendingValidation = & (Join-Path $root 'rollback.ps1') `
    -InstallDirectory $rollbackInstall `
    -DataDirectory $rollbackData `
    -ValidatePendingOnly
  if ($pendingValidation.validation -ne 'pending-ok' -or -not $pendingValidation.dataConfigUnchanged) {
    throw 'Rollback pending-state validation did not return the expected safe result.'
  }
  Write-Host 'PASS rollback pending-state validation'

  [IO.File]::AppendAllText($previousExe, 'tamper', $utf8NoBom)
  $rollbackTamperRejected = $false
  try {
    & (Join-Path $root 'rollback.ps1') `
      -InstallDirectory $rollbackInstall `
      -DataDirectory $rollbackData `
      -ValidatePendingOnly | Out-Null
  } catch {
    if ($_.Exception.Message.IndexOf('Rollback executable hash mismatch', [StringComparison]::OrdinalIgnoreCase) -lt 0) { throw }
    $rollbackTamperRejected = $true
  }
  if (-not $rollbackTamperRejected) { throw 'Rollback validation accepted a tampered backup executable.' }
  Write-Host 'PASS rollback backup tamper rejection'

  $replaceTestRoot = [IO.Path]::GetFullPath((Join-Path $root 'artifacts'))
  $replaceTest = Join-Path $replaceTestRoot ('.file-replace-test-' + [Guid]::NewGuid().ToString('N'))
  if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($replaceTest)) -ine $replaceTestRoot) {
    throw 'File.Replace test directory escaped the artifacts directory.'
  }
  New-Item -ItemType Directory -Path $replaceTest | Out-Null
  $replaceCurrent = Join-Path $replaceTest 'current.bin'
  $replaceStage = Join-Path $replaceTest 'stage.bin'
  $replacePrevious = Join-Path $replaceTest 'previous.bin'
  $replaceRejected = Join-Path $replaceTest 'rejected.bin'
  try {
    [IO.File]::WriteAllText($replaceCurrent, 'old', $utf8NoBom)
    [IO.File]::WriteAllText($replaceStage, 'new', $utf8NoBom)
    [IO.File]::Replace($replaceStage, $replaceCurrent, $replacePrevious, $true)
    [IO.File]::Replace($replacePrevious, $replaceCurrent, $replaceRejected, $true)
    if ([IO.File]::ReadAllText($replaceCurrent) -ne 'old' -or [IO.File]::ReadAllText($replaceRejected) -ne 'new') {
      throw 'File.Replace recovery-path round trip failed.'
    }
    Write-Host 'PASS File.Replace recovery-path rollback'
  }
  finally {
    foreach ($replaceFile in @($replaceCurrent, $replaceStage, $replacePrevious, $replaceRejected)) {
      [IO.File]::Delete($replaceFile)
    }
    [IO.Directory]::Delete($replaceTest, $false)
  }
}
finally {
  if (Test-Path -LiteralPath $testRoot) {
    $resolvedTestRoot = [IO.Path]::GetFullPath($testRoot)
    $resolvedTempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if (-not $resolvedTestRoot.StartsWith($resolvedTempRoot, [StringComparison]::OrdinalIgnoreCase)) {
      throw "Refusing recursive cleanup outside the temporary directory: $resolvedTestRoot"
    }
    Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force
  }
}

exit 0

