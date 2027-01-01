# Feather for Windows and Linux

This directory contains Feather's Windows and Linux app, built with
[Tauri](https://v2.tauri.app). The macOS app remains in the repository root and
is not built from here. Both apps send the same prompt and requests, and the
desktop app follows the macOS app's behavior:

- A global shortcut (Ctrl+Shift+Space by default) opens a floating panel at the
  bottom of the screen, centered on the window you were using.
- On demand only, Feather reads the app name, window title, focused field,
  selection, and window text, and can attach a screenshot of the window.
- Replies stream from OpenCode Go, OpenAI, Claude, or Feather Plus. Follow-up
  instructions refine the reply, and Enter pastes it into the field you were
  typing in. The clipboard is restored afterward.
- Settings, a tray menu, pt-BR translations, and signed automatic updates.

Windows and Linux render the same interface with the same bundled font (Inter, SIL OFL, in
`frontend/fonts`), so the text looks alike on both.

## Platform support

| Capability | Windows | Linux X11 | Linux Wayland |
| --- | --- | --- | --- |
| Panel, generation | Yes | Yes | Yes |
| Shortcut | Global shortcut | Global shortcut | Your desktop's keyboard settings run `feather --prompt`, or use the tray menu |
| Focused field and window text | UI Automation | AT-SPI | AT-SPI |
| Window screenshot | `PrintWindow` | X11 `GetImage` | No |
| Paste into the focused field | `SendInput` | XTest | No, copies instead |

Wayland does not let one app look at or type into another, so there Feather reads the app in
front through accessibility and copies each reply for you to paste. It also gives apps no global
shortcut: add one in your desktop's keyboard settings that runs Feather with `--prompt`, which
opens the prompt in the running instance. Settings > System shows what works in the current
session. The Linux adapter is `src-tauri/src/platform/linux.rs`, and `platform/session.rs`
tells X11 from Wayland.

The Linux adapter has been type-checked and linted in CI, but its behavior has not been tested on
real X11 and Wayland desktops yet. Try it on the one you use before relying on it.

## Run

Install Node.js 20 or later, Rust 1.88 or later, and the platform prerequisites
required by [Tauri](https://v2.tauri.app/start/prerequisites/). On Linux, also
install `libdbus-1-dev` for the Secret Service credential store. Then run:

```sh
npm install
npm run tauri dev
```

On macOS, the app runs with stub platform adapters: it captures and pastes
nothing, which is enough to work on the UI and providers.

## Check

```sh
npm run build
cargo clippy --manifest-path src-tauri/Cargo.toml --all-targets -- -D warnings
cargo test --manifest-path src-tauri/Cargo.toml
```

The Microsoft Store build is a separate Cargo feature; check it without the default features so
the updater and autostart plugins stay out:

```sh
cargo clippy --manifest-path src-tauri/Cargo.toml --no-default-features --features store --all-targets -- -D warnings
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --features store
```

## Microsoft Store (MSIX)

The Store package is built from the `store` Cargo feature (`--no-default-features --features store`)
and packaged as an unsigned x64 `.msix` with the pinned Microsoft WinApp CLI. It updates only
through the Microsoft Store (policy 10.2.5): the Tauri updater is not compiled, the tray/Settings
have no update check, and no updater artifacts are generated. Login startup uses the package's
`windows.startupTask` (WinRT `StartupTask`) instead of `HKCU\Run`; the welcome guide checkbox
starts unchecked and the user's or policy's disabled state is never overridden. The direct build
keeps its updater and autostart plugin with the same unchecked guide checkbox.

`scripts/pack-msix.ps1` builds and packages the Store channel locally (placeholder Partner
Center identity by default, `--no-sign`, never submits or uploads anything).
`.github/workflows/store-msix.yml` runs the same packaging in CI and uploads the unsigned
placeholder MSIX as a build artifact; it uses no Store secrets or release permissions. See
[`packaging/msix/README.md`](packaging/msix/README.md) for the manifest, placeholder identity,
unsigned local install (loose layout or a dev certificate), the WebView2 Evergreen requirement,
coexistence with the direct installer, and the Store submission test checklist.

## Release

`.github/workflows/release-macos.yml` builds the Windows installer and the Linux AppImage and
publishes them, with the `latest-desktop.json` update feed, in the same release as the macOS app
(see [Releasing](../.github/RELEASING.md)). Updates are signed with the `TAURI_SIGNING_PRIVATE_KEY`
secret and verified with the public key in `src-tauri/tauri.conf.json`; the AppImage updates itself
the same way.

The Windows installer is not Authenticode-signed, so SmartScreen warns on first install. Updates do
not depend on that signature: the app verifies each one with its built-in public key. The installer
can also be downloaded by hand from https://feather.rxmos.dev/download.
On Windows, Feather downloads an update and verifies its signature while it runs, and installs it
only when the user quits. It never restarts the app, and Windows shutdown or sign-out installs nothing.

On launch, Feather asks `GET /v1/version` on `feather-api` for the platform's minimum version. Below
it, a dialog offers to update: with the automatic update when there is one, otherwise by opening the
download page (the Microsoft Store in the Store build), whose address is fixed in the code. It only
warns. Without a minimum, which is the default, or when the request fails, nothing happens.
