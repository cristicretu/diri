#!/usr/bin/env bash
# Builds the Linux app and computer-use engine into build/linux/. Needs odin (dev-2026-11), clang, python3,
# and the headers of X11, EGL, GLES, FreeType, HarfBuzz, fontconfig and SQLite:
#   apt install clang libx11-dev libegl-dev libgles-dev libfreetype-dev libharfbuzz-dev libfontconfig-dev libsqlite3-dev
# --release optimizes; DIRI_VERSION and DIRI_BUILD_TAG name the build as in build.sh.
set -euo pipefail
cd "$(dirname "$0")"
out=build/linux
mkdir -p "$out"
opt="-o:minimal"; release="-define:DIRI_RELEASE=false"; debug=()
[[ "${1:-}" == "--release" ]] && { opt="-o:speed"; release="-define:DIRI_RELEASE=true"; debug=(-debug); } # line tables for crash reports; scripts/linux_symbols.sh takes them out again
[[ "${1:-}" == "--test" ]] && shift && test=1 || test=0
tag="${DIRI_BUILD_TAG:-g$(git rev-parse --short HEAD 2>/dev/null || echo local)}"

# The shaders as C strings.
for s in plat/quad plat/blur surprise; do
    f="src/$s.shader"; s="${s#plat/}"
    { echo "static const char *const k_${s}_shader ="; sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/^/    "/' -e 's/$/\\n"/' "$f"; echo ';'; } > "$out/${s}_shader_src.h"
done

text_flags="$(pkg-config --cflags freetype2 harfbuzz fontconfig)"
read -r -a text_cflags <<< "$text_flags"
cflags=(-std=gnu11 -O2 -g1 -ffunction-sections -Wall -Wextra -Wno-unused-function -I"$out" -I"$(odin root)/vendor/stb/src"
    -DDIRI_VERSION="\"${DIRI_VERSION:-2.0.0}\"" -DDIRI_BUILD="\"$tag\"" -DDIRI_BUILD_LABEL="\"$([[ "$release" == *true ]] || echo "dev $tag")\""
    "${text_cflags[@]}")
objs=()
for f in src/plat/{plat_common,plat_icons,plat_text_ft,plat_gl,plat_linux,plat_events,plat_compat,plat_stubs,plat_crash,plat_media}.c src/{daemon_posix,phone_posix}.c; do
    o="$out/$(basename "${f%.c}").o"
    "${CC:-clang}" "${cflags[@]}" -c "$f" -o "$o" &
    objs+=("$o")
done
for f in src/vendor/quickjs/*.c; do
    o="$out/qjs_$(basename "${f%.c}").o"
    "${CC:-clang}" -std=gnu11 -O2 -g1 -ffunction-sections -w -Isrc/vendor/quickjs -c "$f" -o "$o" &
    objs+=("$o")
done
"${CC:-clang}" "${cflags[@]}" -Isrc/vendor/quickjs -c src/plugin_qjs.c -o "$out/plugin_qjs.o" &
objs+=("$out/plugin_qjs.o")
"${CC:-clang}" "${cflags[@]}" -c src/plugin_sandbox.c -o "$out/plugin_sandbox.o" &
objs+=("$out/plugin_sandbox.o")
"${CC:-clang}" "${cflags[@]}" -c src/plugin_watch.c -o "$out/plugin_watch.o" &
objs+=("$out/plugin_watch.o")
wait
for o in "${objs[@]}"; do [[ -f "$o" ]]; done
rm -f src/platform_linux.a
ar rcs src/platform_linux.a "${objs[@]}"

libs="-lX11 -lEGL -lGLESv2 -lfreetype -lharfbuzz -lfontconfig -lsqlite3 -lpthread -ldl -lm -Wl,--build-id -Wl,--gc-sections -Wl,--as-needed -Wl,--wrap=pthread_create" # plat_crash.c wraps it
if [[ "$test" == 1 ]]; then
    export TMPDIR="${TMPDIR:-/tmp}" # macOS always sets it
    odin build src -build-mode:test -o:minimal -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_THREADS=1 -define:DIRI_BUILD_TAG="$tag" -out:"$out/diri-tests" -extra-linker-flags:"$libs" "$@"
    python3 scripts/platform/run_tests.py "$out/diri-tests" linux
    exit
fi
odin build src "$opt" "${debug[@]}" "$release" -define:DIRI_BUILD_TAG="$tag" -define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144 -out:"$out/diri-odin" -extra-linker-flags:"$libs"
if [[ "$release" == *true ]]; then scripts/linux_symbols.sh "$out/diri-odin"; fi
# A release downloads the one somebody adds (src/connectors.odin).
if [[ "$release" != *true ]] && command -v go >/dev/null 2>&1; then
    whatsapp/build.sh
    telegram/build.sh
    obsidian/build.sh
fi
ls -l "$out/diri-odin"

# Keep test builds independent of the engine. Cache the bundled copy separately
# from build/cua, which can also be rebuilt by running cua/build.sh directly.
cua_args=()
cua_mode=debug
if [[ "$release" == *true ]]; then
    cua_args=(--release)
    cua_mode=release
fi
cua_stamp="$out/.cua-build-mode"
if [[ ! -x "$out/cua/diri-cua" || ! -f "$out/cua/manifest.tsv" ||
      ! -f "$out/cua/browser-extension/manifest.json" || ! -f "$cua_stamp" ]] ||
   [[ "$(<"$cua_stamp")" != "$cua_mode" ]] ||
   [[ -n "$(find cua/build.sh cua/src cua/shims cua/chrome-ext -newer "$cua_stamp" -print -quit)" ]]; then
    DIRI_CUA_SKIP_LINUX=1 cua/build.sh "${cua_args[@]}"
    rm -f "$cua_stamp"
    rm -rf "$out/cua"
    install -Dm755 build/cua/diri-cua "$out/cua/diri-cua"
    install -m644 build/cua/manifest.tsv "$out/cua/manifest.tsv"
    cp -R build/cua/browser-extension "$out/cua/"
    printf '%s\n' "$cua_mode" > "$cua_stamp"
fi
