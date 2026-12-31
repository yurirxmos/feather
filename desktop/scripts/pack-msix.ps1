# Builds the Feather Store channel and packages it as an UNSIGNED x64 MSIX with the Microsoft
# WinApp CLI (v0.9.0 pinned in .github/workflows/store-msix.yml). Nothing here uploads to the
# Microsoft Store or signs with a real certificate: the Store re-signs Store submissions, and the
# artifact this script writes is only for local testing / CI inspection.
#
# Usage (from anywhere, on Windows with Node, Rust and winapp in PATH):
#   pwsh -File desktop/scripts/pack-msix.ps1
#   pwsh -File desktop/scripts/pack-msix.ps1 -SkipBuild      # reuse an existing release build
#
# Identity comes from Partner Center when set in the environment (no secrets are read from git):
#   MSIX_PACKAGE_NAME           Package identity Name (for example "12345Feather.Feather")
#   MSIX_PUBLISHER              Publisher: "CN=<Partner Center GUID>"
#   MSIX_PUBLISHER_DISPLAY_NAME Publisher display name
# Without them the manifest keeps obvious placeholders and the artifact is named PLACEHOLDER; that
# package is NOT publishable and is only for local/CI builds.

[CmdletBinding()]
param(
    [string]$OutputDir = "",
    [switch]$SkipBuild,
    [string]$WinApp = "winapp"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$desktop = Split-Path -Parent $PSScriptRoot
$srcTauri = Join-Path $desktop "src-tauri"
$configPath = Join-Path $srcTauri "tauri.conf.json"

# Validate the app version as strict SemVer X.Y.Z and map it to the MSIX four-part X.Y.Z.0.
$config = Get-Content -Raw -Path $configPath | ConvertFrom-Json
$version = [string]$config.version
if ($version -notmatch '^(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})$') {
    throw "tauri.conf.json version '$version' is not strict X.Y.Z; the Store package version needs numeric X.Y.Z."
}
$versionParts = $version.Split('.')
foreach ($part in $versionParts) {
    if ([int]$part -gt 65535) {
        throw "tauri.conf.json version '$version' has a component above 65535; MSIX cannot represent it."
    }
}
$packageVersion = "$version.0"

$placeholder = $true
$packageName = $env:MSIX_PACKAGE_NAME
$publisher = $env:MSIX_PUBLISHER
$publisherDisplayName = $env:MSIX_PUBLISHER_DISPLAY_NAME
if ([string]::IsNullOrWhiteSpace($packageName)) { $packageName = "Feather.Store.Placeholder" } else { $placeholder = $false }
if ([string]::IsNullOrWhiteSpace($publisher)) { $publisher = "CN=00000000-0000-0000-0000-000000000000" } else { $placeholder = $false }
if ([string]::IsNullOrWhiteSpace($publisherDisplayName)) { $publisherDisplayName = "Feather" }
if ($packageName -notmatch '^[A-Za-z0-9][A-Za-z0-9.\-]*$') {
    throw "MSIX_PACKAGE_NAME '$packageName' is not a valid package identity Name."
}
if ($publisher -notmatch '^CN=.+') {
    throw "MSIX_PUBLISHER '$publisher' must start with CN= (the Partner Center publisher)."
}

if (-not $SkipBuild) {
    Push-Location $desktop
    try {
        npm run build
        if ($LASTEXITCODE -ne 0) { throw "npm run build failed." }
        # Merge the Store config (createUpdaterArtifacts=false) through tauri-build's TAURI_CONFIG.
        $env:TAURI_CONFIG = Get-Content -Raw -Path (Join-Path $srcTauri "tauri.store.conf.json")
        cargo build --release --manifest-path (Join-Path $srcTauri "Cargo.toml") --no-default-features --features store
        if ($LASTEXITCODE -ne 0) { throw "cargo build for the store channel failed." }
    } finally {
        Remove-Item Env:TAURI_CONFIG -ErrorAction SilentlyContinue
        Pop-Location
    }
}

$exe = Join-Path $srcTauri "target\release\feather-desktop.exe"
if (-not (Test-Path $exe)) {
    throw "Release binary not found at $exe. Run without -SkipBuild (the store feature binary is feather-desktop.exe)."
}

$outRoot = if ([string]::IsNullOrWhiteSpace($OutputDir)) { Join-Path $srcTauri "target\msix" } else { $OutputDir }
New-Item -ItemType Directory -Force -Path $outRoot | Out-Null
$staging = Join-Path $outRoot "staging"
if (Test-Path $staging) { Remove-Item -Recurse -Force $staging }
New-Item -ItemType Directory -Force -Path $staging | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $staging "Assets") | Out-Null

Copy-Item -Force -Path $exe -Destination (Join-Path $staging "Feather.exe")
$assetsSource = Join-Path $desktop "packaging\msix\Assets"
Copy-Item -Force -Path (Join-Path $assetsSource "*.png") -Destination (Join-Path $staging "Assets")

# Fill in the manifest with XML-escaped values; the template itself stays placeholder-only.
$escape = { param($value) [System.Security.SecurityElement]::Escape([string]$value) }
$manifest = Get-Content -Raw -Path (Join-Path $desktop "packaging\msix\Package.appxmanifest")
$manifest = $manifest.Replace("__PACKAGE_NAME__", (& $escape $packageName))
$manifest = $manifest.Replace("__PUBLISHER__", (& $escape $publisher))
$manifest = $manifest.Replace("__PUBLISHER_DISPLAY_NAME__", (& $escape $publisherDisplayName))
$manifest = $manifest.Replace("__PACKAGE_VERSION__", $packageVersion)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$manifestPath = Join-Path $staging "Package.appxmanifest"
[System.IO.File]::WriteAllText($manifestPath, $manifest, $utf8NoBom)

$suffix = if ($placeholder) { "-PLACEHOLDER" } else { "" }
$outFile = Join-Path $outRoot "Feather-$version-x64-unsigned$suffix.msix"
if (Test-Path $outFile) { Remove-Item -Force $outFile }

function Write-PlaceholderNotice([string]$directory, [string]$fileName) {
    $notice = @"
PLACEHOLDER PACKAGE - NOT PUBLISHABLE
This MSIX was built with placeholder Partner Center identity (Name=$packageName, Publisher=$publisher).
Replace MSIX_PACKAGE_NAME, MSIX_PUBLISHER and MSIX_PUBLISHER_DISPLAY_NAME with the values from
Partner Center before producing a package for Store submission. The Store re-signs submissions;
do not upload an unsigned package. See desktop/packaging/msix/README.md.
"@
    [System.IO.File]::WriteAllText((Join-Path $directory $fileName), $notice, $utf8NoBom)
}
if ($placeholder) {
    Write-PlaceholderNotice $staging "PLACEHOLDER-NOT-PUBLISHABLE.txt"
    Write-PlaceholderNotice $outRoot "NOTICE-$version-PLACEHOLDER.txt"
    Write-Warning "Placeholder identity: $packageName / $publisher. This MSIX is not publishable to the Microsoft Store."
}

$winappCommand = Get-Command $WinApp -ErrorAction SilentlyContinue
if (-not $winappCommand) {
    throw "WinApp CLI '$WinApp' was not found in PATH. Install the pinned Microsoft WinApp CLI v0.9.0 (see desktop/packaging/msix/README.md / .github/workflows/store-msix.yml)."
}

& $winappCommand.Source pack $staging --manifest $manifestPath --output $outFile --version $packageVersion --no-sign
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $outFile)) {
    throw "winapp pack failed (exit $LASTEXITCODE)."
}

$hash = (Get-FileHash -Algorithm SHA256 -Path $outFile).Hash.ToLowerInvariant()
[System.IO.File]::WriteAllText("$outFile.sha256", "$hash  $(Split-Path -Leaf $outFile)`n", $utf8NoBom)

Write-Output "MSIX written: $outFile"
Write-Output "Package identity: $packageName | Publisher: $publisher | Version: $packageVersion"
Write-Output "SHA-256: $hash"
Write-Output "Staging (loose layout, for Add-AppxPackage -Register): $staging"
Write-Output "Unsigned: sign with a dev certificate for local Add-AppxPackage, or let the Microsoft Store sign it on submission."
