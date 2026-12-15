# Hosted release security and maintenance

## Design and checks

GitHub Actions runs on hosted Windows x64; no workstation scheduler is needed.
`Windows installer` builds/tests on PRs and main pushes, and on manual branch
dispatch with `publish=false`. It uses the real WiX 5.0.2 MSI path, ICE validation,
MSI table checks, administrative extraction and ZIP round-trip SHA-256 checks.
Candidates are Actions artifacts only, never public releases.

`Security maintenance` runs source audit and C# CodeQL on PRs/main, plus daily
(08:17 UTC) and manual scans of the latest stable release. Source checks explicitly
audit direct/transitive NuGet packages, probe all NuGet vulnerability index pages,
query library updates, and separately match the MSBuild WiX SDK and its physically
bundled .NET tool dependencies against NuGet advisory version ranges. Metadata-only
framework dependencies are not mistaken for shipped tool DLLs. WiX's feed version
index and each scanner's upstream release metadata expose available tool updates
in job summaries and retained JSON; they do not authorize a major/license change.
Restore errors and NU1900/NU1905 fail closed. Empty incremental NuGet pages are
valid only with a nonempty complete dataset. Advisory update timestamps and the
current fetch observation are retained; an unchanged source is not assumed stale
solely because its latest advisory record is old.
Weekly Dependabot PRs cover NuGet and commit-pinned Actions; review SDK/tool pins
and their upstream release notes too. No auto-merge is configured.

Package scanning verifies GitHub release digests, the checksum manifest and
release record; extracts MSI and ZIP without launching released application code;
and compares their EXEs. The v6 .NET bundle parser extracts the **actual**
single-file EXE's embedded files. Unknown/compressed formats are explicit failures,
not empty inventories. Syft generates a CycloneDX component SBOM from extracted
assemblies/deps. Runtime pack identities from embedded deps are explicitly included
even if the cataloger omits them. Binary file versions/hashes, exact runtime patch,
payload SHA-256, tool versions and Microsoft support metadata are retained.

Grype scans that SBOM, requires a working database update and a database no older
than 120 hours, and fails on high/critical results. Microsoft's .NET 10 release feed
also rejects unsupported runtimes or patches behind current servicing, even if a
scanner has not yet mapped a CVE. Full feed responses and lower severity findings
remain in artifacts. A database's recency does not prove complete advisory coverage.
Syft 1.57.2 and Grype 0.122.1 Windows x64 archives have reviewed SHA-256 pins in
`scripts\Test-PackageSecurity.ps1`; no npm or PyPI installation is used.

Daily main-only reporting creates/updates one bot-owned issue named
**Security maintenance requires attention**, closing it on recovery. Branch
dispatches do not create issues. Never interpret a failed job as a clean scan.
Evidence uploads use `always()` and retain logs/results for 30 days.

Required PR status names:

- `Windows x64 candidate`
- `Source dependency audit`
- `CSharp CodeQL`

The recurring `Latest released payload audit` is intentionally separate: an
already distributed old runtime must not block a PR that repairs it. CodeQL
uploads findings to code scanning; the analysis job succeeding means analysis
completed, not that every finding is resolved. Configure code-scanning merge
protection independently if required.

## Commands

```powershell
dotnet build Quickminder.slnx
dotnet run --project tests\Quickminder.Tests
.\scripts\Test-SecurityScripts.ps1
.\scripts\Test-SourceSecurity.ps1
.\scripts\Build-Release.ps1 -Version 0.1.1
.\scripts\Test-PackageSecurity.ps1 -Executable artifacts\release\0.1.1\payload\Quickminder.exe -OutputDirectory artifacts\security\candidate
gh workflow run release.yml --ref <feature-branch> -f version=0.1.1 -f publish=false
gh workflow run security.yml --ref <feature-branch>
gh run watch <run-id> --exit-status
```

Use fresh output directories for retries. Security-script regression tests reject
path traversal, out-of-bounds offsets, unknown/compressed bundle formats, empty
advisory datasets, unchecksummed extra publication assets and absent signing
credentials. They do not create certificates or publish releases.

## Protected publication with explicit signing policy

Review and merge the candidate changes first. Dispatch `Windows installer` from
**main**, set a new three-part version and `publish=true`. Never overwrite released
bytes. The manual `signing` choice defaults to **unsigned**; choose **signed**
explicitly when signing prerequisites are provisioned. Neither choice publishes
anything unless `publish=true` is also selected. A release-signing environment
approval is required for either mode; its repository
configuration must restrict deployment to main with a maintainer reviewer.

Unsigned preparation verifies the same-run candidate's main source/version,
complete checksum manifest, release record and payload hash, then preserves the
verified MSI, ZIP and EXE bytes exactly. It records `signingMode=unsigned` and an
explicit unsigned warning. Final scanning, checksums, provenance and release gates
are identical to signed mode. Unsigned does not provide an Authenticode publisher
identity; Windows or organizational policies may warn or block installation.

For **signed** mode only, provision these **environment** prerequisites out of band:

| Kind | Name | Purpose |
| --- | --- | --- |
| Secret | `RELEASE_PFX_BASE64` | Trusted code-signing PFX with private key |
| Secret | `RELEASE_PFX_PASSWORD` | PFX password (nonempty) |
| Variable | `RELEASE_CERT_THUMBPRINT` | Expected publisher certificate SHA-1 thumbprint |
| Variable | `RELEASE_TIMESTAMP_URL` | Approved HTTPS RFC3161 timestamp endpoint |

No signing material is provisioned by this change. Without it, a signed request
fails explicitly before packaging, and no unsigned fallback is allowed. An
explicit unsigned request does not read or require these credentials.
The branch candidate verifies all credential-free build paths; a real signed
publication remains unverified until the owner provisions these prerequisites.

The protected preparation job consumes the verified candidate from the same workflow run and
exact clean source/version, verifies its payload hash, and never executes app/tests.
It imports the certificate into the ephemeral runner's current-user store, signs
the EXE **before** packaging, rebuilds MSI, signs MSI **after** packaging, verifies
both using Windows SDK signtool and Authenticode (publisher and timestamp required),
then verifies extraction. Certificate/private key and PFX cleanup runs in `finally`.
Only the reviewed pinned WiX packaging tool runs while the certificate is present.
The final EXE is rescanned in either mode and the final SBOM/inventory are
checksummed; `signingMode` is retained in the release record and package inventory.

Publication has no checkout and executes no generated application code. It
revalidates checksums, explicit signing policy, exact current main HEAD and unused
tag/version, attests final asset bytes with GitHub build provenance, and uploads a
draft release with clearly labeled signing status. It verifies every draft
asset's GitHub digest and rechecks main before finalizing a new immutable release.
It never uses `--clobber`. A failed/interrupted publication
requires inspection of existing tags/assets before any retry. Signing proves
publisher identity; GitHub provenance proves workflow custody; neither proves
absence of vulnerabilities.

## Boundaries and maintenance

Only x64 is a supported distributed RID. Tests use isolated data and hidden WPF
controls. Hosted extraction is not an interactive install/upgrade/uninstall test,
tray/taskbar qualification or real-user/hardware test. Those remain manual Windows
release qualification; uninstall must preserve notes and preferences.
Windows OS libraries and runtime-native components without advisory identifiers
may lack scanner matches; runtime servicing plus retained binary inventory covers
a different scope, not an exhaustive native-library vulnerability guarantee.

App/test projects currently have no third-party PackageReferences. The exact WiX
SDK and transitive restore are audited, but no locked restore contract exists yet;
new PackageReferences should introduce reviewed lock files. Setup ensures .NET 10
is available; without a global.json the runner can select a compatible newer
installed SDK (the hosted proof used 11.0.101). The selected SDK is recorded per
build, while the actual bundled runtime is independently verified as .NET 10.
The release build explicitly selects Microsoft's current supported `latest-runtime`
as `RuntimeFrameworkVersion`; it does not trust a hosted SDK's older default pack
version. Both runtime pack identities are then verified from the actual bundle.
Dependabot does not update downloaded scanner binaries: review their pins monthly.
NuGet sources remain runner/user configured; an unavailable feed must be repaired,
not bypassed with an unapproved registry. No external signing service purchase,
new license acceptance, release overwrite or real public binary publication is
part of candidate verification.
