# Repository index

## Functional areas
- `src\Quickminder`: native Windows tray lifecycle, WPF notes popup, clipboard, folder selection and preferences.
- `src\Quickminder.Core`: plain-text note persistence, content versions, OneDrive discovery and safe leading-URL parsing. No UI dependencies.
- `tests\Quickminder.Tests`: dependency-free executable storage and hidden WPF interaction tests using isolated temporary directories.
- `installer`: per-user Windows x64 MSI definition; `scripts\Build-Release.ps1` builds and verifies self-contained release assets.
- `docs\screenshots`: live demo stack/editor PNGs embedded in the README.

## Layers and entry points
- `App.xaml.cs` owns the tray icon, single-instance activation, preferences, startup reconciliation and application lifetime.
- `LaunchOptions.cs` parses `--background`, `--demo`, and `--screenshots` CLI flags and defines `AppPreferences`.
- `WindowsStartup.cs` manages per-user sign-in autostart under `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` (`--background`).
- `TrayVisibilityPromoter.cs` promotes Quickminder's Windows 11 `HKCU\Control Panel\NotifyIconSettings` entry (`IsPromoted = 1`, expanding `{KNOWNFOLDERID}` prefixes) using event-driven `RegNotifyChangeKeyValue` notifications (no polling; safe no-op on Windows 10).
- `MainWindow.xaml` / `.xaml.cs` owns the bottom-aligned note stack/editor, per-line copy/copy-and-hide/URL actions, saves and filesystem events.
- `NoteStore.cs` reads UTF-8 text files and performs version-checked atomic replacements; the filesystem is the source of truth.
- Preferences live outside the repository in LocalAppData; notes default to an existing OneDrive root's `Quickminder` directory.
- `--demo` uses separate single-instance handles and LocalAppData notes, never normal preferences, autostart, or tray promotion. `SampleNotes.cs` seeds only an empty demo store.
- Optional `--demo --screenshots <absolute folder>` enables F12 export of the current WPF view; screenshot export is disabled in normal mode.

## Navigation and verification
- Tray behavior / folder switching / preferences: `App.xaml.cs`, `LaunchOptions.cs`.
- Sign-in autostart (`HKCU\...\Run` + MSI `RegistryValue`): `WindowsStartup.cs`, `installer\Package.wxs`.
- Windows 11 always-visible tray promotion: `TrayVisibilityPromoter.cs`.
- Notes UI / copy / save / external changes: `MainWindow.xaml.cs`.
- Shared WPF theme resources: `Styles.xaml` (also loaded by isolated UI tests).
- Storage / conflicts / discovery: `Quickminder.Core\NoteStore.cs`.
- Default-browser URL token parsing: `Quickminder.Core\NoteLinks.cs`.
- Logical line offsets across newline formats: `Quickminder.Core\NoteLine.cs`; avoids WPF's top-alignment assumptions for line actions.
- Copy-and-hide sound preference (default on): `App.xaml.cs` preferences and tray menu.
- Build: `dotnet build Quickminder.slnx`.
- Regression tests: `dotnet run --project tests\Quickminder.Tests`.
- App and tests have no third-party packages; MSI packaging restores WiX SDK 5.0.2. Self-contained release packages include the runtime.
- UI-change screenshot requirement: `.github\copilot-instructions.md`; capture steps and release procedure: `README.md`.
- Release build: `.\scripts\Build-Release.ps1 -Version <major.minor.patch>`; validates tests, MSI and extracted payload hashes, writes checksums and source/configuration record.
- `.github\workflows\release.yml`: PR/main/branch-dispatch x64 candidates; protected main-only explicit unsigned/signed preparation and attested immutable publication.
- `.github\workflows\security.yml`: PR/main NuGet audit + CodeQL; daily actual latest MSI/ZIP/bundled-runtime scans and stable issue reporting.
- `.github\dependabot.yml`: weekly NuGet and pinned Actions update PRs.
- `scripts\Test-SourceSecurity.ps1`: direct/transitive restore/audit, WiX SDK advisory ranges, feed health and update discovery.
- `scripts\Expand-DotnetBundle.ps1`, `Test-PackageSecurity.ps1`, `Test-LatestRelease.ps1`: actual bundle extraction, component SBOM, Grype/runtime servicing checks and released-asset custody.
- `scripts\Sign-Release.ps1`: protected-environment PFX lifecycle; build script signs EXE before packaging and MSI after.
- `scripts\Prepare-Release.ps1`: verifies exact main candidate custody; preserves unsigned package bytes by default or explicitly invokes signing without fallback.
- `scripts\Test-SecurityScripts.ps1`: isolated malformed-bundle and missing-signing fail-closed regression checks.
- `SECURITY.md`, `docs\release-security.md`: support/reporting policy, trust boundaries, signing prerequisites and hosted operations.

## Freshness
Refreshed from `634cdcb` (v0.1.1) for the `0.2.0` autostart and always-visible tray
feature. Considered added `src\Quickminder\LaunchOptions.cs`, `WindowsStartup.cs`,
and `TrayVisibilityPromoter.cs`; updated `App.xaml.cs`, `installer\Package.wxs`,
`scripts\Build-Release.ps1`, `.github\workflows\release.yml`, `tests\Quickminder.Tests\Program.cs`,
and `README.md`. No WPF popup UI changes (README screenshots remain current).
