$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$request = [Console]::In.ReadToEnd() | ConvertFrom-Json
$name = 'codex-desktop-wsl-bridge'
$destination = Join-Path ([Environment]::GetFolderPath('LocalApplicationData'))     'Programs\CodexDesktopWslRouter\bin\codex-desktop-wsl-bridge.exe'
$registry = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', ($request.action -eq 'environment'))
if ($null -eq $registry) { throw 'Cannot open the current user environment registry key.' }

function Read-UserValue([string] $Key) {
    $registry.GetValue($Key, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
}

function Read-PathKind {
    if ($null -ne (Read-UserValue 'Path')) { $registry.GetValueKind('Path').ToString() }
}

try {
    $result = switch ($request.action) {
        'observe' {
            $packages = @(Get-AppxPackage -Name OpenAI.Codex | Where-Object {
                $_.PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' -and
                $_.Architecture -eq 'X64' -and -not $_.IsResourcePackage
            })
            [ordered]@{
                exe = $destination
                packageVersion = $(if ($packages.Count -eq 1) { $packages[0].Version.ToString() })
                userPathRaw = (Read-UserValue 'Path')
                userPathKind = (Read-PathKind)
                cliPath = (Read-UserValue 'CODEX_CLI_PATH')
                wslEnv = (Read-UserValue 'WSLENV')
                desktopRunning = (@(Get-Process ChatGPT -ErrorAction SilentlyContinue).Count -gt 0)
            }
        }
        'resolve' {
            $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
            $env:Path = [Environment]::ExpandEnvironmentVariables($machine + ';' + $request.userPathRaw)
            $ErrorActionPreference = 'Continue'
            $answers = @(& (Join-Path $env:SystemRoot 'System32\where.exe') $name 2>$null)
            $ErrorActionPreference = 'Stop'
            if ($LASTEXITCODE -gt 1) { throw "Windows command lookup failed ($LASTEXITCODE)." }
            @{ first = $(if ($answers.Count -gt 0) { $answers[0] }) }
        }
        'environment' {
            $key = switch ($request.field) {
                'cliPath' { 'CODEX_CLI_PATH' }
                'wslEnv' { 'WSLENV' }
                'userPathRaw' { 'Path' }
                default { throw 'Unsupported user environment field.' }
            }
            if ((Read-UserValue $key) -cne $request.expected) {
                throw "User environment changed since preflight: $key"
            }
            if ($key -eq 'Path' -and (Read-PathKind) -cne $request.expectedKind) {
                throw 'User PATH registry type changed since preflight.'
            }
            if ($null -eq $request.value) {
                $registry.DeleteValue($key, $false)
            } else {
                $kind = [Microsoft.Win32.RegistryValueKind]::String
                if ($key -eq 'Path' -and $request.kind -eq 'ExpandString') {
                    $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
                }
                $registry.SetValue($key, [string]$request.value, $kind)
            }
            @{ updated = $true }
        }
        'file' {
            $actual = $null
            if (Test-Path -LiteralPath $destination) {
                $item = Get-Item -LiteralPath $destination -Force
                if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw 'Windows bridge target is not a regular file.'
                }
                $actual = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
            }
            if ($actual -cne $request.expected) { throw 'Windows bridge bytes changed since preflight.' }
            if ($null -eq $request.source) {
                if ($null -ne $actual) { [IO.File]::Delete($destination) }
            } else {
                $parent = Split-Path -Parent $destination
                [void][IO.Directory]::CreateDirectory($parent)
                $item = Get-Item -LiteralPath $parent -Force
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'Windows bridge bin directory is a reparse point.'
                }
                $staged = Join-Path $parent ('.bridge-stage-' + [Guid]::NewGuid().ToString('N'))
                try {
                    [IO.File]::Copy($request.source, $staged, $false)
                    $hash = (Get-FileHash -LiteralPath $staged -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($hash -cne $request.sourceHash) { throw 'Windows bridge staged bytes failed verification.' }
                    if ($null -eq $actual) {
                        [IO.File]::Move($staged, $destination)
                    } else {
                        [IO.File]::Replace($staged, $destination, $null)
                    }
                } finally {
                    if ([IO.File]::Exists($staged)) { [IO.File]::Delete($staged) }
                }
            }
            @{ updated = $true }
        }
        'broadcast' {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DesktopRouterEnvironmentNotice {
    [DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, string l, uint f, uint t, out IntPtr r);
    public static bool Send() {
        IntPtr ignored;
        return SendMessageTimeout(new IntPtr(0xffff), 0x1a, IntPtr.Zero, "Environment", 2, 2000, out ignored) != IntPtr.Zero;
    }
}
'@
            @{ delivered = [DesktopRouterEnvironmentNotice]::Send() }
        }
        default { throw 'Unsupported Windows bridge operation.' }
    }
    $result | ConvertTo-Json -Compress
} finally {
    $registry.Dispose()
}
