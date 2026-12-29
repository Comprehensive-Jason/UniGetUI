#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Builds an unsigned Windows x64 NativeAOT UniGetUI installer and Installer Feeds index.json
    with Avalonia >= MinAvaloniaVersion patched to release GPU/ANGLE resources when all windows
    are hidden (port of dotnet-campus/Avalonia#8 + #11).

.DESCRIPTION
    Intended to be invoked from CI (or locally on Windows with MSVC + Inno Setup installed)
    against any upstream Devolutions/UniGetUI checkout without committing changes to upstream files.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $SourceDir,

    [Parameter(Mandatory)]
    [string] $PatchFile,

    [Parameter(Mandatory)]
    [string] $StampVersion,

    [string] $MinAvaloniaVersion = "12.2.2",

    [string] $MinTmdsDBusVersion = "0.94.1",

    [string] $Platform = "x64",

    [string] $OutputDir = ""
)

$ErrorActionPreference = 'Stop'

$SourceDir = (Resolve-Path $SourceDir).Path
$PatchFile = (Resolve-Path $PatchFile).Path
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $SourceDir "output"
}
New-Item -Path $OutputDir -ItemType Directory -Force | Out-Null
$OutputDir = (Resolve-Path $OutputDir).Path

$AvaloniaCsproj = Join-Path $SourceDir "src/UniGetUI.Avalonia/UniGetUI.Avalonia.csproj"
$TestsCsproj    = Join-Path $SourceDir "src/UniGetUI.Tests/UniGetUI.Tests.csproj"
$TuiCsproj      = Join-Path $SourceDir "src/UniGetUI.Tui/UniGetUI.Tui.csproj"

# 1. Determine target Avalonia version (>= MinAvaloniaVersion, keeping newer upstream versions).
$csprojText = Get-Content -LiteralPath $AvaloniaCsproj -Raw
$m = [regex]::Match($csprojText, 'Include="Avalonia"\s+Version="([^"]+)"')
if (-not $m.Success) {
    throw "Could not find Avalonia PackageReference in $AvaloniaCsproj"
}
$currentAvalonia = $m.Groups[1].Value
$targetAvalonia = $currentAvalonia
if ([version]($currentAvalonia -replace '-.*$', '') -lt [version]$MinAvaloniaVersion) {
    $targetAvalonia = $MinAvaloniaVersion
    Write-Host "Bumping Avalonia packages in working tree: $currentAvalonia -> $targetAvalonia" -ForegroundColor Cyan
    foreach ($f in @($AvaloniaCsproj, $TestsCsproj, $TuiCsproj)) {
        if (-not (Test-Path -LiteralPath $f)) { continue }
        $c = Get-Content -LiteralPath $f -Raw
        $c = [regex]::Replace(
            $c,
            '(Include="Avalonia(?:\.(?:Desktop|Fonts\.Inter|Themes\.Fluent|Headless))?"\s+Version=")[^"]+(")',
            "`${1}$targetAvalonia`${2}"
        )
        Set-Content -LiteralPath $f -Value $c -NoNewline
    }
} else {
    Write-Host "Upstream already uses Avalonia $currentAvalonia (>= $MinAvaloniaVersion); keeping it." -ForegroundColor Cyan
}

# Bump Tmds.DBus.Protocol if Avalonia >= 12.2 requires >= 0.94.1
$csprojText = Get-Content -LiteralPath $AvaloniaCsproj -Raw
$md = [regex]::Match($csprojText, 'Include="Tmds\.DBus\.Protocol"\s+Version="([^"]+)"')
if ($md.Success -and ([version]$md.Groups[1].Value -lt [version]$MinTmdsDBusVersion)) {
    Write-Host "Bumping Tmds.DBus.Protocol in working tree: $($md.Groups[1].Value) -> $MinTmdsDBusVersion" -ForegroundColor Cyan
    $csprojText = $csprojText -replace 'Include="Tmds\.DBus\.Protocol"\s+Version="[^"]+"', "Include=`"Tmds.DBus.Protocol`" Version=`"$MinTmdsDBusVersion`""
    Set-Content -LiteralPath $AvaloniaCsproj -Value $csprojText -NoNewline
}

# 2. Stamp version across UniGetUI.iss, CoreData.cs, SharedAssemblyInfo.cs
Push-Location $SourceDir
try {
    Write-Host "Stamping version $StampVersion..." -ForegroundColor Cyan
    & (Join-Path $SourceDir "scripts/set-version.ps1") -Version $StampVersion

    # 3. Restore UniGetUI dependencies so NuGet package cache has Avalonia $targetAvalonia
    $nugetRoot = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $HOME ".nuget/packages" }
    Write-Host "Restoring UniGetUI.Avalonia into NuGet cache ($nugetRoot)..." -ForegroundColor Cyan
    dotnet restore $AvaloniaCsproj `
        /p:Configuration=Release `
        /p:Platform=$Platform `
        /p:RuntimeIdentifier=win-$Platform `
        /p:WarningsNotAsErrors=NU1903
    if ($LASTEXITCODE -ne 0) { throw "dotnet restore failed ($LASTEXITCODE)" }

    $avaloniaPkgDir = Join-Path $nugetRoot "avalonia/$targetAvalonia"
    if (-not (Test-Path -LiteralPath $avaloniaPkgDir)) {
        throw "Restored Avalonia package directory not found at $avaloniaPkgDir"
    }

    # 4. Clone Avalonia at tag $targetAvalonia, apply patch, build patched Avalonia.Base.dll
    $tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
    $avaloniaSrc = Join-Path $tempRoot "avalonia-$targetAvalonia-src"
    if (Test-Path -LiteralPath $avaloniaSrc) { Remove-Item -LiteralPath $avaloniaSrc -Recurse -Force }

    Write-Host "Cloning AvaloniaUI/Avalonia at tag $targetAvalonia..." -ForegroundColor Cyan
    git clone --depth 1 --branch $targetAvalonia https://github.com/AvaloniaUI/Avalonia.git $avaloniaSrc
    if ($LASTEXITCODE -ne 0) { throw "git clone Avalonia $targetAvalonia failed" }

    Push-Location $avaloniaSrc
    try {
        git submodule update --init --depth 1 external/XamlX
        if ($LASTEXITCODE -ne 0) { throw "git submodule update external/XamlX failed" }

        Write-Host "Applying $PatchFile..." -ForegroundColor Cyan
        git apply --ignore-whitespace $PatchFile
        if ($LASTEXITCODE -ne 0) { throw "git apply failed on Avalonia $targetAvalonia" }

        # Remove Avalonia's global.json so the installed .NET 10 SDK is used cleanly.
        if (Test-Path -LiteralPath "global.json") { Remove-Item -LiteralPath "global.json" -Force }

        $avaloniaBaseCsproj = Join-Path $avaloniaSrc "src/Avalonia.Base/Avalonia.Base.csproj"
        $patchedHashes = @{}
        foreach ($tfm in @("net10.0", "net8.0")) {
            $destDll = Join-Path $avaloniaPkgDir "lib/$tfm/Avalonia.Base.dll"
            if (-not (Test-Path -LiteralPath $destDll)) { continue }

            Write-Host "Building patched Avalonia.Base.dll ($tfm, Version=$targetAvalonia)..." -ForegroundColor Cyan
            dotnet build $avaloniaBaseCsproj -c Release -f $tfm -p:Version=$targetAvalonia --nologo -v m
            if ($LASTEXITCODE -ne 0) { throw "Building Avalonia.Base ($tfm) failed ($LASTEXITCODE)" }

            $builtDll = Join-Path $avaloniaSrc "src/Avalonia.Base/bin/Release/$tfm/Avalonia.Base.dll"
            if (-not (Test-Path -LiteralPath $builtDll)) {
                throw "Expected built DLL at $builtDll"
            }

            $oldHash = (Get-FileHash -LiteralPath $destDll -Algorithm SHA256).Hash
            Copy-Item -LiteralPath $builtDll -Destination $destDll -Force
            $newHash = (Get-FileHash -LiteralPath $destDll -Algorithm SHA256).Hash
            if ($oldHash -eq $newHash) {
                throw "Patched Avalonia.Base.dll ($tfm) hash matches original; patch may not have taken effect."
            }
            $verInfo = (Get-Item -LiteralPath $destDll).VersionInfo.FileVersion
            Write-Host "Injected patched Avalonia.Base.dll ($tfm): FileVersion=$verInfo SHA256=$newHash (was $oldHash)" -ForegroundColor Green
            $patchedHashes[$tfm] = $newHash
        }

        if ($patchedHashes.Count -eq 0) {
            throw "No Avalonia.Base.dll target frameworks were replaced under $avaloniaPkgDir/lib"
        }
    } finally {
        Pop-Location
    }

    # 5. NativeAOT publish using the patched Avalonia.Base.dll in the NuGet cache
    $targetFramework = (
        dotnet msbuild $AvaloniaCsproj `
            /nologo `
            -getProperty:TargetFramework `
            /p:Configuration=Release `
            /p:Platform=$Platform `
            /p:RuntimeIdentifier=win-$Platform |
            Select-Object -Last 1
    ).Trim()
    if ([string]::IsNullOrWhiteSpace($targetFramework)) {
        throw "Could not resolve TargetFramework from MSBuild."
    }

    Write-Host "Publishing NativeAOT UniGetUI (win-$Platform, $targetFramework)..." -ForegroundColor Cyan
    dotnet publish $AvaloniaCsproj `
        --no-restore `
        /noLogo `
        /p:Configuration=Release `
        /p:Platform=$Platform `
        /p:RuntimeIdentifier=win-$Platform `
        /p:PublishProfile=Win-$Platform-NativeAot `
        /p:UseSharedCompilation=false `
        /p:BuildInParallel=false `
        /p:WarningsNotAsErrors=NU1903 `
        /m:1 `
        -v m
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish NativeAOT failed ($LASTEXITCODE)" }

    # Confirm NuGet did not overwrite our patched Avalonia.Base.dll during publish
    foreach ($tfm in $patchedHashes.Keys) {
        $destDll = Join-Path $avaloniaPkgDir "lib/$tfm/Avalonia.Base.dll"
        $afterHash = (Get-FileHash -LiteralPath $destDll -Algorithm SHA256).Hash
        if ($afterHash -ne $patchedHashes[$tfm]) {
            throw "Avalonia.Base.dll ($tfm) in NuGet cache changed during publish! Expected $($patchedHashes[$tfm]), got $afterHash."
        }
    }
    Write-Host "Verified patched Avalonia.Base.dll remained intact through NativeAOT publish." -ForegroundColor Green

    # 6. Stage unigetui_bin (matching upstream build-release.yml)
    $publishDir = Join-Path $SourceDir "src/UniGetUI.Avalonia/bin/$Platform/Release/$targetFramework/win-$Platform/publish"
    $stageDir = Join-Path $SourceDir "unigetui_bin"
    if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
    New-Item -Path $stageDir -ItemType Directory | Out-Null
    Get-ChildItem -LiteralPath $publishDir | Move-Item -Destination $stageDir -Force

    foreach ($req in @("UniGetUI.exe", "uniget.exe", "Assets/Utilities/UniGetUI.PolicyElevator.exe")) {
        if (-not (Test-Path -LiteralPath (Join-Path $stageDir $req) -PathType Leaf)) {
            throw "Required staged binary missing: unigetui_bin/$req"
        }
    }

    # Drop oversized PDBs (>1 MB), matching upstream build-release.yml
    Get-ChildItem -LiteralPath $stageDir -Filter "*.pdb" -File -Recurse |
        Where-Object { $_.Length -gt 1MB } |
        Remove-Item -Force

    # Refresh and verify IntegrityTree.json
    & (Join-Path $SourceDir "scripts/refresh-integrity-tree.ps1") -Path $stageDir -FailOnUnexpectedFiles

    # 7. Build unsigned Inno Setup installer
    Write-Host "Compiling unsigned Inno Setup installer (UniGetUI.Installer.$Platform.exe)..." -ForegroundColor Cyan
    & ISCC.exe /DUnsignedInstaller /DInstallerCompression=lzma/ultra64 "/FUniGetUI.Installer.$Platform" "/O$OutputDir" (Join-Path $SourceDir "UniGetUI.iss")
    if ($LASTEXITCODE -ne 0) { throw "ISCC.exe failed ($LASTEXITCODE)" }

    $installerExe = Join-Path $OutputDir "UniGetUI.Installer.$Platform.exe"
    if (-not (Test-Path -LiteralPath $installerExe)) {
        throw "Installer was not created at $installerExe"
    }

    # 8. Build portable zip
    $zipPath = Join-Path $OutputDir "UniGetUI.$Platform.zip"
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Compress-Archive -Path (Join-Path $stageDir "*") -DestinationPath $zipPath -CompressionLevel Optimal

    # 9. Build UniGetUI Installer Feeds index.json (for custom GitHub Releases pkgFeed)
    $feedDir = Join-Path $OutputDir "feed"
    if (Test-Path -LiteralPath $feedDir) { Remove-Item -LiteralPath $feedDir -Recurse -Force }
    New-Item -Path $feedDir -ItemType Directory | Out-Null

    $feedExe = Join-Path $feedDir "UniGetUI.Installer.$Platform.exe"
    Copy-Item -LiteralPath $installerExe -Destination $feedExe -Force

    # Place official app icon alongside installer so pkg-index references it consistently.
    $srcIcon = Join-Path $SourceDir "src/SharedAssets/Assets/Images/icon.png"
    if (Test-Path -LiteralPath $srcIcon) {
        Copy-Item -LiteralPath $srcIcon -Destination (Join-Path $feedDir "UniGetUI.Installer.$Platform.png") -Force
    }

    $manifest = [ordered]@{
        id                 = "Comprehensive-Jason.UniGetUI"
        name               = "UniGetUI (fork)"
        version            = $StampVersion
        architectures      = @($Platform)
        uninstallKey       = "{889610CC-4337-4BDB-AC3B-4F21806C0BDE}_is1"
        displayName        = "UniGetUI"
        publisher          = "Devolutions Inc."
        installArguments   = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /NoVCRedist /NoEdgeWebView /NoWinGet /NoRedirectionGuard /NoDesktopShortcut"
        uninstallArguments = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART"
        scope              = "machine"
    }
    $manifestPath = Join-Path $feedDir "UniGetUI.Installer.$Platform.json"
    $manifest | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $manifestPath -Encoding utf8NoBOM

    Write-Host "Generating Installer Feeds index.json via built UniGetUI.exe pkg-index..." -ForegroundColor Cyan
    # UniGetUI.exe is a WinExe subsystem binary, so Start-Process -Wait is required to avoid racing its file write.
    $pkgProc = Start-Process -FilePath (Join-Path $stageDir "UniGetUI.exe") -ArgumentList @("pkg-index", $feedDir) -Wait -NoNewWindow -PassThru
    if ($pkgProc.ExitCode -ne 0) { throw "UniGetUI.exe pkg-index failed ($($pkgProc.ExitCode))" }

    $indexPath = Join-Path $feedDir "index.json"
    if (-not (Test-Path -LiteralPath $indexPath)) {
        throw "index.json was not generated at $indexPath"
    }
    Copy-Item -LiteralPath $indexPath -Destination (Join-Path $OutputDir "index.json") -Force
    Write-Host "Generated index.json:" -ForegroundColor Green
    Get-Content -LiteralPath $indexPath

    # Copy any icon file alongside index.json into OutputDir
    Get-ChildItem -LiteralPath $feedDir -File | Where-Object { $_.Extension -in @(".png", ".ico", ".jpg") } | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $OutputDir $_.Name) -Force
    }

    Write-Host "Build complete. Outputs in ${OutputDir}:" -ForegroundColor Green
    Get-ChildItem -LiteralPath $OutputDir -File | Select-Object Name, Length | Format-Table -AutoSize
} finally {
    Pop-Location
}
