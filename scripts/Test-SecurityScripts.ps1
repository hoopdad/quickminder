$ErrorActionPreference = 'Stop'
$directory = Join-Path ([IO.Path]::GetTempPath()) "quickminder-security-$([Guid]::NewGuid().ToString('N'))"
New-Item $directory -ItemType Directory | Out-Null
$originalSummary = $env:GITHUB_STEP_SUMMARY
try {
    function Write-Bundle([string]$Path, [string]$Entry, [long]$Offset = 40, [long]$Compressed = 0, [int]$Major = 6) {
        $stream = [IO.File]::Create($Path)
        $writer = [IO.BinaryWriter]::new($stream)
        try {
            $writer.Write([long]64)
            $writer.Write([Convert]::FromHexString('8b1202b96a612038727b930214d7a03213f5b9e6efae3318ee3b2dce24b36aae'))
            $writer.Write([Text.Encoding]::UTF8.GetBytes('data'))
            $writer.Write([byte[]]::new(20))
            $writer.Write([uint32]$Major)
            $writer.Write([uint32]0)
            $writer.Write([int]1)
            $writer.Write('fixture')
            1..5 | ForEach-Object { $writer.Write([long]0) }
            $writer.Write($Offset)
            $writer.Write([long]4)
            $writer.Write($Compressed)
            $writer.Write([byte]0)
            $writer.Write($Entry)
        } finally { $writer.Dispose(); $stream.Dispose() }
    }
    $bundle = Join-Path $directory 'fictional.exe'
    Write-Bundle $bundle 'nested\fixture.txt'
    & "$PSScriptRoot\Expand-DotnetBundle.ps1" $bundle "$directory\valid"
    if ([IO.File]::ReadAllText("$directory\valid\nested\fixture.txt") -ne 'data') { throw 'Bundle bytes did not round-trip.' }
    foreach ($case in @(
        @{ name = 'traversal'; entry = '..\outside.txt'; offset = 40; compressed = 0; major = 6 },
        @{ name = 'range'; entry = 'fixture.txt'; offset = [long]::MaxValue; compressed = 0; major = 6 },
        @{ name = 'compression'; entry = 'fixture.txt'; offset = 40; compressed = 2; major = 6 },
        @{ name = 'format'; entry = 'fixture.txt'; offset = 40; compressed = 0; major = 7 }
    )) {
        Write-Bundle $bundle $case.entry $case.offset $case.compressed $case.major
        $rejected = $false
        try { & "$PSScriptRoot\Expand-DotnetBundle.ps1" $bundle "$directory\$($case.name)" }
        catch { $rejected = $true }
        if (!$rejected) { throw "Unsafe bundle accepted: $($case.name)" }
    }
    if ($env:RELEASE_PFX_BASE64) { throw 'Do not run security regression tests in a credential-bearing environment.' }
    $blocked = $false
    try { & "$PSScriptRoot\Sign-Release.ps1" -Version 0.1.1 -PreparedBuildDirectory "$directory\missing" -OutputDirectory "$directory\signed" }
    catch {
        if ($_.Exception.Message -notlike 'Signed publication blocked: missing *') { throw }
        $blocked = $true
    }
    if (!$blocked -or (Test-Path "$directory\signed")) { throw 'Missing signing material did not fail closed.' }
    $candidate = Join-Path $directory 'candidate'
    New-Item "$candidate\payload" -ItemType Directory -Force | Out-Null
    'fictional executable' | Set-Content "$candidate\payload\Quickminder.exe"
    $assetNames = @('Quickminder-0.1.1-win-x64.msi', 'Quickminder-0.1.1-win-x64-portable.zip')
    foreach ($name in $assetNames) { 'fictional package' | Set-Content "$candidate\$name" }
    $candidateRecord = @{
        version = '0.1.1'; sourceCommit = 'a' * 40; sourceBranch = 'main'; sourceDirty = $false
        payloadSha256 = (Get-FileHash "$candidate\payload\Quickminder.exe").Hash.ToLowerInvariant()
        signingMode = 'unsigned'; signing = 'Unsigned candidate; not authorized for publication'
        signingCertificateThumbprint = ''; timestampServer = ''
        iceValidation = 'WiX ICE validation completed.'
        artifacts = @($assetNames | ForEach-Object { @{ name = $_; sha256 = (Get-FileHash "$candidate\$_").Hash.ToLowerInvariant() } })
    }
    $candidateRecord | ConvertTo-Json -Depth 10 | Set-Content "$candidate\release-record.json"
    @($assetNames + 'release-record.json' | ForEach-Object {
        '{0}  {1}' -f (Get-FileHash "$candidate\$_").Hash.ToLowerInvariant(), $_
    }) | Set-Content "$candidate\SHA256SUMS.txt"
    & "$PSScriptRoot\Prepare-Release.ps1" -Version 0.1.1 -CandidateDirectory $candidate -OutputDirectory "$directory\unsigned" -SourceCommit ('a' * 40)
    $unsigned = Get-Content "$directory\unsigned\release-record.json" -Raw | ConvertFrom-Json
    if ($unsigned.signingMode -ne 'unsigned' -or $unsigned.signing -notlike 'UNSIGNED; explicitly selected*' -or $unsigned.signingCertificateThumbprint) { throw 'Unsigned policy was not recorded honestly.' }
    foreach ($name in $assetNames + 'payload\Quickminder.exe') {
        if ((Get-FileHash "$directory\unsigned\$name").Hash -ne (Get-FileHash "$candidate\$name").Hash) { throw 'Unsigned preparation changed verified binary bytes.' }
    }
    foreach ($line in Get-Content "$directory\unsigned\SHA256SUMS.txt") {
        $hash, $name = $line -split '  ', 2
        if ((Get-FileHash "$directory\unsigned\$name").Hash.ToLowerInvariant() -ne $hash) { throw 'Unsigned final record checksum is incorrect.' }
    }
    foreach ($case in @('signed', 'wrong-source', 'tampered-package')) {
        $rejected = $false
        if ($case -eq 'tampered-package') { 'modified' | Add-Content "$candidate\$($assetNames[0])" }
        try {
            $mode = if ($case -eq 'signed') { 'signed' } else { 'unsigned' }
            $commit = if ($case -eq 'wrong-source') { 'b' * 40 } else { 'a' * 40 }
            & "$PSScriptRoot\Prepare-Release.ps1" -Version 0.1.1 -CandidateDirectory $candidate -OutputDirectory "$directory\prepare-$case" -Signing $mode -SourceCommit $commit
        }
        catch {
            $expectedError = switch ($case) {
                'signed' { 'Signed publication blocked: missing *' }
                'wrong-source' { 'Candidate custody does not match*' }
                'tampered-package' { 'Candidate checksum verification failed.' }
            }
            if ($_.Exception.Message -notlike $expectedError) { throw }
            $rejected = $true
        }
        if (!$rejected -or (Test-Path "$directory\prepare-$case")) { throw "Release preparation did not fail closed: $case" }
    }
    # Exercise the real source-audit script with deterministic feed/CLI responses.
    $fixtureSdk = Join-Path $directory 'packages\wixtoolset.sdk\5.0.2\tools\net6.0'
    New-Item $fixtureSdk -ItemType Directory -Force | Out-Null
    '{"targets":{"net6.0":{"fictional.tool/1.0.0":{"runtime":{"lib/fixture.dll":{}}}}}}' | Set-Content "$fixtureSdk\fixture.deps.json"
    'fixture' | Set-Content "$fixtureSdk\fixture.dll"
    function dotnet {
        $global:LASTEXITCODE = 0
        if ($args[0] -eq 'list') { '{"projects":[{"frameworks":[{}]}]}' }
        if ($args[1] -eq 'locals') { "global-packages: $directory\packages" }
    }
    function Invoke-RestMethod([string]$Uri) {
        if ($Uri.EndsWith('/index.json') -and !$Uri.Contains('wixtoolset')) {
            return @{ resources = @(
                @{ '@type' = 'VulnerabilityInfo/6.7.0'; '@id' = 'https://fixture.invalid/advisories' },
                @{ '@type' = 'PackageBaseAddress/3.0.0'; '@id' = 'https://fixture.invalid/packages' }
            ) }
        }
        if ($Uri.Contains('wixtoolset')) {
            return @{ versions = @('5.0.2', '6.0.0') }
        }
        $updated = [DateTimeOffset]::UtcNow.ToString('o')
        return @(@{ '@id' = 'https://fixture.invalid/base'; '@updated' = $updated }, @{ '@id' = 'https://fixture.invalid/delta'; '@updated' = $updated })
    }
    $feedFixture = @{ empty = $false }
    $env:GITHUB_STEP_SUMMARY = Join-Path $directory 'fixture-summary.txt'
    function Invoke-WebRequest([string]$Uri) {
        if ($feedFixture.empty -or $Uri.EndsWith('/delta')) { return @{ Content = '{}' } }
        return @{ Content = '{"fictional.package":[]}' }
    }
    & "$PSScriptRoot\Test-SourceSecurity.ps1" -OutputDirectory "$directory\healthy-feed" -NuGetServiceIndex 'https://fixture.invalid/index.json'
    $feedFixture.empty = $true
    $rejected = $false
    try { & "$PSScriptRoot\Test-SourceSecurity.ps1" -OutputDirectory "$directory\empty-feed" -NuGetServiceIndex 'https://fixture.invalid/index.json' }
    catch {
        if ($_.Exception.Message -ne 'NuGet advisory dataset is empty.') { throw }
        $rejected = $true
    }
    if (!$rejected) { throw 'All-empty advisory data was accepted.' }
    # Execute the publisher's exact-file-set gate against synthetic artifact trees.
    $workflow = Get-Content "$PSScriptRoot\..\.github\workflows\release.yml" -Raw
    $gate = [regex]::Match($workflow, '(?m)^          \$actual = .+\r?\n          if \(Compare-Object .+$').Value
    if (!$gate) { throw 'Publisher exact-file-set gate is missing.' }
    $expected = @('release-record.json', 'sbom.cdx.json', 'package-inventory.json', 'fixture.msi', 'fixture.zip')
    $artifactDirectory = Join-Path $directory 'release'
    New-Item $artifactDirectory -ItemType Directory | Out-Null
    foreach ($name in $expected + 'SHA256SUMS.txt') { 'fixture' | Set-Content (Join-Path $artifactDirectory $name) }
    & { param($directory, $expected) Invoke-Expression $gate } $artifactDirectory $expected
    'unchecksummed' | Set-Content "$artifactDirectory\candidate-record.json"
    $rejected = $false
    try { & { param($directory, $expected) Invoke-Expression $gate } $artifactDirectory $expected }
    catch {
        if ($_.Exception.Message -ne 'Unexpected release asset set.') { throw }
        $rejected = $true
    }
    if (!$rejected) { throw 'Publisher accepted an unchecksummed extra asset.' }
    $reporter = Get-Content "$PSScriptRoot\..\.github\workflows\security.yml" -Raw
    $selector = [regex]::Match($reporter, '(?m)^          \$issue = .+$').Value
    if (!$selector) { throw 'Maintenance issue selector is missing.' }
    $title = 'Security maintenance requires attention'
    foreach ($login in @('app/github-actions', 'github-actions[bot]')) {
        $issues = @(
            @{ title = $title; number = 1; author = @{ login = 'someone'; is_bot = $false } },
            @{ title = $title; number = 2; author = @{ login = 'app/unrelated-bot'; is_bot = $true } },
            @{ title = $title; number = 3; author = @{ login = $login; is_bot = $true } }
        )
        & {
            Invoke-Expression $selector
            if ($issue.Count -ne 1 -or $issue[0].number -ne 3) { throw 'Maintenance issue selector missed the existing Actions-owned issue.' }
        }
    }
    'PASS: bundle/feed checks, explicit unsigned custody/checksums, signed request cannot downgrade, exact publication assets and Actions issue identities.'
}
finally {
    $env:GITHUB_STEP_SUMMARY = $originalSummary
    Remove-Item $directory -Recurse -Force
}
