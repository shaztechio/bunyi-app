# Copyright 2026 Shazron Abdullah and Bunyi contributors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$Path,
    [string]$Thumbprint = $env:CERTUM_KEY_ID,
    [string]$SignToolPath = $env:BUNYI_SIGNTOOL,
    [switch]$VerifyOnly,
    [switch]$AllowAnyTrustedPublisher
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Authenticode signing requires Windows.' }
if ($AllowAnyTrustedPublisher -and -not $VerifyOnly) {
    throw '-AllowAnyTrustedPublisher can only be used with -VerifyOnly.'
}
if (-not $AllowAnyTrustedPublisher) {
    $Thumbprint = ($Thumbprint -replace '\s', '').ToUpperInvariant()
    if ($Thumbprint -notmatch '^[0-9A-F]{40}$') { throw 'CERTUM_KEY_ID must be a SHA-1 certificate thumbprint (40 hex characters).' }
}
if (-not $SignToolPath) {
    # SimplySign exposes its certificate through the x64 provider.
    $sdk = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/bin'
    $candidates = @(Get-ChildItem -Path "$sdk/*/x64/signtool.exe" -File |
        Sort-Object { [version]$_.Directory.Parent.Name } -Descending)
    if (-not $candidates.Count) { throw 'Install the Windows SDK x64 SignTool, or set BUNYI_SIGNTOOL.' }
    $SignToolPath = $candidates[0].FullName
}
$SignToolPath = (Resolve-Path -LiteralPath $SignToolPath).Path
$files = @($Path | ForEach-Object { (Resolve-Path -LiteralPath $_).Path } | Sort-Object -Unique)
if (-not $files.Count) { throw 'No files supplied for signing.' }

function Test-SignedByThumbprint([string]$FilePath, [string]$ExpectedThumbprint) {
    $sig = Get-AuthenticodeSignature -LiteralPath $FilePath
    return $sig.Status -eq 'Valid' -and
        $sig.SignerCertificate -and
        $sig.SignerCertificate.Thumbprint -eq $ExpectedThumbprint -and
        [bool]$sig.TimeStamperCertificate
}

if (-not $VerifyOnly) {
    $certificate = Get-Item -LiteralPath "Cert:\CurrentUser\My\$Thumbprint" -ErrorAction Stop
    if (-not $certificate.HasPrivateKey -or $certificate.NotAfter -le (Get-Date) -or $certificate.NotBefore -gt (Get-Date)) {
        throw 'The signing certificate must be valid and connected to its private key.'
    }
    # Batch signing to stay well below Windows command-line limits and retry only
    # remaining unsigned files on transient SimplySign or TSA hiccups.
    $signBatchSize = 20
    $maxAttempts = 3
    for ($offset = 0; $offset -lt $files.Count; $offset += $signBatchSize) {
        $end = [Math]::Min($offset + $signBatchSize - 1, $files.Count - 1)
        $pending = @($files[$offset..$end])
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            & $SignToolPath sign /sha1 $Thumbprint /fd SHA256 /tr http://time.certum.pl /td SHA256 @pending
            if ($LASTEXITCODE -eq 0) {
                $pending = @()
                break
            }
            $exitCode = $LASTEXITCODE
            $pending = @($pending | Where-Object { -not (Test-SignedByThumbprint $_ $Thumbprint) })
            if (-not $pending.Count) { break }
            if ($attempt -eq $maxAttempts) {
                throw "SignTool signing failed after $maxAttempts attempts (exit $exitCode) for $($pending.Count) file(s): $($pending -join ', ')"
            }
            Write-Warning "SignTool signing attempt $attempt failed (exit $exitCode); retrying $($pending.Count) remaining file(s)..."
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

foreach ($file in $files) {
    $signature = Get-AuthenticodeSignature -LiteralPath $file
    if ($signature.Status -ne 'Valid') {
        throw "Invalid or missing Authenticode signature ($($signature.Status)): $file"
    }
    if (-not $AllowAnyTrustedPublisher -and
        (-not $signature.SignerCertificate -or $signature.SignerCertificate.Thumbprint -ne $Thumbprint)) {
        throw "Unexpected publisher certificate: $file"
    }
    if (-not $signature.TimeStamperCertificate) { throw "Missing trusted timestamp: $file" }
}

$verifyBatchSize = 40
for ($offset = 0; $offset -lt $files.Count; $offset += $verifyBatchSize) {
    $end = [Math]::Min($offset + $verifyBatchSize - 1, $files.Count - 1)
    $batch = @($files[$offset..$end])
    $verifyOutput = & $SignToolPath verify /pa /all /tw @batch 2>&1
    if ($LASTEXITCODE -ne 0) {
        $verifyOutput | ForEach-Object { [Console]::Error.WriteLine($_.ToString()) }
        throw "SignTool verification failed (exit $LASTEXITCODE) for batch starting with: $($batch[0])"
    }
}
