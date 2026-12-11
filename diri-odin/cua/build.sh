#!/usr/bin/env bash
# Builds the native Odin unified computer-use engine (`diri-cua`) into ../build/cua/diri-cua.
# C/Obj-C shims compile once into cua/build/cua_shims.a; Odin-only rebuilds take < 0.5s.
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p build ../build/cua

t0=$(python3 -c 'import time; print(time.time())')

opt_flag="-o:minimal"
for arg in "$@"; do
    case "${arg}" in
        --debug) opt_flag="-o:minimal" ;;
        --release|--speed|--app) opt_flag="-o:speed" ;;
    esac
done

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

if ! has_archs build/cua_shims.a || [[ ! -f build/cua_shims.a \
   || shims/cua_shims.h -nt build/cua_shims.a \
   || shims/macos_cua_skylight.m -nt build/cua_shims.a \
   || shims/macos_cua_shim.m -nt build/cua_shims.a \
   || shims/macos_cua_overlay.m -nt build/cua_shims.a \
   || shims/macos_cua_recorder.m -nt build/cua_shims.a \
   || shims/sim_cua_shim.m -nt build/cua_shims.a \
   || shims/llama_cua_shim.c -nt build/cua_shims.a ]]; then
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_skylight.m -o build/macos_cua_skylight.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_shim.m -o build/macos_cua_shim.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_overlay.m -o build/macos_cua_overlay.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/macos_cua_recorder.m -o build/macos_cua_recorder.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c shims/sim_cua_shim.m -o build/sim_cua_shim.o
    clang "${arch_flags[@]}" -O2 -mmacosx-version-min=14.0 -Wall -Wextra ${llama_inc} -c shims/llama_cua_shim.c -o build/llama_cua_shim.o
    rm -f build/cua_shims.a
    libtool -static -o build/cua_shims.a build/macos_cua_skylight.o build/macos_cua_shim.o build/macos_cua_overlay.o build/macos_cua_recorder.o build/sim_cua_shim.o build/llama_cua_shim.o
fi

slices=()
for a in ${archs}; do
    mkdir -p "build/bin/${a}"
    odin build src "${opt_flag}" \
        "-target:$([[ "${a}" == arm64 ]] && echo darwin_arm64 || echo darwin_amd64)" \
        -minimum-os-version:14.0 \
        -out:"build/bin/${a}/diri-cua" \
        -extra-linker-flags:"-framework Cocoa -framework Carbon -framework ApplicationServices -framework CoreGraphics -framework QuartzCore -framework ScreenCaptureKit -framework Vision -framework ImageIO -framework UniformTypeIdentifiers -framework AVFoundation -framework CoreMedia -framework CoreVideo"
    slices+=("build/bin/${a}/diri-cua")
done
rm -f ../build/cua/diri-cua
if [[ "${#slices[@]}" -eq 1 ]]; then cp "${slices[0]}" ../build/cua/diri-cua; else lipo -create "${slices[@]}" -output ../build/cua/diri-cua; fi

chmod 700 ../build/cua/diri-cua

# Browser extension: shipped unpacked next to diri-cua (browser-setup copies it from there)
# and as the zip for the Chrome Web Store. store/ holds listing text, not extension files.
rm -rf ../build/cua/browser-extension ../build/cua/diri-browser-extension.zip
mkdir -p ../build/cua/browser-extension
cp chrome-ext/manifest.json chrome-ext/background.js chrome-ext/timers.js ../build/cua/browser-extension/
cp -R chrome-ext/icons ../build/cua/browser-extension/icons
# The Web Store assigns its own id and rejects a "key", so the zip leaves it out.
store_dir=$(mktemp -d)
cp -R ../build/cua/browser-extension/. "${store_dir}/"
python3 -c 'import json,sys; p=sys.argv[1]; m=json.load(open(p)); m.pop("key",None); json.dump(m,open(p,"w"),indent=2)' "${store_dir}/manifest.json"
(cd "${store_dir}" && zip -qrX - manifest.json background.js timers.js icons) > ../build/cua/diri-browser-extension.zip
rm -rf "${store_dir}"

t1=$(python3 -c 'import time; print(time.time())')
elapsed=$(python3 -c "print(f'{$t1 - $t0:.2f}s')")
size=$(du -h ../build/cua/diri-cua | awk '{print $1}')
echo "==> Built ../build/cua/diri-cua (${size}, ${opt_flag}) in ${elapsed}"
