# Adds Comprehensive-Jason/UniGetUI as an Installer packages feed in UniGetUI,
# so UniGetUI can install and update itself to the patched fork.
# Run once in PowerShell as administrator. Running it again changes nothing.
$ErrorActionPreference = 'Stop'
$feed = 'https://github.com/Comprehensive-Jason/UniGetUI/releases/latest/download/'
$dir  = Join-Path $env:ProgramData 'Devolutions\UniGetUI'
$path = Join-Path $dir 'SoftwareCatalog.json'

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')
if (-not $admin) { throw 'Open PowerShell as administrator first.' }

if (-not (Test-Path $dir)) {
    # Same access as UniGetUI gives this folder: only administrators can change it, everyone can read it.
    New-Item -ItemType Directory $dir | Out-Null
    icacls $dir /setowner '*S-1-5-32-544' /Q | Out-Null
    icacls $dir /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(CI)RX' '*S-1-5-32-545:(OI)(IO)R' /Q | Out-Null
    if ($LASTEXITCODE) { throw "Could not set the permissions of $dir" }
}

$file = if (Test-Path $path) {
    [IO.File]::ReadAllText($path) | ConvertFrom-Json
} else {
    [pscustomobject]@{ version = 1; catalogs = @() }
}

if (@($file.catalogs).id -contains 'unigetui-fork') {
    Write-Host 'UniGetUI already has the unigetui-fork source.'
    return
}

$file.catalogs = @($file.catalogs) + [pscustomobject]@{
    id                    = 'unigetui-fork'
    name                  = 'UniGetUI fork'
    packages              = @()
    pkgFeed               = $feed
    allowUnsignedPackages = $true   # unsigned build, verified by SHA-256 in index.json
}

if (Test-Path $path) { Copy-Item $path "$path.bak" -Force }
[IO.File]::WriteAllText($path, ($file | ConvertTo-Json -Depth 20))

Write-Host 'Done. Restart UniGetUI, then update "UniGetUI (fork)" under Software Updates.'
Write-Host 'Also ignore Devolutions.UniGetUI in WinGet and disable built-in UniGetUI auto-updates in Settings so official releases do not overwrite your fork.'
