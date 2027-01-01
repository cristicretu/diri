# Builds the Windows app into build\windows\diri-odin.exe. Needs odin (dev-2026-11), LLVM's clang,
# and the Visual Studio C++ tools with a Windows SDK. -Release optimizes; -Test runs the tests;
# -Trace prints where it crashed.
param([switch]$Release, [switch]$Test, [switch]$Trace)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
$out = "build\windows"
New-Item -ItemType Directory -Force $out | Out-Null
# Warnings on stderr are not failures: Windows PowerShell 5.1 would stop on them under "Stop".
function Run { param([string]$exe) $ErrorActionPreference = "Continue"; & $exe @args 2>&1 | ForEach-Object { "$_" }; if ($LASTEXITCODE -ne 0) { throw "$exe failed ($LASTEXITCODE)" } }

$sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\fxc.exe" | Sort-Object FullName | Select-Object -Last 1 -ExpandProperty DirectoryName
$clang = (Get-Command clang -ErrorAction SilentlyContinue).Source
if (-not $clang) { $clang = "$env:ProgramFiles\LLVM\bin\clang.exe" }
$ar = Join-Path (Split-Path $clang) "llvm-lib.exe"
$tag = if ($env:DIRI_BUILD_TAG) { $env:DIRI_BUILD_TAG } else { "g" + (git rev-parse --short HEAD) }
$version = if ($env:DIRI_VERSION) { $env:DIRI_VERSION } else { "2.0.0" }
$label = if ($Release) { "" } else { "dev $tag" }

if ($version -match '^(\d+)\.(\d+)\.(\d+)') {
    $verMajor = $Matches[1]; $verMinor = $Matches[2]; $verPatch = $Matches[3]
} else {
    $verMajor = 2; $verMinor = 0; $verPatch = 0
}
# The version strings go in a header: Windows PowerShell 5.1 drops quotes inside native arguments.
Set-Content "$out\diri_build.h" -Encoding ascii "#define DIRI_VERSION `"$version`"`n#define DIRI_BUILD `"$tag`"`n#define DIRI_BUILD_LABEL `"$label`"`n#define DIRI_VER_MAJOR $verMajor`n#define DIRI_VER_MINOR $verMinor`n#define DIRI_VER_PATCH $verPatch`n#define DIRI_NUMERIC_VERSION `"$verMajor.$verMinor.$verPatch.0`""

foreach ($s in @("vs", "ps")) {
    Run "$sdk\fxc.exe" /nologo /O3 /T "${s}_4_0" /E "${s}_main" /D HLSL=1 /Fh "$out\quad_$s.h" /Vn "g_${s}_main" src\plat\quad.shader
}
foreach ($s in @("blur_vs", "down_ps", "axis_ps", "comp_ps")) {
    Run "$sdk\fxc.exe" /nologo /O3 /T "$($s.Substring($s.Length - 2))_4_0" /E $s /D HLSL=1 /Fh "$out\$s.h" /Vn "g_$s" src\plat\blur.shader
}
# What a send can turn into (src\plat\plat_surprise.h): each program of surprise.shader, several at a time.
$jobs = @(Select-String -Path src\surprise.shader -Pattern '^([VF])S\((\w+)\)' | ForEach-Object {
    $name = $_.Matches[0].Groups[2].Value
    $kind = if ($_.Matches[0].Groups[1].Value -eq "V") { "vs_4_0" } else { "ps_4_0" }
    @{ name = $name; args = "/nologo /O3 /Qstrip_debug /Qstrip_reflect /T $kind /E $name /D HLSL=1 /Fh $out\sur_$name.h /Vn g_sur_$name src\surprise.shader" }
})
$running = @()
foreach ($j in $jobs) {
    while (@($running | Where-Object { -not $_.p.HasExited }).Count -ge [Math]::Max(2, [Environment]::ProcessorCount)) { Start-Sleep -Milliseconds 20 }
    $p = Start-Process "$sdk\fxc.exe" $j.args -NoNewWindow -PassThru -RedirectStandardOutput "$out\sur_$($j.name).log" -RedirectStandardError "$out\sur_$($j.name).err"
    $null = $p.Handle # or its exit code is lost
    $running += @{ p = $p; name = $j.name }
}
foreach ($r in $running) {
    $r.p.WaitForExit()
    if ($r.p.ExitCode -ne 0) { Get-Content "$out\sur_$($r.name).err"; throw "fxc failed on $($r.name) ($($r.p.ExitCode))" }
}
Set-Content "$out\surprise_code.h" -Encoding ascii (($jobs | ForEach-Object { "#include `"sur_$($_.name).h`"" }) -join "`n")
Run "$sdk\rc.exe" /nologo /I "$out" /fo "$out\diri.res" windows\diri.rc

$stb = Join-Path (odin root) "vendor\stb\src"
$flags = @("--target=x86_64-pc-windows-msvc", "-O2", "-Wall", "-Wextra", "-Wno-unused-function", "-Wno-missing-braces", "-Wno-missing-field-initializers",
    "-Dstrdup=_strdup", "-D_CRT_SECURE_NO_WARNINGS", "-D_CRT_NONSTDC_NO_WARNINGS", "-I$out", "-I$stb", "-include", "$out\diri_build.h")
if ($Trace) { $flags += @("-g", "-gcodeview", "-DDIRI_CRASH_TRACE") }
$objs = @()
foreach ($f in "plat\plat_common.c", "plat\plat_icons.c", "plat\plat_events.c", "plat\plat_stubs.c", "plat\plat_win32.c", "plat\posix_win32.c", "plat\term_win32.c", "plat\plat_text_dw.cpp", "plat\plat_d3d.cpp", "daemon_win32.c") {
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
Run $clang @flags -Isrc\vendor\quickjs -std=gnu11 -c "src\plugin_qjs.c" -o "$out\plugin_qjs.obj"
$objs += "$out\plugin_qjs.obj"
Run $clang @flags -std=gnu11 -c "src\plugin_sandbox.c" -o "$out\plugin_sandbox.obj"
$objs += "$out\plugin_sandbox.obj"
Run $clang @flags -std=gnu11 -c "src\plugin_watch.c" -o "$out\plugin_watch.obj"
$objs += "$out\plugin_watch.obj"
Run $ar /nologo "/out:src\platform_windows.lib" @objs

$libs = "d3d11.lib dxgi.lib dwrite.lib dwmapi.lib imm32.lib ole32.lib oleaut32.lib uuid.lib shell32.lib user32.lib gdi32.lib ws2_32.lib iphlpapi.lib winhttp.lib advapi32.lib psapi.lib userenv.lib /STACK:8388608 /OPT:REF /OPT:ICF" # the stack macOS and Linux give the main thread
if ($Test) {
    # In quotes: PowerShell cuts a bare -build-mode:test in two, and odin then builds the app instead.
    Run odin build src "-build-mode:test" "-o:minimal" "-define:ODIN_TEST_FANCY=false" "-define:ODIN_TEST_THREADS=1" "-define:DIRI_BUILD_TAG=$tag" "-out:$out\diri-tests.exe" "-extra-linker-flags:$libs"
    Run python scripts/platform/run_tests.py "$out\diri-tests.exe" windows
    exit
}
$opt = if ($Release) { @("-o:speed", "-define:DIRI_RELEASE=true") } else { @("-o:minimal", "-define:DIRI_RELEASE=false") }
if ($Trace) { $opt = @("-o:minimal", "-debug", "-define:DIRI_RELEASE=true") }
Run odin build src @opt "-define:DIRI_BUILD_TAG=$tag" "-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144" "-out:$out\diri-odin.exe" "-subsystem:windows" "-resource:$out\diri.res" "-extra-linker-flags:$libs"
Get-Item "$out\diri-odin.exe" | Format-Table Name, Length

# Keep test builds independent of the engine. Cache the bundled copy separately
# from build\cua, which can also be rebuilt by running cua\build.ps1 directly.
$cuaMode = if ($Release) { "release" } else { "debug" }
$cuaStamp = "$out\.cua-build-mode"
$needCua = (-not (Test-Path "$out\cua\diri-cua.exe")) -or
           (-not (Test-Path "$out\cua\browser-extension\manifest.json")) -or
           (-not (Test-Path $cuaStamp)) -or
           ((Get-Content $cuaStamp -Raw).Trim() -ne $cuaMode)
if (-not $needCua) {
    $stampTime = (Get-Item $cuaStamp).LastWriteTime
    $newer = Get-ChildItem cua\build.ps1, cua\src, cua\shims, cua\chrome-ext -Recurse -File |
        Where-Object { $_.LastWriteTime -gt $stampTime } | Select-Object -First 1
    if ($newer) { $needCua = $true }
}
if ($needCua) {
    # A hashtable: `if` unrolls an array to one string (or $null), and splatting a string passes its letters.
    $cuaArgs = @{}
    if ($Release) { $cuaArgs.Release = $true }
    # cua\build.ps1 moves into cua\ and stays there, so come back for the copies below.
    Push-Location $PSScriptRoot
    try { & .\cua\build.ps1 @cuaArgs } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "cua\build.ps1 failed ($LASTEXITCODE)" }
    Remove-Item -Force $cuaStamp -ErrorAction SilentlyContinue
    if (Test-Path "$out\cua") { Remove-Item -Recurse -Force "$out\cua" }
    New-Item -ItemType Directory -Force "$out\cua" | Out-Null
    Copy-Item build\cua\diri-cua.exe "$out\cua\diri-cua.exe"
    Copy-Item -Recurse build\cua\browser-extension "$out\cua\browser-extension"
    Set-Content -LiteralPath "$out\.cua-build-mode" -Value $cuaMode # named: in CI the positional form got "release" as its path
}
