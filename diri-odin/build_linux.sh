#!/usr/bin/env bash
# Builds the Linux app into build/linux/diri-odin. Run it on Linux. Needs odin (dev-2026-11), clang,
# and the headers of X11, EGL, GLES, FreeType, HarfBuzz, fontconfig and SQLite:
#   apt install clang libx11-dev libegl-dev libgles-dev libfreetype-dev libharfbuzz-dev libfontconfig-dev libsqlite3-dev
# --release optimizes; DIRI_VERSION and DIRI_BUILD_TAG name the build as in build.sh.
set -euo pipefail
cd "$(dirname "$0")"
out=build/linux
mkdir -p "$out"
opt="-o:minimal"; release="-define:DIRI_RELEASE=false"
[[ "${1:-}" == "--release" ]] && { opt="-o:speed"; release="-define:DIRI_RELEASE=true"; }
[[ "${1:-}" == "--test" ]] && shift && test=1 || test=0
tag="${DIRI_BUILD_TAG:-g$(git rev-parse --short HEAD 2>/dev/null || echo local)}"

# The shaders as C strings.
for s in quad blur; do
    { echo "static const char *const k_${s}_shader ="; sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/^/    "/' -e 's/$/\\n"/' "src/plat/$s.shader"; echo ';'; } > "$out/${s}_shader_src.h"
done

cflags=(-std=gnu11 -O2 -g1 -ffunction-sections -Wall -Wextra -Wno-unused-function -I"$out" -I"$(odin root)/vendor/stb/src"
    -DDIRI_VERSION="\"${DIRI_VERSION:-2.0.0}\"" -DDIRI_BUILD="\"$tag\"" -DDIRI_BUILD_LABEL="\"$([[ "$release" == *true ]] || echo "dev $tag")\""
    $(pkg-config --cflags freetype2 harfbuzz fontconfig))
objs=()
for f in src/plat/{plat_common,plat_icons,plat_text_ft,plat_gl,plat_linux,plat_events,plat_compat,plat_stubs}.c src/{daemon_posix,phone_posix}.c; do
    o="$out/$(basename "${f%.c}").o"
    "${CC:-clang}" "${cflags[@]}" -c "$f" -o "$o" &
    objs+=("$o")
done
for f in src/vendor/quickjs/*.c; do
    o="$out/qjs_$(basename "${f%.c}").o"
    "${CC:-clang}" -std=gnu11 -O2 -g1 -ffunction-sections -w -Isrc/vendor/quickjs -c "$f" -o "$o" &
    objs+=("$o")
done
for f in src/vendor/wasm3/*.c; do
    o="$out/w3_$(basename "${f%.c}").o"
    "${CC:-clang}" -std=gnu11 -O2 -g1 -ffunction-sections -w -Dd_m3HasWASI=0 -Dd_m3HasMetaWASI=0 -Dd_m3HasUVWASI=0 -Dd_m3HasGasMetering=1 -Isrc/vendor/wasm3 -c "$f" -o "$o" &
    objs+=("$o")
done
"${CC:-clang}" "${cflags[@]}" -Isrc/vendor/quickjs -c src/plugin_qjs.c -o "$out/plugin_qjs.o" &
objs+=("$out/plugin_qjs.o")
"${CC:-clang}" "${cflags[@]}" -Dd_m3HasWASI=0 -Dd_m3HasMetaWASI=0 -Dd_m3HasUVWASI=0 -Dd_m3HasGasMetering=1 -Isrc/vendor/wasm3 -c src/plugin_wasm.c -o "$out/plugin_wasm.o" &
objs+=("$out/plugin_wasm.o")
wait
for o in "${objs[@]}"; do [[ -f "$o" ]]; done
rm -f src/platform_linux.a
ar rcs src/platform_linux.a "${objs[@]}"

libs="-lX11 -lEGL -lGLESv2 -lfreetype -lharfbuzz -lfontconfig -lsqlite3 -lpthread -ldl -lm -Wl,--build-id -Wl,--gc-sections -Wl,--as-needed"
if [[ "$test" == 1 ]]; then
    export TMPDIR="${TMPDIR:-/tmp}" # macOS always sets it
    odin build src -build-mode:test -o:minimal -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_THREADS=1 -define:DIRI_BUILD_TAG="$tag" -out:"$out/diri-tests" -extra-linker-flags:"$libs" "$@"
    python3 scripts/platform/run_tests.py "$out/diri-tests" linux
    exit
fi
odin build src "$opt" "$release" -define:DIRI_BUILD_TAG="$tag" -define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144 -out:"$out/diri-odin" -extra-linker-flags:"$libs"
if [[ "$release" == *true ]]; then strip "$out/diri-odin"; fi
ls -l "$out/diri-odin"
