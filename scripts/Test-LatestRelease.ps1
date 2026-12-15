[CmdletBinding()]
param([string]$OutputDirectory = 'artifacts\security\released')
$ErrorActionPreference = 'Stop'
New-Item $OutputDirectory -ItemType Directory -Force | Out-Null
$output = [IO.Path]::GetFullPath($OutputDirectory)
$releaseJson = & gh api "repos/$env:GH_REPO/releases/latest"
if ($LASTEXITCODE -ne 0) { throw 'Cannot discover latest supported release.' }
$releaseJson | Set-Content "$output\github-release.json"
$release = $releaseJson | ConvertFrom-Json
if ($release.tag_name -notmatch '^v(\d+\.\d+\.\d+)$') { throw 'Latest release has an unsupported version format.' }
$version = $Matches[1]
$names = @("Quickminder-$version-win-x64.msi", "Quickminder-$version-win-x64-portable.zip", 'release-record.json', 'SHA256SUMS.txt')
foreach ($name in $names) {
    $asset = @($release.assets | Where-Object name -eq $name)
    if ($asset.Count -ne 1 -or $asset[0].digest -notmatch '^sha256:[a-f0-9]{64}$') { throw "Missing or unverifiable asset: $name" }
    & gh release download $release.tag_name --repo $env:GH_REPO --pattern $name --dir $output
    if ($LASTEXITCODE -ne 0) { throw "Cannot download release asset: $name" }
    if ("sha256:$((Get-FileHash "$output\$name").Hash.ToLowerInvariant())" -ne $asset[0].digest) { throw "GitHub digest mismatch: $name" }
}
$seen = @()
foreach ($line in Get-Content "$output\SHA256SUMS.txt") {
    $hash, $name = $line -split '  ', 2
    if ($name -notmatch '^[A-Za-z0-9._-]+$' -or $hash -notmatch '^[a-f0-9]{64}$' -or $name -in $seen) {
        throw 'Invalid release checksum manifest.'
    }
    # New releases also checksum their SBOM; obtain every manifested asset.
    if ($name -notin $names) {
        $asset = @($release.assets | Where-Object name -eq $name)
        if ($asset.Count -ne 1 -or $asset[0].digest -ne "sha256:$hash") { throw "Missing manifested asset: $name" }
        & gh release download $release.tag_name --repo $env:GH_REPO --pattern $name --dir $output
        if ($LASTEXITCODE -ne 0) { throw "Cannot download manifested asset: $name" }
    }
    if ((Get-FileHash "$output\$name").Hash.ToLowerInvariant() -ne $hash) { throw "Release checksum mismatch: $name" }
    $seen += $name
}
foreach ($name in $names | Where-Object { $_ -ne 'SHA256SUMS.txt' }) {
    if ($name -notin $seen) { throw "Release checksum omitted: $name" }
}
$record = Get-Content "$output\release-record.json" -Raw | ConvertFrom-Json
if ($record.version -ne $version -or $record.sourceDirty -or $record.sourceCommit -notmatch '^[a-f0-9]{40}$') { throw 'Invalid release source record.' }
foreach ($artifact in $record.artifacts) {
    if ($artifact.name -notin $seen -or (Get-FileHash "$output\$($artifact.name)").Hash.ToLowerInvariant() -ne $artifact.sha256) {
        throw 'Release record does not match downloaded assets.'
    }
}
Expand-Archive "$output\Quickminder-$version-win-x64-portable.zip" "$output\portable"
$exes = @(Get-ChildItem "$output\portable" -Recurse -File)
if ($exes.Count -ne 1 -or $exes[0].Name -ne 'Quickminder.exe') { throw 'Unexpected portable release layout.' }
$msi = "$output\Quickminder-$version-win-x64.msi"
$process = Start-Process msiexec.exe -ArgumentList @('/a', "`"$msi`"", '/qn', "TARGETDIR=`"$output\msi`"", '/L*v', "`"$output\extract.log`"") -Wait -PassThru
if ($process.ExitCode -ne 0) { throw "Released MSI extraction failed: $($process.ExitCode)" }
$msiExes = @(Get-ChildItem "$output\msi" -Filter Quickminder.exe -File -Recurse)
if ($msiExes.Count -ne 1 -or (Get-FileHash $msiExes[0].FullName).Hash -ne (Get-FileHash $exes[0].FullName).Hash) {
    throw 'Released MSI and ZIP payloads differ.'
}
@($msi, $exes[0].FullName) | ForEach-Object {
    $signature = Get-AuthenticodeSignature $_
    @{ asset = Split-Path $_ -Leaf; status = [string]$signature.Status; signer = $signature.SignerCertificate.Thumbprint } |
        ConvertTo-Json -Compress | Add-Content "$output\signatures.jsonl"
    if ($record.signingCertificateThumbprint -and ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Thumbprint -ne $record.signingCertificateThumbprint -or !$signature.TimeStamperCertificate)) {
        throw 'Published signature claim does not verify.'
    }
}
& "$PSScriptRoot\Test-PackageSecurity.ps1" -Executable $exes[0].FullName -OutputDirectory "$output\scan"
