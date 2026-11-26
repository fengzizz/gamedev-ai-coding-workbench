param(
    [Parameter(Mandatory = $true)]
    [string] $OutputDirectory
)

$ErrorActionPreference = 'Stop'
if ($OutputDirectory -notmatch '^[A-Za-z]:[\\/]') {
    throw 'The build output must be a Windows absolute path.'
}
$source = Join-Path $PSScriptRoot 'CodexDesktopWslBridge.cs'
$compiler = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$null = New-Item -ItemType Directory -Force -Path $OutputDirectory
$name = 'codex-desktop-wsl-bridge.exe'
$output = Join-Path $OutputDirectory $name
$metadataPath = Join-Path $OutputDirectory 'windows-bridge-build.json'
$stage = Join-Path $OutputDirectory ('.bridge-build-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $stage
try {
    $stagedOutput = Join-Path $stage $name
    & $compiler /nologo /target:exe /platform:x64 /optimize+ ("/out:" + $stagedOutput) $source
    if ($LASTEXITCODE -ne 0) { throw "Bridge compilation failed ($LASTEXITCODE)." }
    $bytes = [IO.File]::ReadAllBytes($stagedOutput)
    $pe = [BitConverter]::ToInt32($bytes, 0x3c)
    if ([BitConverter]::ToUInt32($bytes, $pe) -ne 0x4550 -or
        [BitConverter]::ToUInt16($bytes, $pe + 4) -ne 0x8664) {
        throw 'Bridge output is not an x64 PE executable.'
    }
    $metadata = [ordered]@{
        schemaVersion = 1
        fileName = $name
        architecture = 'x64'
        compilerVersion = (Get-Item -LiteralPath $compiler).VersionInfo.ProductVersion
        sourceSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $source).Hash.ToLowerInvariant()
        sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $stagedOutput).Hash.ToLowerInvariant()
    }
    $stagedMetadata = Join-Path $stage 'windows-bridge-build.json'
    [IO.File]::WriteAllText($stagedMetadata, ($metadata | ConvertTo-Json) + [Environment]::NewLine,
        (New-Object Text.UTF8Encoding($false)))
    [IO.File]::Copy($stagedOutput, $output, $true)
    [IO.File]::Copy($stagedMetadata, $metadataPath, $true)
    Write-Output "windows_bridge=$output"
    Write-Output "windows_bridge_sha256=$($metadata.sha256)"
} finally {
    [IO.Directory]::Delete($stage, $true)
}
