# Security policy

Report vulnerabilities privately through
[GitHub private vulnerability reporting](https://github.com/hoopdad/quickminder/security/advisories/new).
Do not include real notes, clipboard contents, account information or signing keys.

Only the latest stable release is supported. Self-contained packages carry their
own .NET runtime: updating Windows or the machine's installed .NET does not patch
the app. Install a new Quickminder release to receive bundled dependency fixes.
Old releases are not silently replaced.

Daily Actions checks cover current source and the actual latest MSI/ZIP payload,
including embedded runtime components. NuGet advisories, Microsoft .NET servicing
and support metadata, and Grype's advisory database are complementary, not
exhaustive. Failed/unavailable feeds are errors, never evidence of no CVEs.

High/critical applicable advisories, unsupported or superseded bundled runtime
patches, integrity errors and incomplete checks block release candidates.
Lower-severity results are retained for review. The maintainer should promptly
triage the stable maintenance issue, evaluate applicability, rebuild from reviewed
main, and publish a new version with user-facing security guidance. No automatic
suppression, unattended merge or release publication is enabled.

Existing v0.1.0 packages are unsigned. Future publication requires a trusted
timestamped EXE and MSI; missing signing prerequisites block publication, not
unsigned test candidates. See [the runbook](docs/release-security.md).
