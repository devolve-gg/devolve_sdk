# Devolve Publisher CLI installer for Windows.
#
# The installer verifies the release key authorization with the pinned
# Ed25519 root, then verifies the downloads manifest with a delegated key.
# It checks the ZIP hash and target before executing the installer payload.
#
$ErrorActionPreference = 'Stop'

$RootPubKey = 'p4PxSbLj9/YgH0O9enQ9hi4IeQMgiMNR1FCRkRXvZZQ='
$BinDir = if ($env:DEVOLVE_BIN_DIR) {
    $env:DEVOLVE_BIN_DIR
} else {
    Join-Path $env:LOCALAPPDATA 'Devolve\bin'
}
$Source = if ($env:DEVOLVE_INSTALL_SOURCE) {
    $env:DEVOLVE_INSTALL_SOURCE
} else {
    'https://devolve.gg'
}
$ExpectedSha256 = if ($env:DEVOLVE_INSTALL_SHA256) {
    $env:DEVOLVE_INSTALL_SHA256.Trim().ToLowerInvariant()
} else {
    ''
}

function Get-ReleaseFile([string]$File, [string]$Destination) {
    if ($isHttps) {
        $url = $Source.TrimEnd('/') + '/agents/publish/' + $File
        Invoke-WebRequest -UseBasicParsing -Uri $url -MaximumRedirection 0 -TimeoutSec 120 -OutFile $Destination
    } else {
        $local = Join-Path $Source $File
        if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {
            throw "Missing release file: $local"
        }
        Copy-Item -LiteralPath $local -Destination $Destination
    }
}

function Test-Ed25519Key([string]$Key) {
    if ($Key -cnotmatch '\A[A-Za-z0-9+/]{43}=\z') { return $false }
    $raw = [Convert]::FromBase64String($Key)
    return ($raw.Length -eq 32 -and [Convert]::ToBase64String($raw) -ceq $Key)
}

function Test-Ed25519Signature([string]$Key, [string]$Data, [string]$Signature) {
    if ((Get-Item -LiteralPath $Signature).Length -ne 64) { return $false }
    # RFC 8410 SubjectPublicKeyInfo prefix for a raw 32-byte Ed25519 key.
    $prefix = [byte[]](0x30,0x2a,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x21,0x00)
    $keyPath = Join-Path $stage 'key.der'
    [IO.File]::WriteAllBytes($keyPath, [byte[]]($prefix + [Convert]::FromBase64String($Key)))
    try {
        & $OpenSsl pkeyutl -verify -pubin -inkey $keyPath -keyform DER -rawin -in $Data -sigfile $Signature 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

if (-not [IO.Path]::IsPathRooted($BinDir)) {
    throw "Use an absolute DEVOLVE_BIN_DIR: $BinDir"
}

$isHttps = $Source.StartsWith('https://')
if (-not $isHttps -and -not [IO.Path]::IsPathRooted($Source)) {
    throw 'Supply an https:// origin or an absolute directory for DEVOLVE_INSTALL_SOURCE.'
}

if ($ExpectedSha256 -and $ExpectedSha256 -notmatch '^[0-9a-f]{64}$') {
    throw 'Expected DEVOLVE_INSTALL_SHA256 to be a 64-character hexadecimal SHA-256 digest.'
}

$arch = if ($env:PROCESSOR_ARCHITEW6432) {
    $env:PROCESSOR_ARCHITEW6432
} else {
    $env:PROCESSOR_ARCHITECTURE
}
if ($arch -notin 'AMD64', 'ARM64') {
    throw 'Unsupported Windows architecture.'
}

$target = "windows-$($arch.ToLowerInvariant())"
$name = "devolve-$target.zip"

try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    # Ignore on platforms where TLS 1.2+ is already enforced by the runtime.
}

$OpenSsl = (Get-Command openssl -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $OpenSsl -and $env:ProgramFiles) {
    $gitOpenSsl = Join-Path $env:ProgramFiles 'Git/usr/bin/openssl.exe'
    if (Test-Path -LiteralPath $gitOpenSsl -PathType Leaf) { $OpenSsl = $gitOpenSsl }
}
if (-not $OpenSsl) {
    throw 'OpenSSL 3 is required to verify Devolve release signatures. Install it or use the OpenSSL bundled with Git for Windows.'
}

[void][IO.Directory]::CreateDirectory($BinDir)
$dest = Join-Path $BinDir 'devolve.exe'
$stage = Join-Path $BinDir ('.devolve-install-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($stage)

try {
    $manifestPath = Join-Path $stage 'downloads.json'
    $manifestSignature = Join-Path $stage 'downloads.json.sig'
    $keyPolicyPath = Join-Path $stage 'release-keys.json'
    $keyPolicySignature = Join-Path $stage 'release-keys.json.sig'
    Get-ReleaseFile 'release-keys.json' $keyPolicyPath
    Get-ReleaseFile 'release-keys.json.sig' $keyPolicySignature
    Get-ReleaseFile 'downloads.json' $manifestPath
    Get-ReleaseFile 'downloads.json.sig' $manifestSignature

    if (-not (Test-Ed25519Signature $RootPubKey $keyPolicyPath $keyPolicySignature)) {
        throw 'Release key authorization signature failed against the pinned root key.'
    }
    $policy = Get-Content -LiteralPath $keyPolicyPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($policy.type -cne 'devolve-cli-release-keys' -or
        ($policy.format -isnot [int] -and $policy.format -isnot [long]) -or $policy.format -ne 1 -or
        ($policy.expires -isnot [int] -and $policy.expires -isnot [long]) -or $policy.expires -le $now -or
        $policy.keys -isnot [array] -or $policy.keys.Count -lt 1 -or $policy.keys.Count -gt 8) {
        throw 'Invalid or expired release key authorization.'
    }
    $verified = $false
    foreach ($key in $policy.keys) {
        if ($key -isnot [string] -or $key -ceq $RootPubKey -or -not (Test-Ed25519Key $key)) {
            throw 'Invalid delegated release key.'
        }
        if (Test-Ed25519Signature $key $manifestPath $manifestSignature) { $verified = $true }
    }
    if (-not $verified) {
        throw 'Downloads manifest signature failed against all authorized release keys.'
    }

    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $entry = $manifest.$target
    if ($null -eq $entry) {
        throw "Release target not found in downloads.json: $target"
    }
    if ($entry.file -cne $name) {
        throw "Unexpected archive filename in downloads.json for ${target}: $($entry.file)"
    }
    if ($null -ne $entry.PSObject.Properties['updateKey'] -and $entry.updateKey) {
        if ($entry.updateKey -cne $RootPubKey) {
            throw 'Unexpected updateKey in downloads.json.'
        }
    }

    $manifestSha = [string]$entry.sha256
    if ($manifestSha -cnotmatch '^[0-9a-f]{64}$') {
        throw "Invalid sha256 in downloads.json for $target."
    }
    if ($ExpectedSha256 -and $manifestSha -ne $ExpectedSha256) {
        throw "Manifest SHA-256 ($manifestSha) does not match DEVOLVE_INSTALL_SHA256 ($ExpectedSha256)."
    }

    $zip = Join-Path $stage 'release.zip'
    Get-ReleaseFile $name $zip

    $actualSha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualSha -ne $manifestSha) {
        throw "Checksum mismatch for $name."
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    $exe = Join-Path $stage 'devolve.exe'
    try {
        $zipEntry = $archive.GetEntry('devolve.exe')
        if ($null -eq $zipEntry) {
            throw "Missing devolve.exe inside $name."
        }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($zipEntry, $exe, $true)
    } finally {
        $archive.Dispose()
    }

    $version = & $exe --version
    if ($LASTEXITCODE -ne 0 -or $version -notlike "devolve *($target,*") {
        throw "Incorrect release target (got: $version, expected target: $target)."
    }

    Move-Item -LiteralPath $exe -Destination $dest -Force
    Write-Output "Installed $version at $dest"
    $pathEntries = ($env:PATH -split ';') | ForEach-Object { $_.TrimEnd('\') }
    if ($BinDir.TrimEnd('\') -notin $pathEntries) {
        Write-Output "Add $BinDir to PATH if needed."
    }
} finally {
    if (Test-Path -LiteralPath $stage) {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}
