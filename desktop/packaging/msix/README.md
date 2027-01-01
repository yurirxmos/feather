# Feather for the Microsoft Store (MSIX)

This folder holds the manifest template and tile assets for the Store channel of the Windows app.
The app build for the Store is a separate Cargo feature (`store`); the direct installer and the
Store package can be built from the same commit without sharing update or startup behavior.

## What the Store build changes

- **No own updater.** The `store` feature is built with
  `--no-default-features --features store`, so `tauri-plugin-updater` is not compiled, the
  `check_for_updates` command never calls an update feed (it answers "Updates are delivered by
  the Microsoft Store."), the tray and Settings have no "Check for Updates" entry, and
  `src-tauri/tauri.store.conf.json` sets `bundle.createUpdaterArtifacts` to `false`. Microsoft
  Store policy 10.2.5 requires Store packages to update through the Store. The direct build keeps
  its Tauri updater and feed unchanged.
- **Startup task instead of `HKCU\Run`.** `tauri-plugin-autostart` is not compiled into the Store
  build either. The manifest declares `windows.startupTask` (`TaskId="FeatherStartup"`,
  `Enabled="false"`) and the app never enables it automatically on launch: new installs start
  with "Open Feather at login" unchecked in the welcome guide, and checking that box (or the
  same toggle in Settings) calls WinRT `StartupTask.RequestEnableAsync`. It respects the system
  state: if the user disabled it in Task Manager (`DisabledByUser`) or policy disabled it
  (`DisabledByPolicy`), it is never re-enabled and the toggle reports why. Existing installs keep
  their current state. The direct build keeps the autostart plugin with the same unchecked guide
  checkbox.
- **Feather Plus headers.** Only Store builds send `X-Feather-Channel: store`; the direct build
  sends `direct` (macOS and Linux are always `direct`). Both also send `X-Feather-Version` as a
  normalized `X.Y.Z` (the MSIX package version is `X.Y.Z.0`; the header never includes `.0`), and
  only on Feather Plus requests, never to third-party providers.

## Build the Store channel locally

Prerequisites: Windows 10 1809 or later / Windows 11, Node.js 20+, Rust 1.88+, and the
[Microsoft WinApp CLI](https://github.com/microsoft/WinAppCli) pinned to **v0.9.0** (the CI
workflow downloads `winappcli-x64.zip` from that release and verifies
SHA-256 `6532dd5f90eadc348f9a781dd181ef12a5ccb090e561497c6b754d30ba235915`).

```powershell
# From desktop/ :
npm run build
$env:TAURI_CONFIG = Get-Content -Raw src-tauri/tauri.store.conf.json
cargo build --release --manifest-path src-tauri/Cargo.toml --no-default-features --features store
# Or let the script do the two steps and package:
pwsh -File scripts/pack-msix.ps1
```

`scripts/pack-msix.ps1` validates that `tauri.conf.json`'s version is strict numeric `X.Y.Z`
with each part `0..65535`, copies `target/release/feather-desktop.exe` into the staging folder as
`Feather.exe`, fills the manifest template, runs `winapp pack ... --no-sign`, and writes the
artifact plus a `.sha256` sidecar under `src-tauri/target/msix/`. The staging folder
(`src-tauri/target/msix/staging/`) is kept for loose-layout testing.

### Identity and the placeholder artifact

`Package.appxmanifest` keeps placeholder Partner Center values. Set the real ones in the
environment when building (never commit them as secrets):

| Variable | Manifest field | Example |
| --- | --- | --- |
| `MSIX_PACKAGE_NAME` | `Identity Name` | `12345Feather.Feather` |
| `MSIX_PUBLISHER` | `Identity Publisher` | `CN=<Partner Center GUID>` |
| `MSIX_PUBLISHER_DISPLAY_NAME` | `PublisherDisplayName` | `Feather` |

Without them the script builds with `Feather.Store.Placeholder` /
`CN=00000000-0000-0000-0000-000000000000`, names the artifact
`Feather-<version>-x64-unsigned-PLACEHOLDER.msix`, and writes
`PLACEHOLDER-NOT-PUBLISHABLE.txt` beside it and inside the staging folder. **That artifact is not
publishable**; it exists only for local/CI validation with no Store secrets. The Store re-signs
submissions, so the pipeline intentionally produces an unsigned package and never uploads or
submits anything.

Manifest capabilities are kept minimal: `runFullTrust` (required by a packaged Win32/Tauri app)
and `internetClient` (the app's own provider requests), plus the `windows.startupTask` extension.
No broad file-system or other capabilities are declared. If loopback sign-in (`127.0.0.1` for
Feather Plus OAuth) is exercised inside an installed package, verify it on a real package; only
add the loopback exemption if package testing shows it is needed, and document it here.

## Install and test locally

An unsigned `.msix` cannot be installed by double-clicking. Two supported ways to test locally:

1. **Loose layout (Developer Mode / sideloading enabled):**
   ```powershell
   Add-AppxPackage -Register "desktop\src-tauri\target\msix\staging\Package.appxmanifest"
   ```
   This registers the staging folder as a dev package using its manifest identity. Unregister
   with `Get-AppxPackage *Feather* | Remove-AppxPackage` (match the exact package name).
2. **Sign with a development certificate** (only for local testing; never commit a `.pfx`):
   ```powershell
   winapp pack desktop\src-tauri\target\msix\staging --manifest desktop\src-tauri\target\msix\staging\Package.appxmanifest --output .\Feather-dev.msix --generate-cert --publisher "<same CN as the manifest>"
   Add-AppxPackage .\Feather-dev.msix
   ```
   Adding a certificate to the trust store requires administrator rights; see the WinApp CLI
   security guidance.

### WebView2

The package uses the **Evergreen WebView2 Runtime** already present on the system; it does not
bundle a fixed runtime. Windows 11 includes it; Windows 10 1809+ needs the Evergreen WebView2
Runtime installed (Edge normally installs it). Test on a clean Windows 10 VM without WebView2 or
document it as a prerequisite; do not bundle a fixed-version runtime in this PR.

### Coexistence with the direct installer

The Store package and the direct (NSIS) installer have different identities and data locations:

- Both can be installed side by side, which would give two tray icons, two autostart entries and
  two copies competing for the same global shortcut. Installing the Store build should be tested
  with the direct build uninstalled; support guidance is to uninstall the direct build before
  installing from the Store (and vice versa) to avoid duplicates. Detecting the direct install
  and warning at launch is a follow-up for the Store submission.
- `app_config_dir` (settings JSON) and Windows Credential Manager entries are scoped to the
  package/user and may not be shared between the direct and Store builds. Treat "new account,
  upgrade of the Store package, and switching from the direct build" as test cases: sign in again
  if credentials are not carried over, and verify settings are found at the Store package's
  config path after upgrade.

## Support / test checklist before any Store submission

- Fresh Windows account: first launch does not enable login automatically; checking "Open Feather
  at login" in the welcome guide (or Settings) enables the packaged startup task, and `Settings >
  Apps > Startup` and Task Manager show Feather; turning it off in Task Manager keeps it off after
  relaunch (`DisabledByUser`); policy-disabled stays off (`DisabledByPolicy`) and the toggle
  reports why; the Settings toggle reflects the real system state. Existing installs keep their
  current startup state.
- Upgrade from a previous Store package version: settings and credentials remain available,
  startup task state is preserved, package version increases `X.Y.Z.0` monotonically.
- Providers and local/loopback OAuth work inside the installed package.
- 100% and 150% display scaling, light/dark, and Forced Colors for the Settings window.
- No "Check for Updates" item in the tray or Settings; the command only answers the Store
  message, and the minimum version warning only opens the Store; no updater network request is made or updater artifacts produced.
- Artifact is unsigned and placeholder identity is clearly marked; a real Partner Center
  identity build still produces an unsigned `.msix` for Store ingestion.
