# Pre-publish test: installs the official Devolutions/UniGetUI release, points UniGetUI's
# SoftwareCatalog.json at a local loopback feed serving our built release, triggers an in-app
# self-update through UniGetUI itself (uniget.exe), and verifies the upgraded installation.
# Only run on a throwaway Windows machine (e.g. GitHub Actions runner or test VM), as administrator.
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $ReleaseDir,

    [Parameter(Mandatory)]
    [string] $BaseVersion,

    [Parameter(Mandatory)]
    [string] $TargetVersion
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$ReleaseDir = (Resolve-Path $ReleaseDir).Path
$failed = [Collections.Generic.List[string]]::new()

function Step([string]$Text) {
    Write-Host "`n== $(Get-Date -Format HH:mm:ss) $Text" -ForegroundColor Cyan
}

function Check([string]$What, [bool]$Ok, [string]$Detail = '') {
    $status = if ($Ok) { 'ok    ' } else { 'FAILED' }
    Write-Host "$status $What $(if ($Detail) { "($Detail)" })"
    if (-not $Ok) { $failed.Add("$What ($Detail)") }
}

function Wait-Until([int]$Seconds, [scriptblock]$Condition) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try {
            if (& $Condition) { return $true }
        } catch {}
        Start-Sleep -Milliseconds 500
    }
    return $false
}

$installDir = Join-Path $env:ProgramFiles 'UniGetUI'
$uniGetExe  = Join-Path $installDir 'UniGetUI.exe'
$unigetCli  = Join-Path $installDir 'uniget.exe'
$uninstallRegPaths = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{889610CC-4337-4BDB-AC3B-4F21806C0BDE}_is1',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\{889610CC-4337-4BDB-AC3B-4F21806C0BDE}_is1',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{889610CC-4337-4BDB-AC3B-4F21806C0BDE}_is1'
)
$sessionLog = Join-Path $env:TEMP 'UniGetUI\session.log'

function Get-InstalledDisplayVersion {
    foreach ($p in $uninstallRegPaths) {
        $v = (Get-ItemProperty -Path $p -ErrorAction SilentlyContinue).DisplayVersion
        if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
    }
    return ''
}

function Wait-ForIpcReady([int]$Seconds = 180) {
    return Wait-Until $Seconds {
        $raw = (& $unigetCli status 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) { return $false }
        $st = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($st.running -ne $true) { return $false }
        $appRaw = (& $unigetCli app status 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) { return $false }
        $app = $appRaw | ConvertFrom-Json -ErrorAction Stop
        return ($app.status -eq 'success')
    }
}

# Verify release dir has required assets
foreach ($req in @('index.json', 'UniGetUI.Installer.x64.exe')) {
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir $req))) {
        throw "Required release file missing: $ReleaseDir\$req"
    }
}

# 1. Download and silently install official Devolutions/UniGetUI v$BaseVersion
Step "Install official Devolutions/UniGetUI v$BaseVersion (machine-wide)"
$workDir = (New-Item -ItemType Directory -Force (Join-Path ([IO.Path]::GetTempPath()) "unigetui-selfupdate-test-$(Get-Random)")).FullName
$officialInstaller = Join-Path $workDir "official-UniGetUI-$BaseVersion.exe"
$urls = @(
    "https://github.com/Devolutions/UniGetUI/releases/download/v$BaseVersion/UniGetUI.Installer.x64.exe",
    "https://github.com/Devolutions/UniGetUI/releases/download/v$BaseVersion/UniGetUI.Installer.exe"
)
$downloaded = $false
foreach ($u in $urls) {
    try {
        Invoke-WebRequest -Uri $u -OutFile $officialInstaller
        $downloaded = $true
        Write-Host "Downloaded $u"
        break
    } catch {
        Write-Host "Skipping $u ($($_.Exception.Message))"
    }
}
if (-not $downloaded) { throw "Could not download official installer for v$BaseVersion" }

$instProc = Start-Process -FilePath $officialInstaller `
    -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /ALLUSERS /NoAutoStart /NoVCRedist /NoEdgeWebView /NoWinGet /NoDesktopShortcut' `
    -Wait -PassThru
Check 'official installer exits 0' ($instProc.ExitCode -eq 0) "exit=$($instProc.ExitCode)"
Check 'official UniGetUI.exe installed' (Test-Path $uniGetExe) $uniGetExe
$officialFileVer = (Get-Item $uniGetExe).VersionInfo.FileVersion
Check 'official version matches base' ($officialFileVer -like "$BaseVersion*") $officialFileVer

# 2. Start a loopback HTTP server serving $ReleaseDir (FeedLocation allows http://127.0.0.1)
Step "Start loopback HTTP feed server for $ReleaseDir"
$tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcp.Start()
$port = ([System.Net.IPEndPoint]$tcp.LocalEndpoint).Port
$tcp.Stop()
$feedUrl = "http://127.0.0.1:$port/"

$serverJob = Start-Job -ArgumentList $ReleaseDir, $feedUrl -ScriptBlock {
    param($dir, $prefix)
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add($prefix)
    $listener.Start()
    try {
        while ($listener.IsListening) {
            $ctx = $listener.GetContext()
            $rel = $ctx.Request.Url.AbsolutePath.TrimStart('/')
            if ([string]::IsNullOrEmpty($rel)) { $rel = 'index.json' }
            $file = Join-Path $dir $rel
            if (Test-Path -LiteralPath $file -PathType Leaf) {
                $bytes = [System.IO.File]::ReadAllBytes($file)
                $ctx.Response.StatusCode = 200
                $ctx.Response.ContentLength64 = $bytes.Length
                $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            } else {
                $ctx.Response.StatusCode = 404
            }
            $ctx.Response.OutputStream.Close()
        }
    } finally {
        $listener.Stop()
        $listener.Close()
    }
}

try {
    $feedReady = Wait-Until 15 {
        $r = Invoke-WebRequest -Uri "${feedUrl}index.json" -UseBasicParsing
        $r.StatusCode -eq 200
    }
    Check 'loopback feed serves index.json' $feedReady "${feedUrl}index.json"

    # 3. Configure SoftwareCatalog.json with loopback feed
    Step 'Write SoftwareCatalog.json pointing unigetui-fork at loopback feed'
    $catDir = Join-Path $env:ProgramData 'Devolutions\UniGetUI'
    New-Item -ItemType Directory -Force $catDir | Out-Null
    $catPath = Join-Path $catDir 'SoftwareCatalog.json'
    $catalog = [ordered]@{
        version  = 1
        catalogs = @(
            [ordered]@{
                id                    = 'unigetui-fork'
                name                  = 'UniGetUI fork'
                packages              = @()
                pkgFeed               = $feedUrl
                allowUnsignedPackages = $true
            }
        )
    }
    [IO.File]::WriteAllText($catPath, ($catalog | ConvertTo-Json -Depth 10))

    # 4. Launch official UniGetUI --headless and confirm it sees our fork update
    Step 'Start official UniGetUI --headless and check for fork update'
    if (Test-Path $sessionLog) { Remove-Item $sessionLog -Force -ErrorAction SilentlyContinue }
    $oldProc = Start-Process -FilePath $uniGetExe -ArgumentList '--headless' -PassThru
    $ipcReady = Wait-ForIpcReady 180
    Check 'official UniGetUI IPC is ready' $ipcReady "pid=$($oldProc.Id)"

    $sourcesOut = (& $unigetCli source list --manager installer 2>&1) -join "`n"
    Write-Host "Sources output:`n$sourcesOut"
    Check 'unigetui-fork source is listed' ($sourcesOut -match 'unigetui-fork') ''

    $updatesOut = (& $unigetCli package updates --manager installer --refresh 2>&1) -join "`n"
    Write-Host "Updates output:`n$updatesOut"
    Check 'official UniGetUI detects fork update' ($updatesOut -match 'Comprehensive-Jason\.UniGetUI' -and $updatesOut -match [regex]::Escape($TargetVersion)) $TargetVersion

    # 5. Trigger real in-app self-update through UniGetUI itself!
    Step "Trigger in-app self-update via uniget.exe package update -> $TargetVersion"
    $updOut = (& $unigetCli package update --manager installer --id Comprehensive-Jason.UniGetUI --detach 2>&1) -join "`n"
    Write-Host "Update trigger output:`n$updOut"
    Check 'update operation queued cleanly' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"

    # Wait for old process to exit and new binary version to be installed
    $oldExited = Wait-Until 180 { $oldProc.HasExited }
    Check 'installer terminated old UniGetUI.exe' $oldExited ''

    $verUpdated = Wait-Until 180 {
        if (-not (Test-Path $uniGetExe)) { return $false }
        $v = (Get-Item $uniGetExe).VersionInfo.FileVersion
        $innoRunning = @(Get-Process | Where-Object { $_.ProcessName -match 'UniGetUI\.Installer|unins|\.tmp' }).Count -gt 0
        ($v -eq $TargetVersion) -and (-not $innoRunning)
    }
    $newFileVer = if (Test-Path $uniGetExe) { (Get-Item $uniGetExe).VersionInfo.FileVersion } else { 'missing' }
    Check 'installed UniGetUI.exe upgraded to target version' ($newFileVer -eq $TargetVersion) "got=$newFileVer expected=$TargetVersion"

    $regVer = Get-InstalledDisplayVersion
    Check 'Apps & Features DisplayVersion upgraded' ($regVer -eq $TargetVersion) "got=$regVer expected=$TargetVersion"

    # Wait a few seconds to see whether post-install auto-started UniGetUI, then restart cleanly in --headless
    Start-Sleep -Seconds 5
    $restartedProcs = @(Get-Process UniGetUI -ErrorAction SilentlyContinue)
    Write-Host "Post-install running UniGetUI processes: $($restartedProcs.Count)"
    $restartedProcs | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    # 6. Boot upgraded UniGetUI --headless and verify integrity + 0 remaining updates
    Step 'Verify upgraded UniGetUI boots cleanly, passes integrity check, and reports 0 updates'
    if (Test-Path $sessionLog) { Remove-Item $sessionLog -Force -ErrorAction SilentlyContinue }
    $newProc = Start-Process -FilePath $uniGetExe -ArgumentList '--headless' -PassThru
    $newIpcReady = Wait-ForIpcReady 180
    Check 'upgraded UniGetUI IPC is ready' $newIpcReady "pid=$($newProc.Id)"

    $verifyScript = Join-Path $PSScriptRoot 'verify-integrity-tree.ps1'
    if (Test-Path -LiteralPath $verifyScript) {
        $intOk = $false; $intDetail = ''
        try {
            & $verifyScript -Path $installDir
            $intOk = $true
        } catch {
            $intDetail = $_.Exception.Message
        }
        Check 'IntegrityTree.json SHA-256 verification passed' $intOk $intDetail
    } else {
        Check 'IntegrityTree.json exists in install dir' (Test-Path (Join-Path $installDir 'IntegrityTree.json')) ''
    }

    $statusAfter = (& $unigetCli status 2>&1) -join "`n"
    Write-Host "Status after upgrade:`n$statusAfter"
    $stObj = $statusAfter | ConvertFrom-Json
    Check 'upgraded UniGetUI IPC reports running=true' ($stObj.running -eq $true) "build=$($stObj.buildNumber)"

    $instAfter = (& $unigetCli package installed --manager installer 2>&1) -join "`n"
    Write-Host "Installed after upgrade:`n$instAfter"
    Check 'upgraded UniGetUI matches itself in Installer feed' ($instAfter -match 'Comprehensive-Jason\.UniGetUI' -and $instAfter -match [regex]::Escape($TargetVersion)) ''

    $updAfter = (& $unigetCli package updates --manager installer --refresh 2>&1) -join "`n"
    Write-Host "Updates after upgrade:`n$updAfter"
    Check 'no update loop after upgrade' (-not ($updAfter -match 'Comprehensive-Jason\.UniGetUI')) ''

    & $unigetCli app quit 2>&1 | Out-Null
    Start-Sleep -Seconds 2
    Get-Process UniGetUI -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
} finally {
    Stop-Job -Job $serverJob -ErrorAction SilentlyContinue
    Remove-Job -Job $serverJob -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $workDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed.Count -gt 0) {
    if (Test-Path $sessionLog) {
        Write-Host "`n--- session.log tail ---" -ForegroundColor Yellow
        Get-Content $sessionLog -Tail 30
    }
    Write-Host "`nSELF-UPDATE TEST FAILED ($($failed.Count) check(s)):" -ForegroundColor Red
    $failed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}

Write-Host "`nALL SELF-UPDATE CHECKS PASSED." -ForegroundColor Green
