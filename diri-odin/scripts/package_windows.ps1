# Builds Diri's Windows packages into dist\windows\ (run it on Windows x64). It publishes nothing.
#   diri-<version>-windows-x86_64.zip        unpack anywhere and run diri-odin.exe
#   diri-<version>-windows-x86_64-setup.exe  per-user install under %LOCALAPPDATA%\Programs\Diri
#
# usage: scripts/package_windows.ps1 -Version 2.0.1 -HostDir <folder> [-Step payload|assemble|all]
#   -HostDir   the remote host helpers (host/build.sh on Linux: manifest.tsv and the files it names);
#              Windows can't build them itself
#   -Step      payload: build and stage the files (signing goes between the two steps)
#              assemble: zip and installer from the staged files
# Needs build_windows.ps1's tools and Inno Setup 6.
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$HostDir = "",
    [ValidateSet("payload", "assemble", "all")][string]$Step = "all",
    [switch]$SkipBuild
)
$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot)
if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.]+)?$') { throw "version must be X.Y.Z or X.Y.Z-pre" }
$numeric = "$($Matches[1]).$($Matches[2]).$($Matches[3]).0"
$out = Join-Path $PWD "dist\windows"
$name = "diri-$Version-windows-x86_64"
$payload = Join-Path $out "payload"

if ($Step -ne "assemble") {
    if (-not $HostDir) { throw "-HostDir is required" }
    if (-not $SkipBuild) {
        $env:DIRI_VERSION = $Version
        ./build_windows.ps1 -Release
        if ($LASTEXITCODE) { throw "build failed" }
    }
    if (Test-Path $payload) { Remove-Item -Recurse -Force $payload }
    $cuaSrc = "build\windows\cua"
    if (-not (Test-Path "$cuaSrc\diri-cua.exe") -or -not (Test-Path "$cuaSrc\browser-extension\manifest.json")) {
        throw "no computer-use engine to package in $cuaSrc"
    }
    New-Item -ItemType Directory -Force "$payload\host", "$payload\cua", "$payload\licenses" | Out-Null
    Copy-Item build\windows\diri-odin.exe $payload
    Copy-Item "$cuaSrc\diri-cua.exe" "$payload\cua\diri-cua.exe"
    Copy-Item -Recurse "$cuaSrc\browser-extension" "$payload\cua\browser-extension"
    $manifest = Join-Path $HostDir "manifest.tsv"
    $lines = @(Get-Content $manifest | Where-Object { $_ })
    foreach ($p in "linux-amd64", "linux-arm64", "windows-amd64") {
        if (-not ($lines | Where-Object { $_.StartsWith("$p`t") })) { throw "no $p host helper in $manifest" }
    }
    foreach ($line in $lines) {
        $f = $line -split "`t"
        $file = Join-Path $HostDir $f[3]
        if ((Get-FileHash -Algorithm SHA256 $file).Hash.ToLower() -ne $f[2]) { throw "$($f[3]) doesn't match manifest.tsv" }
        Copy-Item $file "$payload\host\"
    }
    # LF line endings as host/build.sh wrote it; the app reads it with split_lines.
    [IO.File]::WriteAllText("$payload\host\manifest.tsv", (($lines -join "`n") + "`n"))
    if (Get-Command go -ErrorAction SilentlyContinue) {
        New-Item -ItemType Directory -Force "$payload\whatsapp" | Out-Null
        Push-Location whatsapp
        try {
            $env:CGO_ENABLED = "0"
            go build -trimpath -ldflags="-s -w" -o "$payload\whatsapp\diri-whatsapp.exe" .
            if ($LASTEXITCODE) { throw "diri-whatsapp build failed ($LASTEXITCODE)" }
        } finally { Pop-Location }
        New-Item -ItemType Directory -Force "$payload\telegram" | Out-Null
        Push-Location telegram
        try {
            $env:CGO_ENABLED = "0"
            go build -trimpath -ldflags="-s -w" -o "$payload\telegram\diri-telegram.exe" .
            if ($LASTEXITCODE) { throw "diri-telegram build failed ($LASTEXITCODE)" }
        } finally { Pop-Location }
        New-Item -ItemType Directory -Force "$payload\obsidian" | Out-Null
        Push-Location obsidian
        try {
            $env:CGO_ENABLED = "0"
            go build -trimpath -ldflags="-s -w" -o "$payload\obsidian\diri-obsidian.exe" .
            if ($LASTEXITCODE) { throw "diri-obsidian build failed ($LASTEXITCODE)" }
        } finally { Pop-Location }
    }
    Copy-Item ..\LICENSE, ..\NOTICE "$payload\licenses\"
    Copy-Item ..\docs\third-party\*.txt "$payload\licenses\"
    Get-ChildItem -Recurse $payload | Format-Table FullName, Length
}

if ($Step -ne "payload") {
    if (-not (Test-Path "$payload\diri-odin.exe")) { throw "nothing staged in $payload" }
    $zip = Join-Path $out "$name.zip"
    $stage = Join-Path $out $name
    if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
    Copy-Item -Recurse $payload $stage
    if (Test-Path $zip) { Remove-Item $zip }
    Compress-Archive -Path $stage -DestinationPath $zip
    Remove-Item -Recurse -Force $stage

    $iscc = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
    if (-not $iscc) { $iscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" }
    if (-not (Test-Path $iscc)) { throw "Inno Setup 6 is required" }
    & $iscc /Q "/DVersion=$Version" "/DNumericVersion=$numeric" "/DPayload=$payload" "/DOutput=$out" windows\installer.iss
    if ($LASTEXITCODE) { throw "installer failed ($LASTEXITCODE)" }
    Get-Item $zip, (Join-Path $out "$name-setup.exe") | Format-Table Name, Length
}
