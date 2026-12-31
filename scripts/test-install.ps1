# Offline with the archive CI just built, or explicitly test a published upstream release.
param(
    [string]$Archive = 'artifacts\proofline-x86_64-pc-windows-msvc.tar.gz',
    [string]$LiveVersion
)
$ErrorActionPreference = 'Stop'
$root = Join-Path $env:TEMP ("Proofline test '" + [guid]::NewGuid())
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '..\install.ps1')
# Exercise the same registry operations under a disposable key instead of editing the user's PATH.
$testKey = "Software\ProoflineInstallerTest-$([guid]::NewGuid())"
$installer = $source.Replace("CreateSubKey('Environment')", "CreateSubKey('$testKey')")
if ($installer -ceq $source) { throw 'Could not isolate the user PATH' }
$originalPath = $env:Path
$originalDir = $env:PROOFLINE_INSTALL_DIR
$originalVersion = $env:PROOFLINE_VERSION
$originalCheck = $env:PROOFLINE_NO_UPDATE_CHECK
$name = 'proofline-x86_64-pc-windows-msvc.tar.gz'
$target = Join-Path $root 'bin\proofline.exe'

function Check-Install {
    $installer | Invoke-Expression
    if ($LASTEXITCODE -ne 0) { throw 'Installer failed' }
    $actual = & $target --version
    if ($LASTEXITCODE -ne 0 -or $actual -cne "proofline $version") { throw "Unexpected version: $actual" }
    if ((Get-FileHash -LiteralPath $target).Hash -ne $expected) { throw 'Installed binary differs' }
}

function Check-Rejection($message) {
    try {
        $installer | Invoke-Expression
        throw 'Unexpected installation success'
    } catch {
        if ($_.Exception.Message -notlike "*$message*") { throw }
    }
    if ((Get-FileHash -LiteralPath $target).Hash -ne $expected) { throw 'Existing binary changed' }
    if (Get-ChildItem -LiteralPath $env:PROOFLINE_INSTALL_DIR -Force -Filter '.install-*') {
        throw 'Installer left staging files'
    }
}

try {
    $env:PROOFLINE_INSTALL_DIR = Join-Path $root 'bin'
    $env:PROOFLINE_NO_UPDATE_CHECK = '1'
    $env:PROOFLINE_VERSION = $null
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($testKey)
    $key.SetValue('Path', '%LOCALAPPDATA%\other', 'ExpandString')
    $expectedDir = New-Item -ItemType Directory -Path (Join-Path $root 'expected') -Force
    if ($LiveVersion) {
        if ($LiveVersion -eq 'latest') {
            $version = (Invoke-RestMethod -Uri 'https://proofline.sh/cli/latest').Trim()
        } else {
            $version = $LiveVersion
            $env:PROOFLINE_VERSION = "v$version"
        }
        if ($version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+\z') { throw 'Invalid live version' }
        $installer | Invoke-Expression
        if ($LASTEXITCODE -ne 0) { throw 'Live installation failed' }
        # Independently check the installed bytes against the GitHub release asset.
        gh.exe release download "v$version" --repo prooflinedev/cli --pattern $name --dir $root
        if ($LASTEXITCODE -ne 0) { throw 'GitHub release download failed' }
        $Archive = Join-Path $root $name
    } else {
        $package = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\Cargo.toml') |
            Where-Object { $_ -match '^version = ' } | Select-Object -First 1
        $version = $package.Split('"')[1]
        $latest = $version
        $fixture = (Resolve-Path -LiteralPath $Archive).Path
        $digest = (Get-FileHash -LiteralPath $Archive).Hash
        $manifest = "$digest  $name"
        $commit = 'a' * 40
        $reject = $false
        $calls = [Collections.Generic.List[string]]::new()

        # Mock only the two network boundaries. Keep the production trust policy fixed.
        function Invoke-WebRequest([switch]$UseBasicParsing, $Uri, $OutFile) {
            if ($Uri -eq 'https://proofline.sh/cli/latest') {
                $calls.Add('latest')
                return @{ Content = "$latest" + [Environment]::NewLine }
            }
            $base = "https://proofline.sh/cli/download/$latest"
            if ($Uri -eq "$base/$name") { Copy-Item -LiteralPath $fixture -Destination $OutFile }
            elseif ($Uri -eq "$base/SHA256SUMS") { Set-Content -LiteralPath $OutFile -Value $manifest -Encoding ascii }
            else { throw "Unexpected URL: $Uri" }
        }
        function gh.exe {
            $calls.Add($args[0])
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'api') {
                if ("$args" -cne "api --hostname github.com repos/prooflinedev/cli/commits/v$version --jq .sha") {
                    throw "Unexpected tag lookup: $args"
                }
                return $commit
            }
            $policy = '--repo prooflinedev/cli --signer-workflow prooflinedev/cli/.github/workflows/release.yml'
            if ("$args" -cne "attestation verify $($args[2]) $policy --source-digest $commit" -or
                (Get-FileHash -LiteralPath $args[2]).Hash -ne $digest) {
                throw "Unexpected verification: $args"
            }
            if ($reject) { $global:LASTEXITCODE = 1 }
        }
    }

    tar.exe -xzf $Archive -C $expectedDir.FullName proofline.exe
    if ($LASTEXITCODE -ne 0) { throw 'Cannot extract test fixture' }
    $expected = (Get-FileHash -LiteralPath (Join-Path $expectedDir.FullName 'proofline.exe')).Hash
    if ($LiveVersion) {
        if ((Get-FileHash -LiteralPath $target).Hash -ne $expected) { throw 'GitHub asset differs' }
        $actual = & $target --version
        if ($LASTEXITCODE -ne 0 -or $actual -cne "proofline $version") { throw "Unexpected version: $actual" }
        Write-Host "Verified upstream $actual ($expected)"
        return
    }

    Check-Install
    if ("$calls" -ne 'latest api attestation') { throw 'Missing latest lookup or GitHub verification' }
    $calls.Clear()
    $env:PROOFLINE_VERSION = "v$version"
    [IO.File]::WriteAllText($target, 'old executable')
    Check-Install
    if ("$calls" -ne 'api attestation') { throw 'Explicit version should skip latest lookup' }
    $userPath = $key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    if ($userPath -ne "$env:PROOFLINE_INSTALL_DIR;%LOCALAPPDATA%\other" -or $key.GetValueKind('Path') -ne 'ExpandString') {
        throw 'Expected one new user PATH entry and the original unexpanded value'
    }
    if (@($env:Path.Split(';') -eq $env:PROOFLINE_INSTALL_DIR).Count -ne 1 -or
        (Get-Command proofline.exe).Source -ne $target) { throw 'Session PATH check failed' }
    $env:PROOFLINE_VERSION = $null
    $latest = '../invalid'
    Check-Rejection 'Expected a release version'
    $latest = $version
    $env:PROOFLINE_VERSION = $version
    $calls.Clear()
    $manifest = ('0' * 64) + "  $name"
    Check-Rejection 'does not match'
    $manifest = @("$digest  $name", "$digest  $name")
    Check-Rejection 'duplicate'
    $manifest = "$digest  wrong-name  $name"
    Check-Rejection 'invalid'
    $manifest = "$digest  other.tar.gz"
    Check-Rejection 'Missing'
    if ($calls.Count) { throw 'Expected checksum rejection before GitHub calls' }
    $manifest = "$digest  $name"
    $reject = $true
    Check-Rejection 'attestation failed'
    $reject = $false
    $lock = [IO.File]::Open($target, 'Open', 'Read', 'Read')
    try { Check-Rejection 'Close running Proofline' } finally { $lock.Dispose() }

    $fixture = Join-Path $root 'extra.tar.gz'
    Set-Content -LiteralPath (Join-Path $expectedDir.FullName 'extra') -Value 'extra'
    tar.exe -czf $fixture -C $expectedDir.FullName proofline.exe extra
    if ($LASTEXITCODE -ne 0) { throw 'Cannot create test archive' }
    $digest = (Get-FileHash -LiteralPath $fixture).Hash
    $manifest = "$digest  $name"
    Check-Rejection 'Expected only proofline.exe'
    Write-Host "Offline installer checks passed on $($PSVersionTable.PSVersion)"
} finally {
    $env:Path = $originalPath
    if ($key) { $key.Dispose() }
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($testKey, $false)
    $env:PROOFLINE_INSTALL_DIR = $originalDir
    $env:PROOFLINE_VERSION = $originalVersion
    $env:PROOFLINE_NO_UPDATE_CHECK = $originalCheck
    Remove-Item -LiteralPath $root -Recurse -Force
}
