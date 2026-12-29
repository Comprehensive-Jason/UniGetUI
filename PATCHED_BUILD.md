# Patched Windows Build (Avalonia GPU Memory Release on Hide)

This fork keeps zero modifications to upstream `Devolutions/UniGetUI` source files. Everything lives in standalone files so rebasing onto upstream stays conflict-free:

- `patches/avalonia-dc8.patch`: Windows-only port of [dotnet-campus/Avalonia#8](https://github.com/dotnet-campus/Avalonia/pull/8) + [#11](https://github.com/dotnet-campus/Avalonia/pull/11) onto Avalonia 12.2+, releasing Skia/ANGLE/D3D11 GPU resources when `ServerCompositor._activeTargets.Count == 0` (when UniGetUI hides to the tray).
- `scripts/build-patched-windows.ps1`: bumps Avalonia to at least `12.2.2` in the working tree (pulling in [AvaloniaUI/Avalonia#23220](https://github.com/AvaloniaUI/Avalonia/pull/23220)), compiles the patched `Avalonia.Base.dll`, publishes the Windows x64 NativeAOT build, compiles the unsigned Inno Setup installer (`UniGetUI.Installer.x64.exe`), and generates `index.json` with `UniGetUI.exe pkg-index`.
- `scripts/test-fork-self-update.ps1`: pre-publish Windows test gate that installs the official `Devolutions/UniGetUI` release, points UniGetUI at a loopback feed serving the new build, updates UniGetUI to the fork through UniGetUI itself (`uniget.exe`), and verifies version, `IntegrityTree.json`, and zero update loop before anything is published.
- `scripts/setup-unigetui.ps1`: one-line setup script that adds `unigetui-fork` to `%ProgramData%\Devolutions\UniGetUI\SoftwareCatalog.json`.
- `.github/workflows/build-patched-windows.yml`: checks daily for a newer upstream `Devolutions/UniGetUI` release (and runs on pushes to the fork files or manual dispatch), builds, runs the self-update gate, and publishes the GitHub Release + `index.json`.

Related upstream tracking:
- [Devolutions/UniGetUI#6084](https://github.com/Devolutions/UniGetUI/issues/6084)
- [AvaloniaUI/Avalonia#19122](https://github.com/AvaloniaUI/Avalonia/issues/19122)

## Install / update from inside UniGetUI

Run once in PowerShell as administrator, restart UniGetUI, and update **UniGetUI (fork)** under Software Updates:

```powershell
irm https://raw.githubusercontent.com/Comprehensive-Jason/UniGetUI/main/scripts/setup-unigetui.ps1 | iex
```

Also ignore `Devolutions.UniGetUI` in WinGet and disable UniGetUI's built-in auto-updater in Settings (`DisableAutoUpdateWingetUI`) so official releases do not overwrite your fork.

## Keeping current with upstream

- **Automatic:** the workflow checks `Devolutions/UniGetUI` once a day (`cron`) and automatically builds, tests, and publishes `<upstream>.1` whenever a newer official release appears.
- **Manual:** run **Actions -> Build Patched Windows Installer -> Run workflow** (leaving `patch_revision` blank auto-increments the 4th version digit).
- **Rebasing the fork branch:**
  ```bash
  git fetch upstream
  git rebase upstream/main
  git push --force-with-lease
  ```
