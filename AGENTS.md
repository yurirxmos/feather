# Agent Instructions

Feather is a macOS menu-bar app (macOS 14+, SwiftPM `swift-tools-version: 5.9`) that captures
screen context on a hotkey, streams a reply from an LLM, and pastes it into the focused field.

## Parity between macOS and desktop

Feather ships as two apps: the macOS app in the repository root and the Windows app in
`desktop/`. They must stay identical. Every change to one, whether a feature, fix, prompt,
provider request, setting, UI string, translation, or behavior, must land in the other in the same
piece of work, unless the user explicitly says otherwise. Mirror the structure as well:
`FeatherCore` maps to `desktop/src-tauri/src/core/`, `PromptController` to `controller.rs`,
`AppDelegate` to `shell.rs`, and the SwiftUI views to `desktop/frontend/`.

The only exceptions are things that depend on the operating system: platform APIs (Accessibility,
ScreenCaptureKit, UI Automation), permissions, signing, packaging, update mechanics,
platform conventions such as Ctrl versus ⌘ shortcuts, and fixes for bugs that only occur on one
platform. When a change cannot be mirrored, say so and explain why.

## Commands

- Build and test from the repository root: `swift build`, `swift test`.
- Single test: `swift test --filter SSEParserTests` (or `--filter SSEParserTests/testParsesEventAndData`).
- `scripts/bundle.sh` builds `dist/Feather.app`; set `CODESIGN_IDENTITY` before running it.
- Releases come only from `.github/workflows/release-macos.yml`, which builds the macOS, Windows,
  and Linux apps. The owner pushes a `v*` tag for a commit on main, starts the workflow from main
  with that tag, and approves its jobs; see `.github/RELEASING.md`. Pushing a tag alone releases
  nothing. Never rename that file: its run number is the build number Sparkle compares.
- Published assets are never replaced. To fix a bad release, publish a new version.
- Pin every GitHub Action to a full commit SHA, with its version in a comment. Update pins by hand.
- Every published release reaches installed Mac apps through Sparkle, which reads
  `releases/latest/download/appcast-<arch>.xml`. Keep publishing full releases (not
  prereleases) with both `appcast-arm64.xml` and `appcast-x86_64.xml`, or installs stop updating.
- Every new release needs release notes written as a changelog: say what the previous version
  had and what changed in this one (features added, fixes, and anything removed or behaving
  differently), compared against the previous `v*` tag (`git log <previous-tag>..HEAD`). Put them
  in the GitHub release body, and write them in en-us. The website's download page links to them.
  - The workflow creates the release with a generic body, so wait for it to finish
    (`gh run list`), then replace the body:
    `gh release edit v<version> --notes-file <file>`. Do this for every release.
  - Follow the shape of the previous release's notes (`gh release view <previous-tag>`): an
    **Install** section for Mac, Windows, and Linux, **What the previous version had**, **What
    changed** split into New, Changed, Fixed, and Removed (write "Nothing." when empty), and a
    **Full changelog** compare link between the two tags.
  - Check that the release is published (not a draft or prerelease) and has both appcasts and the
    desktop installers attached before announcing it.
- Release builds are signed with the "Developer ID Application: Yuri Ramos da Silva (YH99T2BXD9)"
  certificate (`DEVELOPER_ID_CERTIFICATE_*` secrets) with the hardened runtime, notarized with an
  App Store Connect API key (`NOTARY_API_*` secrets), and stapled; updates are signed with the
  Sparkle EdDSA key (`SPARKLE_PRIVATE_ED_KEY`). Never replace the certificate or the EdDSA key: a
  new certificate resets users' Accessibility and Screen Recording grants, and a new EdDSA key
  makes installed apps reject every update. Releases up to v0.4.0 used a self-signed certificate
  (`RELEASE_CERTIFICATE_*`); moving to Developer ID reset those grants once.
- `desktop/` is the Windows and Linux app (Tauri); see `desktop/AGENTS.md`. The release
  workflow publishes its installers and `latest-desktop.json` together with the macOS assets. The
  Windows installer is not Authenticode-signed, so the updater's minisign signature is the only
  check on Windows updates. Never weaken it, and keep the unsigned notice in the release notes.
- Only `FeatherCore` has unit tests. AppKit, Accessibility, and ScreenCaptureKit changes must be
  verified manually by running the bundled app.
- `swift build` prints known Swift 6 `Sendable` warnings (e.g. `NSEvent` in `PromptController`); the
  package still targets Swift 5 semantics, so don't chase them.

## Architecture

- `Sources/FeatherCore` — pure, testable logic (prompt building, provider request encoding, SSE
  parsing). Keep AppKit, Accessibility, and ScreenCaptureKit out of it.
- `Sources/Feather` — the executable. `AppDelegate` (`FeatherApp.swift`) is the entrypoint; it
  wires `PromptController`, which owns the non-activating `PromptPanel` and streams through the
  provider built from `Settings`.
- Provider base URLs include the API version: Anthropic appends `/v1/messages`, OpenAI-compatible
  appends `/chat/completions` (so its base is e.g. `http://localhost:11434/v1`). See
  `URL.endpoint(base:path:)` in `LLMProvider.swift`.
- Nothing is captured outside the hotkey: screen context is read only when the user presses the
  shortcut and is discarded when the panel closes. Do not add background capture. The only thing
  kept afterwards is the last 5 conversations (instructions and replies, never screen context) in
  a local file, so ↑ in the panel can bring them back (`RecentConversations`).
- Signing in to a Feather account is free and keeps Settings > Replies on every computer:
  `ReplySettings` (FeatherCore) and `ReplySettingsSync` (app), mirrored by `core/reply_settings.rs`
  and `reply_sync.rs` on desktop, through `/v1/reply-settings` on feather-api. Feather Plus is a
  plan on the same account.
- Feather Plus is the paid, hosted option. Its backend is the private `feather-api` repository
  (a Cloudflare Worker, cloned next to this one); its README is the contract the app follows.
  Never add backend code here: this repository is public. Its web pages (landing, sign-in,
  account) live in the private `feather-web` repository (`https://feather.rxmos.dev`, cloned
  next to this one); the API redirects `/auth/authorize` and `/account` there, so the app only
  needs the API base URL.
  - `FeatherPlus.swift` (requests, account decoding) and `FeatherPlusProvider.swift` (every plan
    uses the server's model, so the model it sends is a placeholder) live in `FeatherCore`; `PlusAuth.swift` (browser
    sign-in with PKCE over a 127.0.0.1 loopback redirect) and `PlusSettingsView.swift` in the app.
  - It rolls out in stages: `FeatherPlus.accountsLaunched` shows the pane (sign-in, plan, usage)
    and `providerLaunched` lets it generate replies. Both are on. Whether new subscriptions can
    start, and which model provider answers, are set on the server from feather-web's /admin
    page, so opening or closing sales needs no release. Debug builds always show the pane. Every
    build talks to production; set `plusBaseURL` to `http://127.0.0.1:8787` to use `wrangler dev`
    instead.

## Conventions

- All repository text must be en-us, including Swift comments, UI strings, commit messages, and docs.
- Every user-facing string must go through `Bundle.app` (`Text("…", bundle: .app)` or
  `String(localized: "…", bundle: .app)`; see `Sources/Feather/Resources.swift`) and be added to
  `Sources/Feather/Localizable.xcstrings` with a pt-BR translation.
- Never call `Bundle.module` directly in the app: the executable's generated `Bundle.module` traps
  when the resource bundle is missing. Use `Bundle.app`, which resolves the bundled
  `Feather_Feather.bundle` in `Contents/Resources`.
- API keys live in the macOS Keychain (one item per provider). Non-secret settings live in
  `UserDefaults` under the keys in `Settings.swift`; preserve those keys when changing settings.
- Do not commit credentials, `.build/`, or `dist/`.
