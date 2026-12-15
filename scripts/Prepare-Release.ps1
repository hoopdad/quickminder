[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$CandidateDirectory,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [ValidateSet('unsigned', 'signed')][string]$Signing = 'unsigned',
    [ValidatePattern('^[a-f0-9]{40}$')][string]$SourceCommit = $env:GITHUB_SHA
)
$ErrorActionPreference = 'Stop'
if (!$SourceCommit) { throw 'Expected source commit is required.' }
if (Test-Path $OutputDirectory) { throw 'Use a fresh release preparation directory.' }
$candidate = [IO.Path]::GetFullPath($CandidateDirectory)
$record = Get-Content "$candidate\release-record.json" -Raw | ConvertFrom-Json
$payload = "$candidate\payload\Quickminder.exe"
if ($record.sourceDirty -or $record.sourceCommit -ne $SourceCommit -or $record.sourceBranch -ne 'main' -or
    $record.version -ne $Version -or $record.signingMode -ne 'unsigned' -or $record.signingCertificateThumbprint -or
    $record.iceValidation -ne 'WiX ICE validation completed.' -or !$record.payloadSha256 -or
    (Get-FileHash $payload).Hash.ToLowerInvariant() -ne $record.payloadSha256) {
    throw 'Candidate custody does not match the verified unsigned build from exact main source/version.'
}
$assets = @("Quickminder-$Version-win-x64.msi", "Quickminder-$Version-win-x64-portable.zip")
$expected = @($assets + 'release-record.json')
$seen = @()
foreach ($line in Get-Content "$candidate\SHA256SUMS.txt") {
    $hash, $name = $line -split '  ', 2
    if ($name -notin $expected -or $name -in $seen -or $hash -notmatch '^[a-f0-9]{64}$' -or
        (Get-FileHash "$candidate\$name").Hash.ToLowerInvariant() -ne $hash) { throw 'Candidate checksum verification failed.' }
    $seen += $name
}
if (Compare-Object @($expected | Sort-Object) @($seen | Sort-Object)) { throw 'Candidate checksum manifest is incomplete.' }
$recorded = @()
foreach ($asset in $record.artifacts) {
    if ($asset.name -notin $assets -or $asset.name -in $recorded -or
        (Get-FileHash "$candidate\$($asset.name)").Hash.ToLowerInvariant() -ne $asset.sha256) { throw 'Candidate artifact record mismatch.' }
    $recorded += $asset.name
}
if (Compare-Object @($assets | Sort-Object) @($recorded | Sort-Object)) { throw 'Candidate artifact record is incomplete.' }
if ($Signing -eq 'signed') {
    & "$PSScriptRoot\Sign-Release.ps1" -Version $Version -PreparedBuildDirectory $candidate -OutputDirectory $OutputDirectory
    return
}

# Unsigned is an explicit release mode, never recovery from a signing failure.
New-Item "$OutputDirectory\payload" -ItemType Directory -Force | Out-Null
Copy-Item $payload "$OutputDirectory\payload\Quickminder.exe"
foreach ($name in $assets) { Copy-Item "$candidate\$name" "$OutputDirectory\$name" }
$record.signing = 'UNSIGNED; explicitly selected for publication; no Authenticode publisher identity'
$record.signingMode = 'unsigned'
$record.signingCertificateThumbprint = ''
$record.timestampServer = ''
$record | ConvertTo-Json -Depth 10 | Set-Content "$OutputDirectory\release-record.json" -Encoding utf8
@($expected | ForEach-Object {
    $name = $_
    '{0}  {1}' -f (Get-FileHash "$OutputDirectory\$name").Hash.ToLowerInvariant(), $name
}) | Set-Content "$OutputDirectory\SHA256SUMS.txt" -Encoding ascii
