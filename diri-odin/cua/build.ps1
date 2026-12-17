# Builds the native Odin unified computer-use engine (`diri-cua.exe`) into ..\build\cua\diri-cua.exe.
# Needs Odin (dev-2026-11), LLVM clang, and the Visual Studio C++ Windows SDK.
# Usage:
#   .\build.ps1            # debug/minimal build
#   .\build.ps1 -Release   # optimized build (-o:speed)
#   .\build.ps1 -Test      # compile & run `odin test src -define:ODIN_TEST_THREADS=1`
param(
    [switch]$Release,
    [switch]$Test,
    [ValidateSet("amd64")]
    [string]$Arch = "amd64"
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

New-Item -ItemType Directory -Force build, ..\build\cua | Out-Null

function Run {
    param([string]$exe)
    & $exe @args
    if ($LASTEXITCODE -ne 0) { throw "$exe failed ($LASTEXITCODE)" }
}

$clang = (Get-Command clang -ErrorAction SilentlyContinue).Source
if (-not $clang) { $clang = "$env:ProgramFiles\LLVM\bin\clang.exe" }
if (-not (Test-Path $clang)) { throw "clang not found; install LLVM or Visual Studio Clang tools" }
$ar = Join-Path (Split-Path $clang) "llvm-lib.exe"
if (-not (Test-Path $ar)) { $ar = (Get-Command lib.exe -ErrorAction SilentlyContinue).Source }
if (-not $ar) { throw "llvm-lib.exe / lib.exe not found" }

$clangTarget = if ($Arch -eq "arm64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
$odinTarget  = if ($Arch -eq "arm64") { "windows_arm64" } else { "windows_amd64" }

$shimObj = "build\win_cua_shim_${Arch}.obj"
$shimLib = "build\cua_shims.lib"

$needShim = (-not (Test-Path $shimLib)) -or
            (-not (Test-Path $shimObj)) -or
            ((Get-Item shims\win_cua_shim.c).LastWriteTime -gt (Get-Item $shimLib).LastWriteTime) -or
            ((Get-Item shims\cua_shims.h).LastWriteTime -gt (Get-Item $shimLib).LastWriteTime)

if ($needShim) {
    Run $clang "--target=$clangTarget" -std=c11 -O2 -Wall -Wextra -Wno-unused-function -Wno-missing-braces -Wno-missing-field-initializers -D_CRT_SECURE_NO_WARNINGS -D_CRT_NONSTDC_NO_WARNINGS -c shims\win_cua_shim.c -o $shimObj
    if (Test-Path $shimLib) { Remove-Item -Force $shimLib }
    Run $ar /nologo "/out:$shimLib" $shimObj
}

$libs = "user32.lib gdi32.lib dwmapi.lib ole32.lib oleaut32.lib uuid.lib uiautomationcore.lib psapi.lib windowscodecs.lib shell32.lib advapi32.lib ws2_32.lib /STACK:8388608 /OPT:REF /OPT:ICF"

if ($Test) {
    $rc = 0
    try {
        & odin test src -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FANCY=false "-target:$odinTarget" "-extra-linker-flags:$libs"
        $rc = $LASTEXITCODE
    } finally {
        if (Test-Path src.bin) { Remove-Item -Force src.bin -ErrorAction SilentlyContinue }
        if (Test-Path src.exe) { Remove-Item -Force src.exe -ErrorAction SilentlyContinue }
    }
    if ($rc -ne 0) { exit $rc }
    exit 0
}

$opt = if ($Release) { "-o:speed" } else { "-o:minimal" }
$outExe = "..\build\cua\diri-cua.exe"
Run odin build src $opt "-target:$odinTarget" "-out:$outExe" "-extra-linker-flags:$libs"

# Copy unpacked Chrome/Edge/Brave browser extension next to diri-cua.exe
$extOut = "..\build\cua\browser-extension"
if (Test-Path $extOut) { Remove-Item -Recurse -Force $extOut }
New-Item -ItemType Directory -Force $extOut | Out-Null
Copy-Item chrome-ext\manifest.json, chrome-ext\background.js, chrome-ext\timers.js, chrome-ext\timers-gate.js, chrome-ext\controls.js $extOut\
Copy-Item -Recurse chrome-ext\icons $extOut\icons

$item = Get-Item $outExe
Write-Host ("==> Built {0} ({1:N0} bytes, {2}, {3})" -f $outExe, $item.Length, $odinTarget, $opt)
