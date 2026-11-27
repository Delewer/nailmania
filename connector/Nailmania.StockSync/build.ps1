[CmdletBinding()]
param(
  [string]$Configuration = 'Release'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$output = Join-Path $root 'artifacts'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $compiler)) {
  $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
}
if (-not (Test-Path -LiteralPath $compiler)) { throw 'The .NET Framework C# compiler was not found.' }

New-Item -ItemType Directory -Path $output -Force | Out-Null
$sources = Get-ChildItem -LiteralPath (Join-Path $root 'src') -Filter '*.cs' | ForEach-Object FullName
$arguments = @(
  '/nologo', '/target:exe', '/platform:anycpu', '/optimize+', '/warn:4', '/warnaserror+',
  ('/out:' + (Join-Path $output 'Nailmania.StockSync.exe')),
  '/reference:System.dll', '/reference:System.Core.dll', '/reference:System.Data.dll',
  '/reference:System.Net.Http.dll', '/reference:System.Runtime.Serialization.dll',
  '/reference:System.Security.dll', '/reference:System.ServiceProcess.dll'
) + $sources

& $compiler $arguments
if ($LASTEXITCODE -ne 0) { throw "C# compilation failed with exit code $LASTEXITCODE" }
Copy-Item -LiteralPath (Join-Path $root 'Nailmania.StockSync.exe.config') -Destination (Join-Path $output 'Nailmania.StockSync.exe.config') -Force
Copy-Item -LiteralPath (Join-Path $root 'config.example.json') -Destination (Join-Path $output 'config.example.json') -Force
Write-Host "Built $output\Nailmania.StockSync.exe ($Configuration)"

