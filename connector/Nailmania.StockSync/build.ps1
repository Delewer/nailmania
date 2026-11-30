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
$artifact = Join-Path $output 'Nailmania.StockSync.exe'
$artifactConfig = $artifact + '.config'
$artifactConfigTemplate = Join-Path $output 'config.example.json'
$artifactHashPath = $artifact + '.sha256'
$artifactConfigHashPath = $artifactConfig + '.sha256'
$artifactConfigTemplateHashPath = $artifactConfigTemplate + '.sha256'
$buildToken = [Guid]::NewGuid().ToString('N')
$stagedArtifact = Join-Path $output ("Nailmania.StockSync.$buildToken.tmp.exe")
$stagedArtifactHash = Join-Path $output ("Nailmania.StockSync.$buildToken.tmp.exe.sha256")
$stagedArtifactConfigHash = Join-Path $output ("Nailmania.StockSync.$buildToken.tmp.exe.config.sha256")
$stagedArtifactConfigTemplateHash = Join-Path $output ("config.example.$buildToken.tmp.json.sha256")

# Invalidate any previous build before compiling. A failed build must never leave
# stale executable/config/template set with checksums that could be packaged later.
$publishedSidecars = @($artifactHashPath, $artifactConfigHashPath, $artifactConfigTemplateHashPath)
Remove-Item -LiteralPath $publishedSidecars -Force -ErrorAction SilentlyContinue
foreach ($invalidatedSidecar in $publishedSidecars) {
  if (Test-Path -LiteralPath $invalidatedSidecar) {
    throw "Could not invalidate stale build checksum: $invalidatedSidecar"
  }
}

$sources = Get-ChildItem -LiteralPath (Join-Path $root 'src') -Filter '*.cs' | ForEach-Object FullName
$arguments = @(
  '/nologo', '/target:exe', '/platform:anycpu', '/optimize+', '/warn:4', '/warnaserror+',
  ('/out:' + $stagedArtifact),
  '/reference:System.dll', '/reference:System.Core.dll', '/reference:System.Data.dll',
  '/reference:System.Net.Http.dll', '/reference:System.Runtime.Serialization.dll',
  '/reference:System.Security.dll', '/reference:System.ServiceProcess.dll'
) + $sources

try {
  & $compiler $arguments
  if ($LASTEXITCODE -ne 0) { throw "C# compilation failed with exit code $LASTEXITCODE" }

  Copy-Item -LiteralPath (Join-Path $root 'Nailmania.StockSync.exe.config') -Destination $artifactConfig -Force
  Copy-Item -LiteralPath (Join-Path $root 'config.example.json') -Destination $artifactConfigTemplate -Force
  Copy-Item -LiteralPath $stagedArtifact -Destination $artifact -Force

  $artifactHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $artifact).Hash.ToUpperInvariant()
  $artifactConfigHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $artifactConfig).Hash.ToUpperInvariant()
  $artifactConfigTemplateHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $artifactConfigTemplate).Hash.ToUpperInvariant()
  Set-Content -LiteralPath $stagedArtifactHash -Value $artifactHash -Encoding ascii
  Set-Content -LiteralPath $stagedArtifactConfigHash -Value $artifactConfigHash -Encoding ascii
  Set-Content -LiteralPath $stagedArtifactConfigTemplateHash -Value $artifactConfigTemplateHash -Encoding ascii

  # All sidecars are published last. The executable checksum is the final
  # readiness marker; all consumers also require both configuration checksums.
  Move-Item -LiteralPath $stagedArtifactConfigTemplateHash -Destination $artifactConfigTemplateHashPath -Force
  Move-Item -LiteralPath $stagedArtifactConfigHash -Destination $artifactConfigHashPath -Force
  Move-Item -LiteralPath $stagedArtifactHash -Destination $artifactHashPath -Force
}
finally {
  Remove-Item -LiteralPath @($stagedArtifact, $stagedArtifactHash, $stagedArtifactConfigHash, $stagedArtifactConfigTemplateHash) -Force -ErrorAction SilentlyContinue
}
Write-Host "Built $output\Nailmania.StockSync.exe ($Configuration)"

