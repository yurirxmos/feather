# Releasing

One workflow, [`release-macos.yml`](workflows/release-macos.yml), builds, signs, and publishes the
macOS, Windows, and Linux apps. Only the owner can release.

1. Tag a commit that is on `main`: `git tag v1.2.3 <commit> && git push origin v1.2.3`.
2. Start the workflow from `main`: `gh workflow run release-macos.yml --ref main -f tag=v1.2.3`.
3. Approve the `release` environment twice: once for the builds, and again to publish.
4. Replace the generic release notes with the changelog.

Every asset is attached before the release becomes public and is never replaced afterwards. The
workflow stops if the release already exists. If a release is bad, publish a new version.

## Windows updates

Windows updates are on (`ENABLED` in `desktop/src-tauri/src/updates.rs`), and every release lists
Windows in `latest-desktop.json`. The installer is **not Authenticode-signed**. The owner accepted
that risk: the only proof that an update is genuine is its minisign signature, which the app checks
with the public key in `desktop/src-tauri/tauri.conf.json` before it keeps the file. The test
`update_that_fails_verification_is_never_installed` covers tampered files and files signed with
another key. Never release while it fails.

- Versions 1.0.19 and 1.0.20 were built with updates off and never update themselves. Their users
  have to download a newer version by hand.
- Versions 1.0.18 and older install an update as soon as they open, and then restart.
- Newer versions download the update while they run and install it when the user quits.

`feather-api` can set a minimum version for Windows, and older apps that know the check then warn on
launch. Set it only after that version, or a newer one, is published here and in the Microsoft Store.

While the installer is unsigned, the release notes must say so, say that updates are verified with
Feather's own key, and link to the installer for manual download. The workflow adds this notice;
keep it when you replace the generic notes.

### Update signing key

The private key (`TAURI_SIGNING_PRIVATE_KEY`) signs Windows and Linux updates. Anyone who has it and
can publish a release can run code on users' computers, so keep it only in the `release` environment
and the owner's offline backup, and give nobody but the owner access. The public key is not secret
and has to be built into the app.

- **Rotation:** installed apps trust one key. Publish a version that is signed with the old key and
  has the new public key in `tauri.conf.json`, then sign later versions with the new key. Apps that
  skip that version reject later updates and need a manual download.
- **Revocation:** there is no remote revocation. If the key leaks, delete the secret and stop
  releasing. Then publish a version with a new key pair and ask users to download it by hand:
  installed apps still trust the leaked key, and reject updates signed with the new one.

## GitHub settings

The workflow relies on these settings. The owner applies them by hand, before the first release that
uses this workflow. Without them GitHub creates an unprotected `release` environment on the first
run, and nothing waits for approval.

**Settings > Environments > `release`**

- Required reviewers: the owner. Leave "Prevent self-review" off, because the owner also starts the
  workflow.
- Turn off "Allow administrators to bypass configured protection rules".
- Deployment branches and tags: "Selected branches and tags", with only the branch `main`.
- Environment secrets:

  | Secret | Used by |
  | --- | --- |
  | `DEVELOPER_ID_CERTIFICATE_BASE64`, `DEVELOPER_ID_CERTIFICATE_PASSWORD` | `build-macos` |
  | `NOTARY_API_KEY`, `NOTARY_API_KEY_ID`, `NOTARY_API_ISSUER_ID` | `build-macos` |
  | `TAURI_SIGNING_PRIVATE_KEY`, `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` | `build-windows`, `build-linux` |
  | `SIGNPATH_API_TOKEN` (when Windows signing is set up) | `build-windows` |
  | `SPARKLE_PRIVATE_ED_KEY` | `publish` |

- Environment variable: `SIGNPATH_ORGANIZATION_ID` (when Windows signing is set up).

GitHub never shows a stored secret again, so fill these in from the original files. Then delete the
repository secrets with the same names, and the unused `RELEASE_CERTIFICATE_BASE64` and
`RELEASE_CERTIFICATE_PASSWORD`. Do not delete `SPARKLE_PRIVATE_ED_KEY` or `TAURI_SIGNING_PRIVATE_KEY`
from the repository without a copy somewhere else: installed apps reject updates signed with any
other key.

**Settings > Rules > Rulesets > New tag ruleset**

- Enforcement: Active. Target tags: `v*`.
- Rules: restrict creations, restrict updates, restrict deletions, and block force pushes.
- Bypass list: the Repository admin role only, which is the owner. Do not add GitHub Actions or any
  app.

**Settings > General > Releases**

- Turn on release immutability, so GitHub also refuses changes to published assets and their tags.
