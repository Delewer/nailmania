[CmdletBinding()]
param(
  [string]$InstallDirectory = "$env:ProgramFiles\Nailmania Stock Sync",
  [string]$DataDirectory = "$env:ProgramData\Nailmania\StockSync",
  [switch]$SkipSecretPrompt
)

$ErrorActionPreference = 'Stop'
$serviceName = 'NailmaniaStockSync'
$serviceAccount = "NT SERVICE\$serviceName"
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run install.ps1 from an elevated PowerShell window.'
}

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
& (Join-Path $root 'build.ps1')
if ($LASTEXITCODE -ne 0) { throw 'Build failed.' }
New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
New-Item -ItemType Directory -Path $DataDirectory -Force | Out-Null
$exe = Join-Path $InstallDirectory 'Nailmania.StockSync.exe'
$config = Join-Path $DataDirectory 'config.json'
Copy-Item -LiteralPath (Join-Path $root 'artifacts\Nailmania.StockSync.exe') -Destination $exe -Force
Copy-Item -LiteralPath (Join-Path $root 'artifacts\Nailmania.StockSync.exe.config') -Destination ($exe + '.config') -Force
if (-not (Test-Path -LiteralPath $config)) { Copy-Item -LiteralPath (Join-Path $root 'config.example.json') -Destination $config }
if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) { throw "Service $serviceName already exists. Run uninstall.ps1 first." }

$binPath = ('"{0}" service --config "{1}"' -f $exe, $config)
& sc.exe create $serviceName 'binPath=' $binPath 'start=' 'delayed-auto' 'obj=' $serviceAccount 'DisplayName=' 'Nailmania Stock Sync'
if ($LASTEXITCODE -ne 0) { throw "sc.exe create failed with exit code $LASTEXITCODE" }
& sc.exe description $serviceName 'SELECT-only Microinvest reader; sends signed server dry-runs.' | Out-Null
& sc.exe sidtype $serviceName unrestricted | Out-Null
& sc.exe failure $serviceName 'reset=' 86400 'actions=' 'restart/30000/restart/30000/restart/60000' | Out-Null
& icacls.exe $DataDirectory /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' "${serviceAccount}:(OI)(CI)M" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Failed to protect $DataDirectory ACLs" }
if (-not $SkipSecretPrompt) {
  & $exe configure-secrets --config $config
  if ($LASTEXITCODE -ne 0) { throw 'Secret configuration failed.' }
}

Write-Host 'Installed stopped service NailmaniaStockSync.'
Write-Host 'Next: run sql\grant-readonly.sql with approval, then doctor, once, review counts, and only then Start-Service.'
