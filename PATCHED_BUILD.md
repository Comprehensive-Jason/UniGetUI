# Patched Windows Build (Avalonia GPU Memory Release on Hide)

This fork keeps zero modifications to upstream `Devolutions/UniGetUI` source files. Everything needed to build a patched Windows x64 NativeAOT installer lives in three standalone files:

- `patches/avalonia-dc8.patch`: Windows-only port of [dotnet-campus/Avalonia#8](https://github.com/dotnet-campus/Avalonia/pull/8) + [#11](https://github.com/dotnet-campus/Avalonia/pull/11) onto Avalonia 12.2+, releasing Skia/ANGLE/D3D11 GPU resources when `ServerCompositor._activeTargets.Count == 0` (when UniGetUI hides to the tray).
- `scripts/build-patched-windows.ps1`: bumps Avalonia to at least `12.2.2` in the working tree (pulling in [AvaloniaUI/Avalonia#23220](https://github.com/AvaloniaUI/Avalonia/pull/23220)), compiles the patched `Avalonia.Base.dll`, publishes the official Windows x64 NativeAOT build, compiles the unsigned Inno Setup installer (`UniGetUI.Installer.x64.exe`), and generates `index.json` with `UniGetUI.exe pkg-index`.
- `.github/workflows/build-patched-windows.yml`: runs the build on `windows-latest` and publishes `UniGetUI.Installer.x64.exe`, `index.json`, `UniGetUI.x64.zip`, and `avalonia-dc8.patch` as a GitHub Release.

Related upstream tracking:
- [Devolutions/UniGetUI#6084](https://github.com/Devolutions/UniGetUI/issues/6084)
- [AvaloniaUI/Avalonia#19122](https://github.com/AvaloniaUI/Avalonia/issues/19122)

## Keeping current with upstream

Because no upstream files are edited, you have two zero-conflict ways to track new upstream releases:

1. **GitHub Actions UI (no local git work needed):** open **Actions -> Build Patched Windows Installer -> Run workflow** with `upstream_ref: latest-release`. It checks out the newest release tag from `Devolutions/UniGetUI`, applies the patch, and publishes a new GitHub Release.
2. **Rebase the fork branch:**
   ```bash
   git fetch upstream
   git rebase upstream/main
   git push --force-with-lease
   ```

## Subscribing in UniGetUI's Software Catalog (`Installer packages`)

1. Disable UniGetUI's built-in Devolutions auto-updater in Settings (otherwise official Devolutions releases will overwrite the patched build).
2. Add this catalog entry to `%ProgramData%\Devolutions\UniGetUI\SoftwareCatalog.json` (or via the elevated Catalog Editor):
   ```json
   {
     "version": 1,
     "catalogs": [
       {
         "id": "unigetui-patched",
         "name": "UniGetUI (Patched)",
         "packages": [],
         "pkgFeed": "https://github.com/Comprehensive-Jason/UniGetUI/releases/latest/download/",
         "allowUnsignedPackages": true
       }
     ]
   }
   ```
