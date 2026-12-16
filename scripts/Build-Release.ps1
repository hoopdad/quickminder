[CmdletBinding()]
param(
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version = '0.1.0',
    [string]$OutputDirectory,
    [string]$PreparedBuildDirectory,
    [string]$SigningCertificateThumbprint,
    [string]$TimestampServer,
    [string]$SignToolPath
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Push-Location $root
try {
    $parts = $Version.Split('.') | ForEach-Object { [int]$_ }
    if ($parts[0] -gt 255 -or $parts[1] -gt 255 -or $parts[2] -gt 65535) {
        throw 'Version exceeds Windows Installer limits (255.255.65535).'
    }
    $commit = & git rev-parse HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Cannot determine source commit.' }
    $branch = & git branch --show-current
    if ($LASTEXITCODE -ne 0) { throw 'Cannot determine source branch.' }
    if ([string]::IsNullOrWhiteSpace($branch)) { $branch = 'detached' }
    $changes = & git status --porcelain
    if ($LASTEXITCODE -ne 0) { throw 'Cannot determine source cleanliness.' }
    $sdk = & dotnet --version
    if ($LASTEXITCODE -ne 0) { throw '.NET SDK is unavailable.' }
    $installerProject = [xml](Get-Content 'installer\Quickminder.Installer.wixproj' -Raw)
    if ($installerProject.Project.Sdk -notmatch '^WixToolset\.Sdk/(\d+\.\d+\.\d+)$') { throw 'Expected an explicitly version-pinned WiX SDK.' }
    $wixVersion = $Matches[1]

    $output = if ($OutputDirectory) { [IO.Path]::GetFullPath($OutputDirectory) } else { Join-Path $root "artifacts\release\$Version" }
    $payload = Join-Path $output 'payload'
    New-Item $output -ItemType Directory -Force | Out-Null
    if (Test-Path $payload) {
        throw "Payload directory already exists: $payload. Use a fresh checkout for a new build."
    }
    New-Item $payload -ItemType Directory | Out-Null

    if ($PreparedBuildDirectory) {
        if (!$SigningCertificateThumbprint) { throw 'Prepared builds are only accepted for signed repackaging.' }
        $prepared = Get-Content (Join-Path $PreparedBuildDirectory 'release-record.json') -Raw | ConvertFrom-Json
        $preparedExe = Join-Path $PreparedBuildDirectory 'payload\Quickminder.exe'
        if ($changes -or $prepared.sourceDirty -or $prepared.sourceCommit -ne $commit.Trim() -or
            $prepared.version -ne $Version -or !$prepared.payloadSha256 -or
            (Get-FileHash $preparedExe).Hash.ToLowerInvariant() -ne $prepared.payloadSha256) {
            throw 'Prepared payload is not the verified candidate from this exact clean source/version.'
        }
        $runtimePatch = $prepared.runtimeFrameworkVersion
        Copy-Item $preparedExe (Join-Path $payload 'Quickminder.exe')
        Copy-Item (Join-Path $PreparedBuildDirectory 'release-record.json') (Join-Path $output 'candidate-record.json')
    } else {
        if ($SigningCertificateThumbprint) { throw 'Signing requires a separate verified candidate; never run application tests with signing credentials.' }
        $runtimeMetadata = Invoke-RestMethod 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json'
        $runtimeMetadata | ConvertTo-Json -Depth 50 | Set-Content (Join-Path $output 'runtime-selection.json')
        $runtimePatch = $runtimeMetadata.'latest-runtime'
        if ($runtimePatch -notmatch '^10\.0\.\d+$' -or
            $runtimeMetadata.'support-phase' -notin @('active', 'maintenance') -or
            [DateTime]$runtimeMetadata.'eol-date' -le [DateTime]::UtcNow) {
            throw 'Cannot select a supported .NET 10 servicing patch.'
        }
        & dotnet run --project tests\Quickminder.Tests -c Release *> (Join-Path $output 'tests.log')
        if ($LASTEXITCODE -ne 0) { throw "Regression checks failed. See $output\tests.log" }
        & dotnet publish src\Quickminder -c Release -r win-x64 --self-contained true `
            -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true `
            -p:DebugType=None "-p:Version=$Version" "-p:RuntimeFrameworkVersion=$runtimePatch" -o $payload *> (Join-Path $output 'publish.log')
        if ($LASTEXITCODE -ne 0) { throw "Publish failed. See $output\publish.log" }
    }
    $files = @(Get-ChildItem $payload -File -Recurse)
    if ($files.Count -ne 1 -or $files[0].Name -ne 'Quickminder.exe') {
        throw 'Expected exactly one self-contained Quickminder.exe; refusing to omit publish files.'
    }
    function Sign-AndVerify([string]$Path) {
        if (!$SignToolPath -or !(Test-Path $SignToolPath) -or $TimestampServer -notmatch '^https://') {
            throw 'Signing requires signtool and an HTTPS RFC3161 timestamp service.'
        }
        & $SignToolPath sign /sha1 $SigningCertificateThumbprint /s My /fd SHA256 /tr $TimestampServer /td SHA256 $Path *>> (Join-Path $output 'signing.log')
        if ($LASTEXITCODE -ne 0) { throw "Signing failed: $Path" }
        & $SignToolPath verify /pa /all /v /tw $Path *>> (Join-Path $output 'signing.log')
        if ($LASTEXITCODE -ne 0) { throw "Signature verification failed: $Path" }
        $signature = Get-AuthenticodeSignature $Path
        if ($signature.Status -ne 'Valid' -or
            $signature.SignerCertificate.Thumbprint -ne $SigningCertificateThumbprint -or
            !$signature.TimeStamperCertificate) { throw "Trusted timestamped publisher verification failed: $Path" }
    }
    if ($SigningCertificateThumbprint) { Sign-AndVerify (Join-Path $payload 'Quickminder.exe') }

    $name = "Quickminder-$Version-win-x64"
    & dotnet build installer\Quickminder.Installer.wixproj -c Release `
        "-p:AppVersion=$Version" "-p:PayloadDirectory=$payload" "-p:OutputName=$name" `
        "-p:BaseIntermediateOutputPath=$output\installer-obj\" `
        "-p:IntermediateOutputPath=$output\installer-obj\Release\" `
        "-p:OutputPath=$output\" *> (Join-Path $output 'installer.log')
    if ($LASTEXITCODE -ne 0) { throw "Installer build failed. See $output\installer.log" }
    $msi = Join-Path $output "$name.msi"
    if (!(Test-Path $msi)) { throw "Installer missing: $msi" }
    if ($SigningCertificateThumbprint) { Sign-AndVerify $msi }
    $installerLog = Get-Content (Join-Path $output 'installer.log') -Raw
    $iceValidation = if ($installerLog -match 'WIX1105') {
        'Unavailable: Windows system policy blocked WiX ICE validation (WIX1105). No suppression or elevation used.'
    } else { 'WiX ICE validation completed.' }
    $warningLines = @(Select-String -Path (Join-Path $output 'installer.log') -Pattern 'warning \w+\d+:')
    # ICE91 is harmless only for per-user-only packages; enforce that contract below.
    $expectedIce91 = "warning WIX1076: ICE91: The file 'QuickminderExe' will be installed to the per user directory 'INSTALLFOLDER'"
    $unexpectedWarnings = @($warningLines | Where-Object {
        $_.Line -notmatch 'warning WIX1105:' -and !$_.Line.Contains($expectedIce91)
    })
    if ($unexpectedWarnings.Count -gt 0) { throw "Unexpected installer warnings. See $output\installer.log" }
    $iceWarnings = @()
    if ($installerLog.Contains($expectedIce91)) {
        $iceWarnings = @('ICE91: expected for per-user-only LocalAppData install; ALLUSERS is blocked. https://learn.microsoft.com/en-us/windows/win32/msi/ice91')
    }

    $windowsInstaller = New-Object -ComObject WindowsInstaller.Installer
    $database = $windowsInstaller.OpenDatabase($msi, 0)
    function Read-MsiValue([string]$Query) {
        $view = $database.OpenView($Query)
        try {
            [void]$view.Execute()
            $row = $view.Fetch()
            if ($null -ne $row) {
                try { $row.StringData(1) }
                finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($row) }
            }
        }
        finally {
            [void]$view.Close()
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
    }
    try {
        if ((Read-MsiValue 'SELECT `Value` FROM `Property` WHERE `Property` = ''ProductVersion''') -ne $Version) {
            throw 'MSI ProductVersion does not match the requested release.'
        }
        if (Read-MsiValue 'SELECT `Value` FROM `Property` WHERE `Property` = ''ALLUSERS''') {
            throw 'MSI must install per-user, not per-machine.'
        }
        if (!(Read-MsiValue 'SELECT `Description` FROM `LaunchCondition` WHERE `Condition` = ''NOT ALLUSERS''')) {
            throw 'MSI must explicitly reject machine-wide installation.'
        }
        if ((Read-MsiValue 'SELECT `Directory_Parent` FROM `Directory` WHERE `Directory` = ''UserProgramsFolder''') -ne 'LocalAppDataFolder' -or
            (Read-MsiValue 'SELECT `Directory_Parent` FROM `Directory` WHERE `Directory` = ''INSTALLFOLDER''') -ne 'UserProgramsFolder') {
            throw 'MSI install directory is not under LocalAppData\Programs.'
        }
        if ((Read-MsiValue 'SELECT `Target` FROM `Shortcut` WHERE `Shortcut` = ''StartMenuShortcut''') -ne '[#QuickminderExe]' -or
            (Read-MsiValue 'SELECT `Directory_` FROM `Shortcut` WHERE `Shortcut` = ''StartMenuShortcut''') -ne 'QuickminderMenu') {
            throw 'MSI Start menu shortcut does not target the installed app.'
        }
        if ((Read-MsiValue 'SELECT `Value` FROM `Registry` WHERE `Root` = 1 AND `Key` = ''Software\Microsoft\Windows\CurrentVersion\Run'' AND `Name` = ''Quickminder''') -ne '"[#QuickminderExe]" --background') {
            throw 'MSI per-user sign-in autostart registry entry is missing or incorrect.'
        }
        if (Read-MsiValue 'SELECT `Name` FROM `_Tables` WHERE `Name` = ''CustomAction''') {
            if (Read-MsiValue 'SELECT `Action` FROM `CustomAction`') {
                throw 'Unexpected installer custom action.'
            }
        }
    }
    finally {
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($database)
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($windowsInstaller)
    }

    $extraction = Join-Path $output 'extracted'
    $extractLog = Join-Path $output 'extract.log'
    $process = Start-Process msiexec.exe -ArgumentList @('/a', "`"$msi`"", '/qn', "TARGETDIR=`"$extraction`"", '/L*v', "`"$extractLog`"") -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw "MSI extraction failed ($($process.ExitCode)). See $extractLog" }
    $extracted = @(Get-ChildItem $extraction -Filter Quickminder.exe -File -Recurse)
    if ($extracted.Count -ne 1 -or
        (Get-FileHash $extracted[0].FullName).Hash -ne (Get-FileHash (Join-Path $payload 'Quickminder.exe')).Hash) {
        throw 'MSI payload did not round-trip with the same SHA-256.'
    }

    $zip = Join-Path $output "$name-portable.zip"
    Compress-Archive -LiteralPath (Join-Path $payload 'Quickminder.exe') -DestinationPath $zip
    $zipExtraction = Join-Path $output 'zip-extracted'
    Expand-Archive $zip $zipExtraction
    if ((Get-FileHash (Join-Path $zipExtraction 'Quickminder.exe')).Hash -ne
        (Get-FileHash (Join-Path $payload 'Quickminder.exe')).Hash) { throw 'Portable ZIP did not round-trip.' }
    $artifacts = @($msi, $zip) | ForEach-Object {
        [ordered]@{
            name = Split-Path $_ -Leaf
            bytes = (Get-Item $_).Length
            sha256 = (Get-FileHash $_ -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
    $record = Join-Path $output 'release-record.json'
    [ordered]@{
        version = $Version
        sourceCommit = $commit.Trim()
        sourceBranch = $branch.Trim()
        sourceDirty = [bool]$changes
        builtUtc = [DateTime]::UtcNow.ToString('o')
        dotnetSdk = $sdk.Trim()
        runtimeFrameworkVersion = $runtimePatch
        payloadSha256 = (Get-FileHash (Join-Path $payload 'Quickminder.exe')).Hash.ToLowerInvariant()
        runtime = 'win-x64'
        configuration = 'Release; self-contained; single-file; native libraries self-extract'
        installer = "WiX $wixVersion; per-user MSI; per-user sign-in autostart (--background, removed on uninstall); preserves notes and preferences on uninstall"
        verification = 'Regression executable passed; single-file payload verified; MSI version, per-user scope, install path, Start shortcut, per-user autostart registry entry and absence of custom actions checked; administrative extraction matches published EXE SHA-256'
        iceValidation = $iceValidation
        iceWarnings = $iceWarnings
        signing = if ($SigningCertificateThumbprint) { "Authenticode SHA256; RFC3161 timestamp; trusted publisher $SigningCertificateThumbprint; EXE signed before packaging; MSI signed after packaging" } else { 'Unsigned candidate; not authorized for publication' }
        signingMode = if ($SigningCertificateThumbprint) { 'signed' } else { 'unsigned' }
        signingCertificateThumbprint = $SigningCertificateThumbprint
        timestampServer = $TimestampServer
        artifacts = $artifacts
    } | ConvertTo-Json -Depth 5 | Set-Content $record -Encoding utf8
    @($msi, $zip, $record) | ForEach-Object {
        '{0}  {1}' -f (Get-FileHash $_ -Algorithm SHA256).Hash.ToLowerInvariant(), (Split-Path $_ -Leaf)
    } | Set-Content (Join-Path $output 'SHA256SUMS.txt') -Encoding ascii
    Write-Output "Release artifacts: $output"
    if ($installerLog -match 'WIX1105') { Write-Warning $iceValidation }
    foreach ($warning in $iceWarnings) { Write-Warning $warning }
    if ($changes) { Write-Warning 'Built from uncommitted changes. Validation only; do not publish this build.' }
}
finally {
    Pop-Location
}
