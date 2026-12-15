[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$PreparedBuildDirectory,
    [Parameter(Mandatory)][string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
foreach ($name in @('RELEASE_PFX_BASE64', 'RELEASE_PFX_PASSWORD', 'RELEASE_CERT_THUMBPRINT', 'RELEASE_TIMESTAMP_URL')) {
    if (![Environment]::GetEnvironmentVariable($name)) { throw "Signed publication blocked: missing $name." }
}
$pfx = Join-Path $env:RUNNER_TEMP 'quickminder-signing.pfx'
$certificates = @()
try {
    [IO.File]::WriteAllBytes($pfx, [Convert]::FromBase64String($env:RELEASE_PFX_BASE64))
    $password = ConvertTo-SecureString $env:RELEASE_PFX_PASSWORD -AsPlainText -Force
    $certificates = @(Import-PfxCertificate -FilePath $pfx -CertStoreLocation Cert:\CurrentUser\My -Password $password)
    $certificate = @($certificates | Where-Object { $_.Thumbprint -eq $env:RELEASE_CERT_THUMBPRINT -and $_.HasPrivateKey })
    if ($certificate.Count -ne 1) { throw 'PFX does not contain exactly the expected signing identity/private key.' }
    $signtool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\signtool.exe" |
        Sort-Object FullName -Descending | Select-Object -First 1
    if (!$signtool) { throw 'Windows SDK signtool is unavailable.' }
    & "$PSScriptRoot\Build-Release.ps1" -Version $Version -PreparedBuildDirectory $PreparedBuildDirectory `
        -OutputDirectory $OutputDirectory -SigningCertificateThumbprint $env:RELEASE_CERT_THUMBPRINT `
        -TimestampServer $env:RELEASE_TIMESTAMP_URL -SignToolPath $signtool.FullName
}
finally {
    foreach ($certificate in $certificates) {
        Remove-Item "Cert:\CurrentUser\My\$($certificate.Thumbprint)" -DeleteKey -ErrorAction Continue
    }
    if (Test-Path $pfx) { Remove-Item $pfx }
    foreach ($name in @('RELEASE_PFX_BASE64', 'RELEASE_PFX_PASSWORD')) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
}
