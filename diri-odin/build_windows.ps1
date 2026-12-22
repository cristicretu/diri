# Builds the Windows app into build\windows\diri-odin.exe. Needs odin (dev-2026-11), LLVM's clang,
# and the Visual Studio C++ tools with a Windows SDK. -Release optimizes; -Test runs the tests;
# -Trace prints where it crashed.
param([switch]$Release, [switch]$Test, [switch]$Trace)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
$out = "build\windows"
New-Item -ItemType Directory -Force $out | Out-Null
function Run { param([string]$exe) & $exe @args; if ($LASTEXITCODE -ne 0) { throw "$exe failed ($LASTEXITCODE)" } }

$sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\fxc.exe" | Sort-Object FullName | Select-Object -Last 1 -ExpandProperty DirectoryName
$clang = (Get-Command clang -ErrorAction SilentlyContinue).Source
if (-not $clang) { $clang = "$env:ProgramFiles\LLVM\bin\clang.exe" }
$ar = Join-Path (Split-Path $clang) "llvm-lib.exe"
$tag = if ($env:DIRI_BUILD_TAG) { $env:DIRI_BUILD_TAG } else { "g" + (git rev-parse --short HEAD) }
$version = if ($env:DIRI_VERSION) { $env:DIRI_VERSION } else { "2.0.0" }
$label = if ($Release) { "" } else { "dev $tag" }

foreach ($s in @("vs", "ps")) {
    Run "$sdk\fxc.exe" /nologo /O3 /T "${s}_4_0" /E "${s}_main" /D HLSL=1 /Fh "$out\quad_$s.h" /Vn "g_${s}_main" src\plat\quad.shader
}
Run "$sdk\rc.exe" /nologo /fo "$out\diri.res" windows\diri.rc

$stb = Join-Path (odin root) "vendor\stb\src"
$flags = @("--target=x86_64-pc-windows-msvc", "-O2", "-Wall", "-Wextra", "-Wno-unused-function", "-Wno-missing-braces", "-Wno-missing-field-initializers",
    "-Dstrdup=_strdup", "-D_CRT_SECURE_NO_WARNINGS", "-D_CRT_NONSTDC_NO_WARNINGS", "-I$out", "-I$stb", "-DDIRI_VERSION=`"$version`"", "-DDIRI_BUILD=`"$tag`"", "-DDIRI_BUILD_LABEL=`"$label`"")
if ($Trace) { $flags += @("-g", "-gcodeview", "-DDIRI_CRASH_TRACE") }
$objs = @()
foreach ($f in "plat\plat_common.c", "plat\plat_icons.c", "plat\plat_events.c", "plat\plat_stubs.c", "plat\plat_win32.c", "plat\posix_win32.c", "plat\plat_text_dw.cpp", "plat\plat_d3d.cpp", "daemon_win32.c") {
    $o = "$out\$([IO.Path]::GetFileNameWithoutExtension($f)).obj"
    $std = if ($f.EndsWith(".cpp")) { "-std=c++17" } else { "-std=gnu11" }
    Run $clang @flags $std -c "src\$f" -o $o
    $objs += $o
}
foreach ($f in Get-ChildItem "src\vendor\quickjs\*.c") {
    $o = "$out\qjs_$($f.BaseName).obj"
    Run $clang --target=x86_64-pc-windows-msvc -O2 -w -DWIN32_LEAN_AND_MEAN -D_WIN32_WINNT=0x0601 -D_CRT_SECURE_NO_WARNINGS -D_CRT_NONSTDC_NO_WARNINGS -Isrc\vendor\quickjs -std=gnu11 -c $f.FullName -o $o
    $objs += $o
}
foreach ($f in Get-ChildItem "src\vendor\wasm3\*.c") {
    $o = "$out\w3_$($f.BaseName).obj"
    Run $clang --target=x86_64-pc-windows-msvc -O2 -w -Dd_m3HasWASI=0 -Dd_m3HasMetaWASI=0 -Dd_m3HasUVWASI=0 -Dd_m3HasGasMetering=1 -D_CRT_SECURE_NO_WARNINGS -Isrc\vendor\wasm3 -std=gnu11 -c $f.FullName -o $o
    $objs += $o
}
Run $clang @flags -Isrc\vendor\quickjs -std=gnu11 -c "src\plugin_qjs.c" -o "$out\plugin_qjs.obj"
$objs += "$out\plugin_qjs.obj"
Run $clang @flags -Dd_m3HasWASI=0 -Dd_m3HasMetaWASI=0 -Dd_m3HasUVWASI=0 -Dd_m3HasGasMetering=1 -Isrc\vendor\wasm3 -std=gnu11 -c "src\plugin_wasm.c" -o "$out\plugin_wasm.obj"
$objs += "$out\plugin_wasm.obj"
Run $ar /nologo "/out:src\platform_windows.lib" @objs

$libs = "d3d11.lib dxgi.lib dwrite.lib dwmapi.lib imm32.lib ole32.lib oleaut32.lib uuid.lib shell32.lib user32.lib gdi32.lib ws2_32.lib winhttp.lib advapi32.lib psapi.lib userenv.lib /STACK:8388608 /OPT:REF /OPT:ICF" # the stack macOS and Linux give the main thread
if ($Test) {
    $first = ((python scripts/platform/run_tests.py - windows names) -split ",")[0..29] -join "," # odin starts the program itself; the rest run it again
    odin test src -o:minimal -define:ODIN_TEST_FANCY=false "-define:ODIN_TEST_NAMES=$first" "-define:DIRI_BUILD_TAG=$tag" "-out:$out\diri-tests.exe" "-extra-linker-flags:$libs" -keep-executable
    "odin test: exit $LASTEXITCODE"
    Run python scripts/platform/run_tests.py "$out\diri-tests.exe" windows
    exit
}
$opt = if ($Release) { @("-o:speed", "-define:DIRI_RELEASE=true") } else { @("-o:minimal", "-define:DIRI_RELEASE=false") }
if ($Trace) { $opt = @("-o:minimal", "-debug", "-define:DIRI_RELEASE=true") }
Run odin build src @opt "-define:DIRI_BUILD_TAG=$tag" "-out:$out\diri-odin.exe" "-subsystem:windows" "-resource:$out\diri.res" "-extra-linker-flags:$libs"
Get-Item "$out\diri-odin.exe" | Format-Table Name, Length
