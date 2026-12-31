# Windows PowerShell 5.1 and PowerShell 7. Run from a reviewed checkout:
#   .\install.ps1 [--no-path] [--setup [--org ID [--organization PROVIDER/PATH]]]
& {
    $ErrorActionPreference = 'Stop'
    $architecture = $env:PROCESSOR_ARCHITEW6432
    if (!$architecture) { $architecture = $env:PROCESSOR_ARCHITECTURE }
    if ($env:OS -ne 'Windows_NT' -or $architecture -ne 'AMD64') {
        throw 'The PowerShell installer requires x64 Windows.'
    }

    $addToPath = $true
    if ($args.Count -and $args[0] -in '--no-path','--add-to-path') {
        $addToPath = $args[0] -eq '--add-to-path'
        $args = @($args | Select-Object -Skip 1)
    }
    $setup = $args.Count -and $args[0] -eq '--setup'
    $initArgs = @($args | Select-Object -Skip 1)
    if (($args.Count -and !$setup) -or $initArgs.Count -notin 0,2,4 -or
        ($initArgs.Count -and ($initArgs[0] -ne '--org' -or !$initArgs[1])) -or
        ($initArgs.Count -eq 4 -and ($initArgs[2] -ne '--organization' -or !$initArgs[3]))) {
        throw 'Usage: .\install.ps1 [--no-path] [--setup [--org ID [--organization PROVIDER/PATH]]]'
    }
    if ($setup) { Get-Command git.exe -ErrorAction Stop | Out-Null }
    Get-Command gh.exe, tar.exe -ErrorAction Stop | Out-Null

    $directory = $env:PROOFLINE_INSTALL_DIR
    if (!$directory) { $directory = Join-Path $env:LOCALAPPDATA 'Programs\proofline\bin' }
    $directory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($directory)
    if ($addToPath -and $directory -match '[%;]') { throw 'Cannot add a directory containing % or ; to PATH.' }
    $binary = Join-Path $directory 'proofline.exe'
    $command = "& '" + $binary.Replace("'", "''") + "'"
    $name = 'proofline-x86_64-pc-windows-msvc.tar.gz'
    $repo = 'prooflinedev/cli'
    $work = Join-Path $directory ('.install-' + [guid]::NewGuid())
    $archive = Join-Path $work $name
    $sums = Join-Path $work 'SHA256SUMS'
    $candidate = Join-Path $work 'proofline.exe'
    $protocol = [Net.ServicePointManager]::SecurityProtocol
    $previousCheck = $env:PROOFLINE_NO_UPDATE_CHECK
    try {
        if ($PSVersionTable.PSVersion.Major -eq 5) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        }
        $version = $env:PROOFLINE_VERSION
        if (!$version) {
            $version = (Invoke-WebRequest -UseBasicParsing -Uri 'https://proofline.sh/cli/latest').Content.Trim()
        }
        $version = $version -replace '^v', ''
        if ($version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+\z') { throw 'Expected a release version x.y.z' }
        $release = "https://proofline.sh/cli/download/$version"
        $env:PROOFLINE_NO_UPDATE_CHECK = '1'
        [IO.Directory]::CreateDirectory($work) | Out-Null
        Invoke-WebRequest -UseBasicParsing -Uri "$release/$name" -OutFile $archive
        Invoke-WebRequest -UseBasicParsing -Uri "$release/SHA256SUMS" -OutFile $sums
        $entries = @(Get-Content -LiteralPath $sums | Where-Object {
            $_ -cmatch ('\s+\*?' + [regex]::Escape($name) + '\z')
        })
        $entryPattern = '^([0-9a-f]{64})\s+\*?' + [regex]::Escape($name) + '\z'
        if ($entries.Count -ne 1 -or $entries[0] -notmatch $entryPattern) {
            throw "Missing, duplicate or invalid SHA256SUMS entry for $name"
        }
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $Matches[1]) {
            throw 'Archive does not match SHA256SUMS.'
        }

        # Resolve annotated and lightweight tags to commits. Never trust a fork's workflow.
        $commit = gh.exe api --hostname github.com "repos/$repo/commits/v$version" --jq .sha
        if ($LASTEXITCODE -ne 0 -or $commit -notmatch '^[0-9a-f]{40}$') {
            throw "Could not resolve $repo v$version. Check gh auth status."
        }
        gh.exe attestation verify $archive --repo $repo --signer-workflow "$repo/.github/workflows/release.yml" --source-digest $commit
        if ($LASTEXITCODE -ne 0) { throw 'GitHub release build attestation failed.' }

        $members = @(tar.exe -tzf $archive)
        if ($LASTEXITCODE -ne 0 -or $members.Count -ne 1 -or $members[0] -cne 'proofline.exe') {
            throw 'Expected only proofline.exe in the release archive.'
        }
        $listing = @(tar.exe -tvzf $archive)
        if ($LASTEXITCODE -ne 0 -or $listing.Count -ne 1 -or $listing[0] -notlike '-*') {
            throw 'Expected a regular executable in the release archive.'
        }
        tar.exe -xzf $archive -C $work proofline.exe
        if ($LASTEXITCODE -ne 0) { throw 'Could not extract proofline.exe.' }
        $reported = & $candidate --version
        if ($LASTEXITCODE -ne 0 -or $reported -cne "proofline $version") {
            throw "Expected proofline $version, got $reported"
        }
        # Windows can briefly retain an image lock after --version exits.
        for ($attempt = 0; ; $attempt++) {
            try {
                if ([IO.File]::Exists($binary)) {
                    [IO.File]::Replace($candidate, $binary, (Join-Path $work 'previous.exe'))
                } else {
                    [IO.File]::Move($candidate, $binary)
                }
                break
            } catch [IO.IOException], [UnauthorizedAccessException] {
                if ($attempt -ge 5 -or ![IO.File]::Exists($candidate)) {
                    throw "Could not install $binary. Close running Proofline processes and retry. $_"
                }
                Start-Sleep -Milliseconds 200
            }
        }
    } finally {
        $env:PROOFLINE_NO_UPDATE_CHECK = $previousCheck
        [Net.ServicePointManager]::SecurityProtocol = $protocol
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    }

    Write-Host "Installed $reported at $binary"
    if ($addToPath) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
        try {
            $raw = $key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
            if ([Environment]::ExpandEnvironmentVariables($raw).Split(';') -notcontains $directory) {
                $kind = if ($raw) { $key.GetValueKind('Path') } else { 'ExpandString' }
                $key.SetValue('Path', "$directory;$raw", $kind)
            }
        } finally { $key.Dispose() }
        if ($env:Path.Split(';') -notcontains $directory) { $env:Path = "$directory;$env:Path" }
    }
    if (!$setup) {
        Write-Host "To sign in, run: $command init"
        return
    }
    foreach ($client in 'claude-code','cursor','codex') {
        & $binary agent install $client --yes --if-present --quiet
        if ($LASTEXITCODE -ne 0) { Write-Warning "Skipped $client. Run: $command agent install $client --print" }
    }
    & $binary init @initArgs
    $status = $LASTEXITCODE
    if ($status -ne 0) {
        $reason = switch ($status) {
            2 { 'GitHub App installation timed out' }
            3 { 'Sign-in did not finish' }
            4 { 'Proofline could not be reached' }
            default { 'Initialization failed' }
        }
        $quoted = foreach ($arg in $initArgs) { "'" + $arg.Replace("'", "''") + "'" }
        Write-Warning "$reason. Retry: $command init $($quoted -join ' ')"
        exit $status
    }
} @args
