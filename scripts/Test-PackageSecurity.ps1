[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
New-Item $OutputDirectory -ItemType Directory -Force | Out-Null
$output = [IO.Path]::GetFullPath($OutputDirectory)
$exe = [IO.Path]::GetFullPath($Executable)
$tools = Join-Path $output 'tools'
New-Item $tools -ItemType Directory -Force | Out-Null

# Digests are from the upstream release checksum files; upgrades require review.
$versions = @(
    @{ name = 'syft'; version = '1.57.2'; sha256 = '0a10e03ffd124c304fd7e7491262dba2e5f68eb12378b106d7525146675b2e3a' },
    @{ name = 'grype'; version = '0.122.1'; sha256 = '24e19d6378782d2da343b80c632e342bcdd3bd1bf44e415a0ff81cf85ce1043a' }
)
foreach ($tool in $versions) {
    $latestJson = & gh api "repos/anchore/$($tool.name)/releases/latest"
    if ($LASTEXITCODE -ne 0) { throw "Cannot discover $($tool.name) tool updates." }
    $latestJson | Set-Content (Join-Path $output "$($tool.name)-upstream-release.json")
    $latest = $latestJson | ConvertFrom-Json
    if (!$latest.tag_name) { throw "Invalid $($tool.name) release metadata." }
    $summary = "$($tool.name) pinned $($tool.version); latest upstream $($latest.tag_name). Tool upgrades require digest review."
    Write-Output $summary
    if ($env:GITHUB_STEP_SUMMARY) { $summary | Add-Content $env:GITHUB_STEP_SUMMARY }
    $archive = Join-Path $tools "$($tool.name).zip"
    Invoke-WebRequest "https://github.com/anchore/$($tool.name)/releases/download/v$($tool.version)/$($tool.name)_$($tool.version)_windows_amd64.zip" -OutFile $archive
    if ((Get-FileHash $archive -Algorithm SHA256).Hash -ne $tool.sha256) { throw "$($tool.name) checksum mismatch." }
    Expand-Archive $archive (Join-Path $tools $tool.name)
}
$syft = Join-Path $tools 'syft\syft.exe'
$grype = Join-Path $tools 'grype\grype.exe'
& $syft version *> "$output\syft-version.log"
if ($LASTEXITCODE -ne 0) { throw 'Syft cannot run.' }
& $grype version *> "$output\grype-version.log"
if ($LASTEXITCODE -ne 0) { throw 'Grype cannot run.' }

$expanded = Join-Path $output 'bundle'
& "$PSScriptRoot\Expand-DotnetBundle.ps1" -Executable $exe -Destination $expanded
$deps = Get-Content (Join-Path $expanded 'Quickminder.deps.json') -Raw | ConvertFrom-Json -AsHashtable
$runtimePacks = @($deps.libraries.Keys | Where-Object { $_ -match '^runtimepack\.Microsoft\.(NETCore|WindowsDesktop)\.App\.Runtime\.win-x64/' })
if ($runtimePacks.Count -ne 2) { throw 'Cannot identify both bundled .NET runtime packs from actual EXE.' }
$metadata = Invoke-RestMethod 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json'
$metadata | ConvertTo-Json -Depth 50 | Set-Content "$output\dotnet-releases.json"
$failures = [Collections.Generic.List[string]]::new()
if ($metadata.'support-phase' -notin @('active', 'maintenance') -or
    [DateTime]$metadata.'eol-date' -le [DateTime]::UtcNow) { $failures.Add('.NET 10 is unsupported.') }
foreach ($pack in $runtimePacks) {
    if (($pack -split '/')[1] -ne $metadata.'latest-runtime') { $failures.Add("Bundled runtime is behind current servicing: $pack; latest $($metadata.'latest-runtime')") }
}

& $syft "dir:$expanded" -o "cyclonedx-json=$output\sbom.cdx.json" *> "$output\syft.log"
if ($LASTEXITCODE -ne 0) { throw 'Component inventory failed.' }
$bom = Get-Content "$output\sbom.cdx.json" -Raw | ConvertFrom-Json -AsHashtable
if (@($bom.components).Count -eq 0) { throw 'Empty component inventory.' }
# Syft may omit runtimepack entries; retain authoritative identities from embedded deps.
foreach ($pack in $runtimePacks) {
    $name, $version = $pack -split '/', 2
    $name = $name -replace '^runtimepack\.', ''
    $purl = "pkg:nuget/$name@$version"
    if ($purl -notin $bom.components.purl) {
        $bom.components += @{ type = 'framework'; name = $name; version = $version; purl = $purl; 'bom-ref' = $purl }
    }
}
$native = @(Get-ChildItem $expanded -Filter *.dll -Recurse | Where-Object {
    $_.VersionInfo.OriginalFilename -match '\.(dll|DLL)$' -and $_.VersionInfo.FileDescription -notmatch '\.NET Framework'
} | ForEach-Object {
    @{ name = $_.Name; version = $_.VersionInfo.FileVersion; sha256 = (Get-FileHash $_.FullName).Hash.ToLowerInvariant() }
})
$bom.metadata['properties'] = @(
    @{ name = 'quickminder:payload-sha256'; value = (Get-FileHash $exe).Hash.ToLowerInvariant() }
)
$bom | ConvertTo-Json -Depth 100 | Set-Content "$output\sbom.cdx.json"
@{
    checkedUtc = [DateTime]::UtcNow.ToString('o')
    payloadSha256 = (Get-FileHash $exe).Hash.ToLowerInvariant()
    runtimePacks = $runtimePacks
    latestRuntime = $metadata.'latest-runtime'
    supportPhase = $metadata.'support-phase'
    endOfSupport = $metadata.'eol-date'
    tools = $versions
    binaryInventory = $native
    limitations = 'Known-advisory matching is not exhaustive; Windows OS components and interactive qualification are outside this inventory.'
} | ConvertTo-Json -Depth 20 | Set-Content "$output\package-inventory.json"

$env:GRYPE_DB_VALIDATE_AGE = 'true'
$env:GRYPE_DB_MAX_ALLOWED_BUILT_AGE = '120h'
$env:GRYPE_CHECK_FOR_APP_UPDATE = 'false'
& $grype db update *> "$output\grype-db-update.log"
if ($LASTEXITCODE -ne 0) { throw 'Grype advisory database update failed.' }
& $grype db status -o json *> "$output\grype-db-status.json"
if ($LASTEXITCODE -ne 0) { throw 'Grype advisory database health check failed.' }
& $grype "sbom:$output\sbom.cdx.json" --fail-on high -o json --file "$output\grype.json" *> "$output\grype.log"
if ($LASTEXITCODE -ne 0) { $failures.Add("Grype failed or found high/critical advisories (exit $LASTEXITCODE).") }
if ($failures.Count) { throw ($failures -join "`n") }
