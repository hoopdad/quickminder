[CmdletBinding()]
param(
    [string]$OutputDirectory = 'artifacts\security\source',
    [string]$NuGetServiceIndex
)
$ErrorActionPreference = 'Stop'
New-Item $OutputDirectory -ItemType Directory -Force | Out-Null
$output = [IO.Path]::GetFullPath($OutputDirectory)
$failures = [Collections.Generic.List[string]]::new()
$installerProject = [xml](Get-Content 'installer\Quickminder.Installer.wixproj' -Raw)
if ($installerProject.Project.Sdk -notmatch '^WixToolset\.Sdk/(\d+\.\d+\.\d+)$') { throw 'Expected an explicitly version-pinned WiX SDK.' }
$wixVersion = $Matches[1]

& dotnet --info *> "$output\dotnet-info.log"
if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect .NET SDK.' }
& dotnet nuget list source *> "$output\nuget-sources.log"
if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect configured NuGet sources.' }
if (!$NuGetServiceIndex) {
    $sources = & dotnet nuget list source --format short
    if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve configured NuGet service index.' }
    $remoteSources = @($sources | Where-Object { $_ -match '^E\s+https://' } | ForEach-Object { ($_ -split '\s+', 2)[1] })
    if ($remoteSources.Count -ne 1) { throw 'Specify -NuGetServiceIndex from the approved configured sources when there is not exactly one enabled HTTPS feed.' }
    $NuGetServiceIndex = $remoteSources[0]
}

# Honor the configured feed/proxy and probe its actual advisory resource.
$index = Invoke-RestMethod $NuGetServiceIndex
$packageResource = @($index.resources | Where-Object { $_.'@type' -eq 'PackageBaseAddress/3.0.0' })
if ($packageResource.Count -ne 1) { throw 'NuGet package version discovery is unavailable.' }
$wixVersions = Invoke-RestMethod "$($packageResource[0].'@id'.TrimEnd('/'))/wixtoolset.sdk/index.json"
if (!$wixVersions.versions -or $wixVersion -notin $wixVersions.versions) { throw 'Configured feed cannot resolve the pinned WiX SDK version.' }
$wixVersions | ConvertTo-Json -Depth 10 | Set-Content "$output\wix-available-versions.json"
$latestWix = $wixVersions.versions | Where-Object { $_ -match '^\d+\.\d+\.\d+$' } |
    Sort-Object { [version]$_ } -Descending | Select-Object -First 1
$wixSummary = "WiX SDK pinned $wixVersion; newest stable on configured feed: $latestWix. Major/license changes require owner review."
Write-Output $wixSummary
if ($env:GITHUB_STEP_SUMMARY) { $wixSummary | Add-Content $env:GITHUB_STEP_SUMMARY }
$resource = @($index.resources | Where-Object { $_.'@type' -eq 'VulnerabilityInfo/6.7.0' })
if ($resource.Count -ne 1) { throw 'NuGet vulnerability resource is unavailable.' }
$pages = Invoke-RestMethod $resource[0].'@id'
if ($pages.Count -eq 0) { throw 'NuGet returned an empty vulnerability index.' }
$health = @()
$advisoryData = @()
$advisoryPackageCount = 0
foreach ($page in $pages) {
    $advisories = (Invoke-WebRequest $page.'@id').Content | ConvertFrom-Json -AsHashtable
    if ($advisories -isnot [Collections.IDictionary]) { throw "Invalid advisory page: $($page.'@id')" }
    # An empty incremental page is valid; the complete base must still contain data.
    $advisoryPackageCount += $advisories.Count
    $health += @{ url = $page.'@id'; updated = $page.'@updated'; packages = $advisories.Count }
    $advisoryData += $advisories
}
if ($advisoryPackageCount -eq 0) { throw 'NuGet advisory dataset is empty.' }
$latestAdvisoryUpdate = $health | ForEach-Object {
    $updated = [DateTimeOffset]::MinValue
    if (![DateTimeOffset]::TryParse($_.updated, [ref]$updated) -or $updated -gt [DateTimeOffset]::UtcNow.AddDays(1)) {
        throw 'NuGet advisory update timestamp is invalid.'
    }
    $updated
} | Sort-Object -Descending | Select-Object -First 1
if ($latestAdvisoryUpdate -lt [DateTimeOffset]::UtcNow.AddDays(-14)) { throw 'NuGet advisory metadata is stale (more than 14 days).' }
@{ checkedUtc = [DateTime]::UtcNow.ToString('o'); serviceIndex = $NuGetServiceIndex; advisoryPages = $health; wixSdk = $wixVersion } |
    ConvertTo-Json -Depth 10 | Set-Content "$output\feed-health.json"

$projects = @('src\Quickminder\Quickminder.csproj', 'tests\Quickminder.Tests\Quickminder.Tests.csproj',
    'installer\Quickminder.Installer.wixproj')
foreach ($project in $projects) {
    $name = [IO.Path]::GetFileNameWithoutExtension($project)
    & dotnet restore $project -p:NuGetAudit=true -p:NuGetAuditMode=all -p:NuGetAuditLevel=low `
        '-p:WarningsAsErrors=NU1900%3BNU1905' *> "$output\$name-restore.log"
    if ($LASTEXITCODE -ne 0) { $failures.Add("$name restore/audit failed"); continue }
    & dotnet list $project package --vulnerable --include-transitive --format json *> "$output\$name-audit.json"
    if ($LASTEXITCODE -ne 0) { $failures.Add("$name vulnerability query failed"); continue }
    $audit = Get-Content "$output\$name-audit.json" -Raw | ConvertFrom-Json
    if ($audit.problems -or !$audit.projects) {
        $failures.Add("$name audit returned errors or no project"); continue
    }
    foreach ($framework in $audit.projects.frameworks) {
        foreach ($package in @($framework.topLevelPackages) + @($framework.transitivePackages)) {
            foreach ($vulnerability in @($package.vulnerabilities)) {
                if ($vulnerability.severity -in @('High', 'Critical')) {
                    $failures.Add("$name $($package.id): $($vulnerability.advisoryurl)")
                }
            }
        }
    }
    & dotnet list $project package --outdated --include-transitive --format json *> "$output\$name-updates.json"
    if ($LASTEXITCODE -ne 0) { $failures.Add("$name update discovery failed") }
}

# SDK-bundled tools are outside PackageReference audit. Inspect the actual .NET
# tool assets, not metadata-only framework dependencies supplied by the host.
$globalPackages = & dotnet nuget locals global-packages --list --force-english-output
if ($LASTEXITCODE -ne 0 -or $globalPackages -notmatch '^global-packages:\s*(.+)$') { throw 'Cannot locate restored WiX SDK.' }
$sdkTools = Join-Path $Matches[1] "wixtoolset.sdk\$wixVersion\tools\net6.0"
$manifests = @(Get-ChildItem $sdkTools -Filter *.deps.json)
if (!$manifests.Count) { throw 'WiX tool dependency manifests are missing; review SDK layout changes.' }
$toolPackages = @{ "wixtoolset.sdk/$wixVersion" = @{ id = 'wixtoolset.sdk'; version = $wixVersion } }
foreach ($manifest in $manifests) {
    $toolDeps = Get-Content $manifest.FullName -Raw | ConvertFrom-Json -AsHashtable
    foreach ($target in $toolDeps.targets.Values) {
        foreach ($identity in $target.Keys) {
            $assets = @($target[$identity].runtime.Keys) + @($target[$identity].runtimeTargets.Keys)
            $present = @($assets | Where-Object { $_ -and (Test-Path (Join-Path $sdkTools ([IO.Path]::GetFileName($_)))) })
            if ($present.Count) {
                $id, $version = $identity -split '/', 2
                $toolPackages[$identity] = @{ id = $id; version = $version; assets = $present }
            }
        }
    }
}
if ($toolPackages.Count -lt 2) { throw 'WiX tool inventory is incomplete.' }
$toolPackages.Values | ConvertTo-Json -Depth 10 | Set-Content "$output\wix-tool-components.json"
foreach ($package in $toolPackages.Values) {
    foreach ($advisories in $advisoryData) {
        foreach ($finding in @($advisories[$package.id.ToLowerInvariant()])) {
            if ($null -eq $finding) { continue }
            $nugetAssembly = Get-ChildItem (Join-Path (Split-Path (Get-Command dotnet).Source) 'sdk') -Filter NuGet.Versioning.dll -Recurse |
                Sort-Object FullName -Descending | Select-Object -First 1
            if (!$nugetAssembly) { throw 'NuGet.Versioning is unavailable for SDK advisory matching.' }
            Add-Type -Path $nugetAssembly.FullName
            if ([NuGet.Versioning.VersionRange]::Parse($finding.versions).Satisfies([NuGet.Versioning.NuGetVersion]::Parse($package.version))) {
                @{ package = $package; advisory = $finding } | ConvertTo-Json -Depth 10 -Compress | Add-Content "$output\wix-advisories.jsonl"
                if ([int]$finding.severity -ge 2) { $failures.Add("WiX tool $($package.id)/$($package.version): $($finding.url)") }
            }
        }
    }
}
if ($failures.Count) { throw ($failures -join "`n") }
