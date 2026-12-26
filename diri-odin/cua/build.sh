#!/usr/bin/env bash
# Builds the native Odin unified computer-use engine (`diri-cua`) into ../build/cua/diri-cua.
# --linux-helpers-only builds the static SSH helpers into ../build/cua-linux/.
# C/Obj-C shims compile once into cua/build/cua_shims.a; Odin-only rebuilds take < 0.5s.
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p build ../build/cua

t0=$(python3 -c 'import time; print(time.time())')

opt_flag="-o:minimal"
run_tests=0
linux_helpers_only=0
for arg in "$@"; do
    case "${arg}" in
        --debug) opt_flag="-o:minimal" ;;
        --release|--speed|--app) opt_flag="-o:speed" ;;
        --test) run_tests=1 ;;
        --linux-helpers-only) linux_helpers_only=1 ;;
    esac
done

host_os="$(uname -s)"

# The manifest lists uploadable SSH helpers. The native Linux build links the
# local libc, so only the static musl builds belong in its manifest.
write_manifest() {
    local out="$1" native="${2:-}" manifest="$1/manifest.tsv.tmp"
    local zig_ver=none build_id arch zig_arch shim_o bin sha
    local odin_flags=(-o:size)
    local hash_cmd=(shasum -a 256)
    if [[ "$host_os" == Linux ]]; then hash_cmd=(sha256sum); fi
    mkdir -p "$out"
    : > "$manifest"
    if command -v zig >/dev/null 2>&1 && { [[ "$native" == macos ]] || [[ "${DIRI_CUA_SKIP_LINUX:-0}" != "1" ]]; }; then
        zig_ver="$(zig version)"
    fi
    if [[ -z "$native" && "$zig_ver" == none ]]; then
        mv "$manifest" "$out/manifest.tsv"
        return
    fi
    if [[ "$host_os" == Linux ]]; then
        odin_flags+=(-source-code-locations:filename)
    fi
    build_id=$({
        cat src/*.odin shims/cua_shims.h shims/linux_cua_shim.c shims/linux_wayland.h shims/linux_overlay.h shims/linux_apps.h
        echo "$opt_flag"
        odin version | awk '{print $NF}'
        echo "zig $zig_ver"
        if [[ "$host_os" == Linux ]]; then echo "built on Linux: ${odin_flags[*]}"; fi
    } | "${hash_cmd[@]}" | cut -c1-16)

    if [[ "$native" == macos ]]; then
        sha=$("${hash_cmd[@]}" "$out/diri-cua" | cut -d' ' -f1)
        printf 'darwin-arm64\t%s\t%s\tdiri-cua\n' "$build_id" "$sha" >> "$manifest"
    fi
    if [[ "$zig_ver" != none && "${DIRI_CUA_SKIP_LINUX:-0}" != "1" ]]; then
        local stb_inc
        stb_inc="-I$(odin root)/vendor/stb/src"
        for arch in amd64 arm64; do
            zig_arch=x86_64
            if [[ "$arch" == arm64 ]]; then zig_arch=aarch64; fi
            bin="$out/diri-cua-linux-$arch"
            shim_o="build/linux_cua_shim_$arch.o"
            if [[ ! -f "$shim_o" || build.sh -nt "$shim_o" || shims/linux_cua_shim.c -nt "$shim_o" ||
                  shims/cua_shims.h -nt "$shim_o" || shims/cua_overlay_track.h -nt "$shim_o" ||
                  shims/linux_wayland.h -nt "$shim_o" || shims/linux_overlay.h -nt "$shim_o" || shims/linux_apps.h -nt "$shim_o" ]]; then
                zig cc -target "$zig_arch-linux-musl" -O2 -Wall -Wextra "$stb_inc" -c shims/linux_cua_shim.c -o "$shim_o"
            fi
            if [[ ! -x "$bin" || "$shim_o" -nt "$bin" ]] ||
               [[ -n "$(find src -name '*.odin' -newer "$bin" -print -quit)" ]]; then
                odin build src "${odin_flags[@]}" "-target:linux_$arch" -build-mode:obj -out:"$out/cua_linux_$arch.o"
                zig cc -target "$zig_arch-linux-musl" -static -s -o "$bin" "$out/cua_linux_$arch.o" "$shim_o" -lm
                rm -f "$out/cua_linux_$arch.o"
                chmod 700 "$bin"
            fi
            sha=$("${hash_cmd[@]}" "$bin" | cut -d' ' -f1)
            printf 'linux-%s\t%s\t%s\tdiri-cua-linux-%s\n' "$arch" "$build_id" "$sha" "$arch" >> "$manifest"
        done
    fi
    mv "$manifest" "$out/manifest.tsv"
}

if [[ "$linux_helpers_only" == 1 ]]; then
    write_manifest ../build/cua-linux
    exit 0
fi

if [[ "${host_os}" == "Linux" ]]; then
    cc_bin="${CC:-$(command -v clang || command -v gcc || command -v cc)}"
    shim_o="$(pwd)/build/linux_cua_shim.o"
    if [[ ! -f "${shim_o}" || shims/linux_wayland.h -nt "${shim_o}" || shims/linux_overlay.h -nt "${shim_o}" || shims/linux_apps.h -nt "${shim_o}" || shims/linux_cua_shim.c -nt "${shim_o}" || shims/cua_shims.h -nt "${shim_o}" || shims/cua_overlay_track.h -nt "${shim_o}" ]]; then
        "${cc_bin}" -O2 -Wall -Wextra -I"$(odin root)/vendor/stb/src" -c shims/linux_cua_shim.c -o "${shim_o}"
    fi
    if [[ "${run_tests}" -eq 1 ]]; then
        rc=0
        odin test src -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FANCY=false -extra-linker-flags:"${shim_o} -lm" || rc=$?
        rm -f src.bin
        exit "${rc}"
    fi
    odin build src "${opt_flag}" -out:../build/cua/diri-cua -extra-linker-flags:"${shim_o} -lm"
    chmod 700 ../build/cua/diri-cua
    arch_norm="$(uname -m)"
    case "${arch_norm}" in
        x86_64|amd64) arch_norm="amd64" ;;
        aarch64|arm64) arch_norm="arm64" ;;
    esac
    write_manifest ../build/cua
    rm -rf ../build/cua/browser-extension
    mkdir -p ../build/cua/browser-extension
    cp chrome-ext/manifest.json chrome-ext/background.js chrome-ext/timers.js chrome-ext/timers-gate.js chrome-ext/controls.js ../build/cua/browser-extension/
    cp -R chrome-ext/icons ../build/cua/browser-extension/icons
    t1=$(python3 -c 'import time; print(time.time())')
    elapsed=$(python3 -c "print(f'{$t1 - $t0:.2f}s')")
    size=$(du -h ../build/cua/diri-cua | awk '{print $1}')
    echo "==> Built ../build/cua/diri-cua (linux-${arch_norm}, ${size}, ${opt_flag}) in ${elapsed}"
    exit 0
fi

archs="${DIRI_ARCHS:-$(uname -m)}" # as in ../build.sh
arch_flags=()
for a in ${archs}; do arch_flags+=(-arch "${a}"); done
has_archs() { # file
    local have a
    have=" $(lipo -archs "$1" 2>/dev/null) "
    for a in ${archs}; do [[ "${have}" == *" ${a} "* ]] || return 1; done
}

llama_inc=""
if [[ -f /opt/homebrew/include/llama.h ]]; then
    llama_inc="-I/opt/homebrew/include"
elif [[ -f /usr/local/include/llama.h ]]; then
    llama_inc="-I/usr/local/include"
fi

# The edge light on driven windows has its own small Metal library (shims/cua_rim.metal).
if [[ ! -f build/cua_rim_lib.h || shims/cua_rim.metal -nt build/cua_rim_lib.h || build.sh -nt build/cua_rim_lib.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c shims/cua_rim.metal -o build/cua_rim.air
    xcrun -sdk macosx metallib build/cua_rim.air -o build/cua_rim.metallib
    python3 - <<'PY'
data = open("build/cua_rim.metallib", "rb").read()
hex_bytes = ",".join(str(b) for b in data)
open("build/cua_rim_lib.h", "w").write(f"static const unsigned char CUA_RIM_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int CUA_RIM_METALLIB_LEN = {len(data)};\n")
PY
fi

if ! has_archs build/cua_shims.a || [[ ! -f build/cua_shims.a \
   || shims/cua_shims.h -nt build/cua_shims.a \
   || shims/cua_overlay_track.h -nt build/cua_shims.a \
   || shims/cua_rim.h -nt build/cua_shims.a \
   || shims/macos_cua_rim.m -nt build/cua_shims.a \
   || build/cua_rim_lib.h -nt build/cua_shims.a \
   || shims/macos_cua_skylight.m -nt build/cua_shims.a \
   || shims/macos_cua_shim.m -nt build/cua_shims.a \
   || shims/macos_cua_overlay.m -nt build/cua_shims.a \
   || shims/macos_cua_recorder.m -nt build/cua_shims.a \
   || shims/macos_cua_js.m -nt build/cua_shims.a \
   || shims/sim_cua_shim.m -nt build/cua_shims.a \
   || shims/llama_cua_shim.c -nt build/cua_shims.a ]]; then
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_skylight.m -o build/macos_cua_skylight.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_shim.m -o build/macos_cua_shim.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_overlay.m -o build/macos_cua_overlay.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_rim.m -o build/macos_cua_rim.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_recorder.m -o build/macos_cua_recorder.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_js.m -o build/macos_cua_js.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/sim_cua_shim.m -o build/sim_cua_shim.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -Wall -Wextra ${llama_inc} -c shims/llama_cua_shim.c -o build/llama_cua_shim.o
    rm -f build/cua_shims.a
    libtool -static -o build/cua_shims.a build/macos_cua_skylight.o build/macos_cua_shim.o build/macos_cua_overlay.o build/macos_cua_rim.o build/macos_cua_recorder.o build/macos_cua_js.o build/sim_cua_shim.o build/llama_cua_shim.o
fi

if [[ "${run_tests}" -eq 1 ]]; then
    rc=0
    odin test src -define:ODIN_TEST_THREADS=1 -minimum-os-version:14.0 \
        -extra-linker-flags:"-framework Cocoa -framework Carbon -framework ApplicationServices -framework CoreAudio -framework CoreGraphics -framework QuartzCore -framework Metal -framework ScreenCaptureKit -framework Vision -framework ImageIO -framework UniformTypeIdentifiers -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework JavaScriptCore" || rc=$?
    rm -f src.bin
    exit "${rc}"
fi

slices=(); parts=()
for a in ${archs}; do # each on a core of its own
    mkdir -p "build/bin/${a}"
    odin build src "${opt_flag}" \
        "-target:$([[ "${a}" == arm64 ]] && echo darwin_arm64 || echo darwin_amd64)" \
        -minimum-os-version:14.0 \
        -out:"build/bin/${a}/diri-cua" \
        -extra-linker-flags:"-framework Cocoa -framework Carbon -framework ApplicationServices -framework CoreAudio -framework CoreGraphics -framework QuartzCore -framework Metal -framework ScreenCaptureKit -framework Vision -framework ImageIO -framework UniformTypeIdentifiers -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework JavaScriptCore" &
    parts+=($!); slices+=("build/bin/${a}/diri-cua")
done
for p in "${parts[@]}"; do wait "$p"; done
rm -f ../build/cua/diri-cua
if [[ "${#slices[@]}" -eq 1 ]]; then cp "${slices[0]}" ../build/cua/diri-cua; else lipo -create "${slices[@]}" -output ../build/cua/diri-cua; fi

chmod 700 ../build/cua/diri-cua

write_manifest ../build/cua macos

# Browser extension: shipped unpacked next to diri-cua (browser-setup copies it from there)
# and as the zip for the Chrome Web Store. store/ holds listing text, not extension files.
rm -rf ../build/cua/browser-extension ../build/cua/diri-browser-extension.zip
mkdir -p ../build/cua/browser-extension
cp chrome-ext/manifest.json chrome-ext/background.js chrome-ext/timers.js chrome-ext/timers-gate.js chrome-ext/controls.js ../build/cua/browser-extension/
cp -R chrome-ext/icons ../build/cua/browser-extension/icons
# The Web Store assigns its own id and rejects a "key", so the zip leaves it out.
store_dir=$(mktemp -d)
cp -R ../build/cua/browser-extension/. "${store_dir}/"
python3 -c 'import json,sys; p=sys.argv[1]; m=json.load(open(p)); m.pop("key",None); json.dump(m,open(p,"w"),indent=2)' "${store_dir}/manifest.json"
(cd "${store_dir}" && zip -qrX - manifest.json background.js timers.js timers-gate.js controls.js icons) > ../build/cua/diri-browser-extension.zip
rm -rf "${store_dir}"

t1=$(python3 -c 'import time; print(time.time())')
elapsed=$(python3 -c "print(f'{$t1 - $t0:.2f}s')")
size=$(du -h ../build/cua/diri-cua | awk '{print $1}')
echo "==> Built ../build/cua/diri-cua (${size}, ${opt_flag}) in ${elapsed}"
