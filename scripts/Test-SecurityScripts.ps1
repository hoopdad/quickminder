$ErrorActionPreference = 'Stop'
$directory = Join-Path ([IO.Path]::GetTempPath()) "quickminder-security-$([Guid]::NewGuid().ToString('N'))"
New-Item $directory -ItemType Directory | Out-Null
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
    'PASS: bundle extraction, traversal/bounds/format/compression rejection, absent signing credentials fail closed.'
}
finally { Remove-Item $directory -Recurse -Force }
