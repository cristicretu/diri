#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p build

# The Macs this build runs on: the one building it, or both (scripts/package_beta.sh).
archs="${DIRI_ARCHS:-$(uname -m)}"
arch_flags=()
for a in ${archs}; do
    case "${a}" in
        arm64|x86_64) arch_flags+=(-arch "${a}") ;;
        *) echo "DIRI_ARCHS: unknown '${a}' (arm64, x86_64)" >&2; exit 1 ;;
    esac
done
export DIRI_ARCHS="${archs}" # cua/build.sh
odin_arch() { [[ "$1" == arm64 ]] && echo darwin_arm64 || echo darwin_amd64; }
has_archs() { # file
    local have a
    have=" $(lipo -archs "$1" 2>/dev/null) "
    for a in ${archs}; do [[ "${have}" == *" ${a} "* ]] || return 1; done
}

# Parts that don't need each other build at once; finish waits for them all and stops on the first failure.
parts=()
also() { "$@" & parts+=($!); }
finish() { local p; for p in ${parts[@]+"${parts[@]}"}; do wait "$p" || { kill "${parts[@]}" 2>/dev/null || true; exit 1; }; done; parts=(); }

t0=$(python3 -c 'import time; print(time.time())')

# AOT-compile shader.metal -> precompiled metallib only when shader.metal changes
if [[ ! -f build/shader_src.h || src/shader.metal -nt build/shader_src.h || build.sh -nt build/shader_src.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c src/shader.metal -o build/shader.air
    xcrun -sdk macosx metallib build/shader.air -o build/shader.metallib
    python3 -c '
data = open("build/shader.metallib", "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open("build/shader_src.h", "w").write(f"static const unsigned char DIRI_SHADER_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_SHADER_METALLIB_LEN = {len(data)};\n")
'
fi

# The welcome's closing wave has a library of its own, loaded only when it plays (wave_bridge.m).
if [[ ! -f build/wave_src.h || src/wave.metal -nt build/wave_src.h || build.sh -nt build/wave_src.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c src/wave.metal -o build/wave.air
    xcrun -sdk macosx metallib build/wave.air -o build/wave.metallib
    python3 -c '
data = open("build/wave.metallib", "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open("build/wave_src.h", "w").write(f"static const unsigned char DIRI_WAVE_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_WAVE_METALLIB_LEN = {len(data)};\n")
'
fi

# The file drop lens has one too, loaded while a drag is over a pane (drop_lens_bridge.m).
if [[ ! -f build/drop_lens_src.h || src/drop_lens.metal -nt build/drop_lens_src.h || build.sh -nt build/drop_lens_src.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c src/drop_lens.metal -o build/drop_lens.air
    xcrun -sdk macosx metallib build/drop_lens.air -o build/drop_lens.metallib
    python3 -c '
data = open("build/drop_lens.metallib", "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open("build/drop_lens_src.h", "w").write(f"static const unsigned char DIRI_LENS_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_LENS_METALLIB_LEN = {len(data)};\n")
'
fi

# The screensaver's moments, loaded while it is on (ribbon_fx_bridge.m).
if [[ ! -f build/ribbon_fx_src.h || src/ribbon_fx.metal -nt build/ribbon_fx_src.h || build.sh -nt build/ribbon_fx_src.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c src/ribbon_fx.metal -o build/ribbon_fx.air
    xcrun -sdk macosx metallib build/ribbon_fx.air -o build/ribbon_fx.metallib
    python3 -c '
data = open("build/ribbon_fx.metallib", "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open("build/ribbon_fx_src.h", "w").write(f"static const unsigned char DIRI_RIBBON_FX_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_RIBBON_FX_METALLIB_LEN = {len(data)};\n")
'
fi

# Progressive bottom blur behind the floating chat composer (composer_blur_bridge.m).
if [[ ! -f build/composer_blur_src.h || src/composer_blur.metal -nt build/composer_blur_src.h || build.sh -nt build/composer_blur_src.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c src/composer_blur.metal -o build/composer_blur.air
    xcrun -sdk macosx metallib build/composer_blur.air -o build/composer_blur.metallib
    python3 -c '
data = open("build/composer_blur.metallib", "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open("build/composer_blur_src.h", "w").write(f"static const unsigned char DIRI_CBLUR_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_CBLUR_METALLIB_LEN = {len(data)};\n")
'
fi

# Single-pass Metal Liquid Glass shader (glass_bridge.m).
if [[ ! -f build/liquid_glass_src.h || src/liquid_glass.metal -nt build/liquid_glass_src.h || build.sh -nt build/liquid_glass_src.h ]]; then
    xcrun -sdk macosx metal -O2 -std=metal3.0 -mmacosx-version-min=14.0 -c src/liquid_glass.metal -o build/liquid_glass.air
    xcrun -sdk macosx metallib build/liquid_glass.air -o build/liquid_glass.metallib
    python3 -c '
data = open("build/liquid_glass.metallib", "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open("build/liquid_glass_src.h", "w").write(f"static const unsigned char DIRI_LGLASS_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_LGLASS_METALLIB_LEN = {len(data)};\n")
'
fi

# Optional Clang PGO for the Objective-C/C platform layer (`DIRI_PGO=1 ./build.sh --release`):
# set `DIRI_PGO_PROFILE` to an existing `.profdata` file to skip the training build.
pgo_cflags=()
pgo_lflags=""
if [[ "${DIRI_PGO:-0}" == "1" ]]; then
    pgo_prof="${DIRI_PGO_PROFILE:-build/pgo/diri.profdata}"
    if [[ -f "${pgo_prof}" ]]; then
        pgo_cflags=(-fprofile-instr-use="${pgo_prof}" -Wno-profile-instr-out-of-date -Wno-profile-instr-unprofiled)
    else
        pgo_cflags=(-fprofile-instr-generate)
        pgo_lflags=" -fprofile-instr-generate"
    fi
fi

# What runs plugins (plugin_host.odin): the vendored engine is slow enough to build on its own.
if ! has_archs build/plugin_js.a || [[ build.sh -nt build/plugin_js.a || -n "$(find src/plugin_qjs.c src/plugin_sandbox.c src/plugin_watch.c src/vendor/quickjs -newer build/plugin_js.a 2>/dev/null | head -1)" ]]; then
    mkdir -p build/plugin_js
    pjs_cc() { clang "${arch_flags[@]}" -std=gnu11 -O2 -g -mmacosx-version-min=14.0 -Isrc/vendor/quickjs "$@"; }
    pjs_objs=()
    for f in src/vendor/quickjs/*.c; do
        o="build/plugin_js/qjs_$(basename "${f%.c}").o"; pjs_objs+=("$o")
        also pjs_cc -w -c "$f" -o "$o"
    done
    for f in plugin_qjs plugin_sandbox plugin_watch; do
        pjs_objs+=("build/plugin_js/$f.o")
        also pjs_cc -Wall -Wextra -c "src/$f.c" -o "build/plugin_js/$f.o"
    done
    finish
    rm -f build/plugin_js.a
    libtool -static -o build/plugin_js.a "${pjs_objs[@]}"
fi

if [[ "${DIRI_PGO:-0}" == "1" ]] || ! has_archs build/platform_macos.a || [[ build/plugin_js.a -nt build/platform_macos.a || ! -f build/platform_macos.a || src/wave_bridge.m -nt build/platform_macos.a || src/wave_bridge.h -nt build/platform_macos.a || src/drop_lens_bridge.m -nt build/platform_macos.a || src/drop_lens_bridge.h -nt build/platform_macos.a || build/drop_lens_src.h -nt build/platform_macos.a || src/ribbon_fx_bridge.m -nt build/platform_macos.a || src/ribbon_fx_bridge.h -nt build/platform_macos.a || build/ribbon_fx_src.h -nt build/platform_macos.a || src/composer_blur_bridge.m -nt build/platform_macos.a || src/composer_blur_bridge.h -nt build/platform_macos.a || build/composer_blur_src.h -nt build/platform_macos.a || src/glass_bridge.m -nt build/platform_macos.a || src/glass_bridge.h -nt build/platform_macos.a || build/liquid_glass_src.h -nt build/platform_macos.a || build/wave_src.h -nt build/platform_macos.a || src/platform_macos.m -nt build/platform_macos.a || src/big_quads.inc.m -nt build/platform_macos.a || src/over_pages.inc.m -nt build/platform_macos.a || src/film_layers.inc.m -nt build/platform_macos.a || src/video_bridge.m -nt build/platform_macos.a || src/sparkle_bridge.m -nt build/platform_macos.a || src/sparkle_bridge.h -nt build/platform_macos.a || src/sparkle_bridge_test.m -nt build/platform_macos.a || src/browser_bridge.m -nt build/platform_macos.a || src/voice_bridge.m -nt build/platform_macos.a || src/events_bridge.m -nt build/platform_macos.a || src/welcome_bridge.m -nt build/platform_macos.a || src/integration_bridge.m -nt build/platform_macos.a || src/daemon_posix.c -nt build/platform_macos.a || src/phone_posix.c -nt build/platform_macos.a || src/phone_bridge.m -nt build/platform_macos.a || src/phone_pane_bridge.m -nt build/platform_macos.a || src/window_ax_bridge.m -nt build/platform_macos.a || src/crash_capture.m -nt build/platform_macos.a || build/shader_src.h -nt build/platform_macos.a || src/platform.h -nt build/platform_macos.a || src/icons.inc.h -nt build/platform_macos.a || src/native_shared.inc.h -nt build/platform_macos.a || src/webhook_server.inc.h -nt build/platform_macos.a ]]; then
    compile() { clang "${arch_flags[@]}" ${pgo_cflags[@]+"${pgo_cflags[@]}"} -O2 -g -mmacosx-version-min=14.0 "$@" -Wall -Wextra; }
    for f in platform_macos video_bridge sparkle_bridge sparkle_bridge_test browser_bridge voice_bridge events_bridge welcome_bridge integration_bridge phone_bridge phone_pane_bridge window_ax_bridge crash_capture wave_bridge drop_lens_bridge ribbon_fx_bridge composer_blur_bridge glass_bridge; do # only tests link sparkle_bridge_test
        also compile -fobjc-arc -c "src/${f}.m" -o "build/${f}.o"
    done
    for f in daemon_posix phone_posix; do also compile -c "src/${f}.c" -o "build/${f}.o"; done
    finish
    rm -f src/platform_macos.a build/platform_macos.a
    libtool -static -o src/platform_macos.a build/platform_macos.o build/video_bridge.o build/sparkle_bridge.o build/sparkle_bridge_test.o build/browser_bridge.o build/voice_bridge.o build/events_bridge.o build/welcome_bridge.o build/wave_bridge.o build/drop_lens_bridge.o build/ribbon_fx_bridge.o build/composer_blur_bridge.o build/glass_bridge.o build/integration_bridge.o build/daemon_posix.o build/phone_posix.o build/phone_bridge.o build/phone_pane_bridge.o build/window_ax_bridge.o build/crash_capture.o build/plugin_js.a
    cp src/platform_macos.a build/platform_macos.a
fi
if [[ "${DIRI_PLATFORM_ONLY:-0}" == "1" ]]; then exit 0; fi

# The tests, in groups side by side (scripts/platform/run_tests.py). One thread in each:
# tests share the app's globals, and the groups already fill the machine.
if [[ "${1:-}" == "--test" ]]; then
    also host/build.sh # the remote tests start it
    odin build src -build-mode:test -o:minimal -minimum-os-version:14.0 -out:build/diri-tests \
        -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_THREADS=1 "-define:DIRI_BUILD_TAG=g$(git rev-parse --short HEAD 2>/dev/null || echo local)" \
        -extra-linker-flags:"-framework Cocoa -framework CoreAudio -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO -lsqlite3"
    finish
    exec python3 scripts/platform/run_tests.py build/diri-tests macos
fi

opt_flag="-o:minimal"
debug_flag=""
build_app=0
release_build=0
release_define="-define:DIRI_RELEASE=false" # analytics.odin: only release builds send usage counts
for arg in "$@"; do
    case "${arg}" in
        --release)
            opt_flag="-o:speed"
            build_app=1
            release_build=1
            release_define="-define:DIRI_RELEASE=true"
            debug_flag="-debug" # line tables for crash reports; scripts/dsym.sh takes them out again
            ;;
        --app)
            opt_flag="-o:speed"
            build_app=1
            ;;
    esac
done

# Names the build in `--handoff-caps` / `--daemon-status` (daemon_handoff.odin).
# "g" prefix: an all-digit or NNNeN sha (7852280e1) would otherwise parse as a number in -define.
build_tag="${DIRI_BUILD_TAG:-g$(git rev-parse --short HEAD 2>/dev/null || echo local)}"

# Remote host helper (host/build.sh): rebuilt when its sources change; bundled into the app.
if [[ ! -f build/host/manifest.tsv ]] || [[ -n "$(find host rproto move sysport/posix src/plat \( -name '*.odin' -o -name build.sh -o -name '*_win32.c' -o -name 'windows_*.c' \) -newer build/host/manifest.tsv 2>/dev/null)" ]]; then
    also host/build.sh
fi

# Native Odin Computer Use engine (cua/build.sh): rebuilt when its sources change; bundled into the app.
if ! has_archs build/cua/diri-cua || [[ -n "$(find cua/src cua/shims -type f -newer build/cua/diri-cua 2>/dev/null)" ]]; then
    if [[ "${build_app}" -eq 1 ]]; then
        also cua/build.sh --release
    else
        also cua/build.sh
    fi
fi

# Local WhatsApp companion-device MCP helper (whatsapp/build.sh): rebuilt when its Go sources change.
if command -v go >/dev/null 2>&1; then
    if [[ ! -f build/whatsapp/diri-whatsapp ]] || ! has_archs build/whatsapp/diri-whatsapp || [[ -n "$(find whatsapp -maxdepth 1 \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' -o -name 'build.sh' \) -newer build/whatsapp/diri-whatsapp 2>/dev/null)" ]]; then
        also whatsapp/build.sh
    fi
    if [[ ! -f build/imessage/diri-imessage ]] || ! has_archs build/imessage/diri-imessage || [[ -n "$(find imessage -maxdepth 1 \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' -o -name 'build.sh' \) -newer build/imessage/diri-imessage 2>/dev/null)" ]]; then
        also imessage/build.sh
    fi
fi

# Local Telegram MTProto MCP helper (telegram/build.sh): rebuilt when its Go sources change.
if command -v go >/dev/null 2>&1; then
    if [[ ! -f build/telegram/diri-telegram ]] || ! has_archs build/telegram/diri-telegram || [[ -n "$(find telegram -maxdepth 1 \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' -o -name 'build.sh' \) -newer build/telegram/diri-telegram 2>/dev/null)" ]]; then
        also telegram/build.sh
    fi
fi

# Local Obsidian vault MCP helper (obsidian/build.sh): pure Go stdlib, rebuilt when its Go sources change.
if command -v go >/dev/null 2>&1; then
    if [[ ! -f build/obsidian/diri-obsidian ]] || ! has_archs build/obsidian/diri-obsidian || [[ -n "$(find obsidian -maxdepth 1 \( -name '*.go' -o -name 'go.mod' -o -name 'build.sh' \) -newer build/obsidian/diri-obsidian 2>/dev/null)" ]]; then
        also obsidian/build.sh
    fi
fi

# One executable per kind of Mac, its symbols taken out, then joined.
slices=()
slice_for() { # arch
    local a="$1" slice="build/bin/$1/diri-odin"
    mkdir -p "build/bin/${a}"
    odin build src "${opt_flag}" ${debug_flag:+"${debug_flag}"} "${release_define}" "-define:DIRI_BUILD_TAG=${build_tag}" "-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144" \
        "-target:$(odin_arch "${a}")" \
        -minimum-os-version:14.0 \
        -out:"${slice}" \
        -extra-linker-flags:"-framework Cocoa -framework CoreAudio -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO -lsqlite3${pgo_lflags}"
    # Crash symbols, kept by UUID and stripped from what ships.
    if [[ "${release_build}" -eq 1 ]]; then scripts/dsym.sh "${slice}"; fi
}
for a in ${archs}; do also slice_for "${a}"; slices+=("build/bin/${a}/diri-odin"); done
finish
rm -f build/diri-odin
if [[ "${#slices[@]}" -eq 1 ]]; then cp "${slices[0]}" build/diri-odin; else lipo -create "${slices[@]}" -output build/diri-odin; fi

# Two-pass Clang PGO: if we just built an instrumented binary, train on headless bg_perf.py
# (zero focus) and re-exec build.sh with the merged profdata.
if [[ "${DIRI_PGO:-0}" == "1" && -n "${pgo_lflags}" ]]; then
    pgo_dir="build/pgo"
    rm -rf "${pgo_dir}"
    mkdir -p "${pgo_dir}"
    echo "==> PGO training pass (zero-focus headless workloads)"
    LLVM_PROFILE_FILE="${pgo_dir}/diri-%p.profraw" python3 scripts/bench/bg_perf.py \
        --bin build/diri-odin --work "${pgo_dir}/work" --cases startup,long_msgs,giant_reply,typing >/dev/null
    xcrun llvm-profdata merge -output="${pgo_dir}/diri.profdata" "${pgo_dir}"/*.profraw
    rm -rf "${pgo_dir}/work" "${pgo_dir}"/*.profraw
    echo "==> PGO optimized rebuild using ${pgo_dir}/diri.profdata"
    exec env DIRI_PGO=1 DIRI_PGO_PROFILE="${pgo_dir}/diri.profdata" ./build.sh "$@"
fi

if [[ "${build_app}" -eq 1 ]]; then
    app_dir="build/Diri Odin.app"
    mkdir -p "${app_dir}/Contents/MacOS" "${app_dir}/Contents/Resources" "${app_dir}/Contents/Frameworks"
    cp build/diri-odin "${app_dir}/Contents/MacOS/diri-odin"
    rm -rf "${app_dir}/Contents/Resources/host"
    cp -R build/host "${app_dir}/Contents/Resources/host"
    rm -rf "${app_dir}/Contents/Resources/cua"
    cp -R build/cua "${app_dir}/Contents/Resources/cua"
    rm -rf "${app_dir}/Contents/Resources/whatsapp"
    if [[ -d "build/whatsapp" ]]; then
        cp -R build/whatsapp "${app_dir}/Contents/Resources/whatsapp"
    fi
    rm -rf "${app_dir}/Contents/Resources/imessage"
    if [[ -d "build/imessage" ]]; then
        cp -R build/imessage "${app_dir}/Contents/Resources/imessage"
    fi
    rm -rf "${app_dir}/Contents/Resources/telegram"
    if [[ -d "build/telegram" ]]; then
        cp -R build/telegram "${app_dir}/Contents/Resources/telegram"
    fi
    rm -rf "${app_dir}/Contents/Resources/obsidian"
    if [[ -d "build/obsidian" ]]; then
        cp -R build/obsidian "${app_dir}/Contents/Resources/obsidian"
    fi
    # The way back, in the build that takes Diri 1.0's place (docs/cutover.md, "Going back").
    rm -f "${app_dir}/Contents/Resources/go-back-to-diri-1.sh"
    if [[ "${DIRI_BUNDLE_ID:-}" == "com.dirijor.diri" ]]; then
        cp scripts/go-back-to-diri-1.sh "${app_dir}/Contents/Resources/"
    fi
    chmod +x "${app_dir}/Contents/MacOS/diri-odin" "${app_dir}/Contents/Resources/cua/diri-cua"
    # The notices third-party licences ask to travel with every copy.
    rm -rf "${app_dir}/Contents/Resources/licenses"
    mkdir -p "${app_dir}/Contents/Resources/licenses"
    cp ../NOTICE ../docs/third-party/*.txt "${app_dir}/Contents/Resources/licenses/"
    # Sparkle (the updater): release builds fetch the pinned, checksummed copy when it's missing.
    if [[ "${release_build}" -eq 1 ]]; then
        scripts/fetch_sparkle.sh
    fi
    rm -rf "${app_dir}/Contents/Frameworks/Sparkle.framework"
    if [[ -d "build/sparkle/Sparkle.framework" ]]; then
        ditto "build/sparkle/Sparkle.framework" "${app_dir}/Contents/Frameworks/Sparkle.framework"
    fi
    # The app icon is in assets/ (scripts/build-icons.sh compiles diri.icon).
    # Assets.car is the Icon Composer catalog macOS 26+ draws, named by CFBundleIconName; without it
    # the system re-skins the .icns into a generic glass tile. AppIcon.icns stays the fallback for
    # macOS 14/15. Release builds get the ribbon d; --app (dev) builds get the same d in blue.
    if [[ "${release_define}" == *true ]]; then
        icon_name="diri"; icon_car="assets/Assets.car"; icon_icns="assets/icon.icns"
    else
        icon_name="diri-dev"; icon_car="assets/dev-Assets.car"; icon_icns="assets/dev-icon.icns"
    fi
    cp "${icon_car}" "${app_dir}/Contents/Resources/Assets.car"
    cp "${icon_icns}" "${app_dir}/Contents/Resources/AppIcon.icns"
    # Dev builds say so in Settings > About instead of posing as the release version.
    dev_label="dev $(git rev-parse --short HEAD 2>/dev/null || echo local)"
    # Release builds pass DIRI_BUILD_NUMBER (a monotonically increasing integer) for CFBundleVersion.
    build_number="${DIRI_BUILD_NUMBER:-200}"
    if [[ ! "${build_number}" =~ ^[0-9]+$ ]]; then
        echo "DIRI_BUILD_NUMBER must be an integer, got '${build_number}'" >&2
        exit 1
    fi
    # The version people see, and the one 1.0's updater matches against its feed row.
    app_version="${DIRI_VERSION:-2.0.0}"
    if [[ ! "${app_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "DIRI_VERSION must be X.Y.Z, got '${app_version}'" >&2
        exit 1
    fi
    # Automatic updates only for packaged releases (DIRI_UPDATES=1, scripts/package_beta.sh): a local
    # install (scripts/install.sh) has no feed, so Sparkle never replaces a build made from a branch.
    # The feed is Odin's own (tags odin-v*), never Diri 1.0's. DIRI_UPDATE_FEED_URL overrides it.
    update_keys=""
    if [[ "${DIRI_UPDATES:-}" == "1" ]]; then
        feed_url="${DIRI_UPDATE_FEED_URL:-https://github.com/cristicretu/diri/releases/download/odin-latest/odin-appcast.xml}"
        ed_key="$(tr -d '[:space:]' < scripts/sparkle_ed_public_key.txt)"
        update_keys="    <key>SUFeedURL</key>
    <string>${feed_url}</string>
    <key>SUPublicEDKey</key>
    <string>${ed_key}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUAutomaticallyUpdate</key>
    <true/>
    <key>SUAllowsAutomaticUpdates</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>21600</integer>
"
    fi
    # The two update settings: DIRI_BUNDLE_ID and DIRI_UPDATE_FEED_URL (above). Tests use another id
    # so they never share the app's prefs; the build that replaces Diri 1.0 sets com.dirijor.diri.
    bundle_id="${DIRI_BUNDLE_ID:-com.diri.odin}"
    # The build that replaces Diri 1.0 (docs/cutover.md) also takes its name, so the Dock, Finder,
    # notifications and System Settings keep saying "diri". The bundle is still build/Diri Odin.app;
    # 1.0's updater installs it at the path 1.0 already has, whatever the zipped bundle is called.
    app_name="Diri Odin"
    # It also takes over the links and scripts 1.0 opens (open_handler.odin). Only that build
    # declares them: two apps on one Mac must not both offer to handle ssh links.
    open_types=""
    if [[ "${bundle_id}" == "com.dirijor.diri" ]]; then
        app_name="diri"
        open_types='    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Terminal shell script</string>
            <key>CFBundleTypeRole</key>
            <string>Shell</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.apple.terminal.shell-script</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Shell script</string>
            <key>CFBundleTypeRole</key>
            <string>Shell</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.shell-script</string>
            </array>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>Remote login</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>ssh</string>
                <string>telnet</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>Manual page</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>x-man-page</string>
            </array>
        </dict>
    </array>
'
    fi
    cat > "${app_dir}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${app_name}</string>
    <key>CFBundleExecutable</key>
    <string>diri-odin</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>${icon_name}</string>
    <key>CFBundleIdentifier</key>
    <string>${bundle_id}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${app_name}</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
        <string>es</string>
    </array>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${app_version}</string>
    <key>CFBundleVersion</key>
    <string>${build_number}</string>
    <key>DiriBuildLabel</key>
    <string>${dev_label}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
${open_types}${update_keys}    <key>NSAudioCaptureUsageDescription</key>
    <string>${app_name} mutes individual apps like Device Hub without muting your Mac.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>${app_name} uses the microphone to dictate prompts.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>${app_name} uses Speech Recognition to turn your voice into text.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>${app_name} reads files on your Desktop when you open a project or run an agent there.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>${app_name} reads files in your Documents folder when you open a project or run an agent there.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>${app_name} reads files in your Downloads folder when you open a project or an agent checks a downloaded file.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>${app_name} connects to devices and local servers on your network when you open them in a browser pane or over SSH.</string>
    <key>NSUserNotificationAlertStyle</key>
    <string>alert</string>
    <key>NSUserNotificationUsageDescription</key>
    <string>${app_name} uses notifications to tell you when an agent needs input or finishes work.</string>
</dict>
</plist>
PLIST
    if command -v codesign >/dev/null 2>&1; then
        # macOS keys privacy grants (Documents, Desktop, microphone…) to the signature. An ad-hoc
        # signature changes on every build, so each install asked again. Sign with a stable
        # identity when one is available: DIRI_SIGN_IDENTITY, else the first Developer ID
        # Application certificate in the keychain, else ad hoc.
        sign_id="${DIRI_SIGN_IDENTITY:-}"
        if [[ -z "${sign_id}" ]]; then
            ids=$(security find-identity -v -p codesigning 2>/dev/null || true)
            sign_id=$(printf '%s\n' "${ids}" | awk -F'"' '/Developer ID Application/ && !found {print $2; found=1}' || true)
        fi
        if [[ -n "${sign_id}" ]] && codesign --force --deep --timestamp=none --sign "${sign_id}" "${app_dir}" >/dev/null 2>&1; then
            :
        else
            codesign --force --deep --sign - "${app_dir}" >/dev/null 2>&1 || true
        fi
    fi
fi

t1=$(python3 -c 'import time; print(time.time())')
elapsed=$(python3 -c "print(f'{$t1 - $t0:.2f}s')")
size=$(du -h build/diri-odin | awk '{print $1}')
if [[ "${build_app}" -eq 1 ]]; then
    echo "==> Built build/diri-odin + build/Diri Odin.app (${size}, ${opt_flag}) in ${elapsed}"
else
    echo "==> Built build/diri-odin (${size}, ${opt_flag}) in ${elapsed}"
fi
