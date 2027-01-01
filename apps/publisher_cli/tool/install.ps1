param(
    [Parameter(Mandatory=$true)][string]$Source,
    [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$Sha256,
    [string]$BinDir = $(if ($env:DEVOLVE_BIN_DIR) { $env:DEVOLVE_BIN_DIR } else { Join-Path $env:LOCALAPPDATA 'Devolve\bin' })
)
$ErrorActionPreference = 'Stop'
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
if ($arch -notin 'AMD64','ARM64') { throw 'Unsupported Windows architecture.' }
$target = "windows-$($arch.ToLowerInvariant())"
$name = "devolve-$target.zip"
$dest = Join-Path $BinDir 'devolve.exe'
if (Test-Path -LiteralPath $dest) { throw "Already installed at $dest. Run devolve update." }
$stage = Join-Path $BinDir ('.devolve-install-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($stage)
try {
    $zip = Join-Path $stage 'release.zip'
    if ($Source.StartsWith('https://')) {
        $url = $Source.TrimEnd('/') + '/agents/publish/' + $name
        Invoke-WebRequest -UseBasicParsing -Uri $url -MaximumRedirection 0 -TimeoutSec 120 -OutFile $zip
    } else {
        Copy-Item -LiteralPath (Join-Path $Source $name) -Destination $zip
    }
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $Sha256) { throw "Checksum mismatch for $name." }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    $exe = Join-Path $stage 'devolve.exe'
    try {
        [IO.Compression.ZipFileExtensions]::ExtractToFile($archive.GetEntry('devolve.exe'), $exe)
    } finally { $archive.Dispose() }
    $version = & $exe --version
    if ($LASTEXITCODE -ne 0 -or $version -notlike "devolve *($target,*") { throw 'Incorrect release target.' }
    [IO.File]::Move($exe, $dest)
    Write-Output "Installed $version at $dest" "Add $BinDir to PATH if needed."
} finally { [IO.Directory]::Delete($stage, $true) }
