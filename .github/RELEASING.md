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

Windows updates are off in the app (`ENABLED` in `desktop/src-tauri/src/updates.rs`) until the
installer is code-signed. Turn them on only after that. Apps built with updates off never update
themselves, so their users have to download the first version that has them on.

Once on, Windows apps download what `latest-desktop.json` offers without asking, and install it when
the user quits. Apps from before this change install it as soon as they open. The workflow checks
the installer's Authenticode signature and lists Windows in that file only when the signature is
valid and comes from SignPath Foundation. Otherwise the installer is still published for manual
download, but installed Windows apps do not get the release.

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
