[CmdletBinding()]
param(
  [string]$InstallDirectory = "$env:ProgramFiles\Nailmania Stock Sync",
  [string]$DataDirectory = "$env:ProgramData\Nailmania\StockSync",
  [switch]$RemoveData
)

$ErrorActionPreference = 'Stop'
$serviceName = 'NailmaniaStockSync'
$service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
if ($service) {
  if ($service.Status -ne 'Stopped') { Stop-Service -Name $serviceName -Force }
  & sc.exe delete $serviceName | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Unable to delete service $serviceName" }
}
if (Test-Path -LiteralPath $InstallDirectory) {
  $resolved = [IO.Path]::GetFullPath($InstallDirectory)
  $expected = [IO.Path]::GetFullPath("$env:ProgramFiles\Nailmania Stock Sync")
  if ($resolved -ne $expected) { throw "Refusing unexpected install directory: $resolved" }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
if ($RemoveData -and (Test-Path -LiteralPath $DataDirectory)) {
  $resolved = [IO.Path]::GetFullPath($DataDirectory)
  $expected = [IO.Path]::GetFullPath("$env:ProgramData\Nailmania\StockSync")
  if ($resolved -ne $expected) { throw "Refusing unexpected data directory: $resolved" }
  Remove-Item -LiteralPath $resolved -Recurse -Force
  Write-Host 'Removed encrypted secrets, config and logs.'
} else {
  Write-Host "Preserved connector data at $DataDirectory"
}
