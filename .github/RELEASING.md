# Releasing

One workflow, [`release-macos.yml`](workflows/release-macos.yml), builds, signs, and publishes the
macOS, Windows, and Linux apps. Only the owner can release.

1. [Choose the version](#choosing-the-version) and complete the
   [update compatibility checklist](#update-compatibility-checklist). Once the owner approves both,
   tag a commit that is on `main`: `git tag v1.2.3 <commit> && git push origin v1.2.3`.
2. Start the workflow from `main`: `gh workflow run release-macos.yml --ref main -f tag=v1.2.3`.
3. Approve the `release` environment twice: once for the builds, and again to publish.
4. Replace the generic release notes with the changelog.

Every asset is attached before the release becomes public and is never replaced afterwards. The
workflow stops if the release already exists. If a release is bad, publish a new version.

## Choosing the version

Choose the version before each tag. The largest change since the last tag decides it.

### Criteria

- **Patch** (`1.2.3` to `1.2.4`): only fixes, no new visible feature.
- **Minor** (`1.2.3` to `1.3.0`): a new visible feature, or a visible change that stays compatible.
- **Major** (`1.2.3` to `2.0.0`): breaks something for the user, such as lost settings, a removed API
  or platform, or an incompatible data format. A change that requires the user to act to keep their
  data or access (losing settings, a key, or a sign-in) is major too, and always goes to the owner
  before the tag.

### Who decides

Dev prepares the tag and recommends the version. The owner approves both before the tag is created.

### Before each tag

1. List the pull requests merged since the last tag:
   `git fetch origin --tags && git log --first-parent --oneline v1.2.3..origin/main`.
2. Classify each one as patch, minor, or major. Internal changes, such as CI or docs, count as patch.
3. Propose the version with one line of reason, for example: "1.3.0: #12 adds a visible feature, and
   nothing breaks."

### Published tags

Never reuse, move, or rewrite a published tag. A release is immutable: to correct one, publish a new
version.

### Note on v1.0.19

v1.0.19 has new features (the Microsoft Store channel, onboarding changes, and clearer error
messages), so by these criteria it should have been 1.1.0. Do not renumber it. The next release
decides its own version by this rule.

## Update compatibility checklist

v1.0.19 listed only `linux-x86_64` in `latest-desktop.json`, and installed 1.0.18 on Windows showed
an error for the missing platform. Installed versions cannot be fixed, so check them first.

- [ ] **Before merge or tag, write an impact list.** The owner approves it. It covers:
  - the platforms that `latest-desktop.json` will list;
  - what each older version still in use does with that file, on each platform;
  - whether users need a manual download, and which ones.
- [ ] **Before the tag, test the manifest against an installed older build**, such as 1.0.18. Check
  for updates from the tray menu, because the check at launch does not show errors. If the older
  build shows an error, the release does not go out.
- [ ] **Do not merge and release in the same step when installed users are affected.** Merge first,
  then complete the test above and get the owner's approval before the tag.

The workflow writes `latest-desktop.json` only after the tag, and installed apps read only the
published one. If the new file will list the same platforms as the published one, test against the
published one. Otherwise, serve a draft with the planned platforms and version at the feed URL on a
test machine.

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
