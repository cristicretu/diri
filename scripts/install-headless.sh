#!/usr/bin/env bash
# User-scoped headless installer for Diri Odin on Linux (no sudo, no root config).
#
# Installs `diri-odin` (and a `diri` symlink) into ${DIRI_INSTALL_DIR:-$HOME/.local/bin},
# creates owner-only state in ~/.diri-odin (0700), and starts the user daemon via
# `systemd --user` when available (or `diri daemon start` otherwise).
#
# Usage:
#   scripts/install-headless.sh [options]
#
# Options:
#   --binary <path>   Install an existing diri-odin binary instead of building or downloading
#   --build           Build from the local checkout with diri-odin/build_linux.sh --release
#   --dir <path>      Install directory (default: $HOME/.local/bin)
#   --bind <ip>       HTTP bind address passed to the headless service (127.0.0.1 or Tailscale IP)
#   --port <port>     HTTP bind port passed to the headless service
#   --sock <path>     Custom Unix socket path
#   --state <path>    Custom state file path
#   --no-service      Start the daemon directly without installing a systemd user unit
#   --no-start        Install the binary only without starting the daemon
#   -h, --help        Show this help

set -euo pipefail

usage() {
    sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
}

install_dir="${DIRI_INSTALL_DIR:-${HOME}/.local/bin}"
binary_src="${DIRI_BINARY:-}"
do_build=0
no_service=0
no_start=0
bind_addr=""
bind_port=""
sock_path=""
state_path=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary)
            binary_src="${2:?missing value for --binary}"
            shift 2
            ;;
        --binary=*)
            binary_src="${1#--binary=}"
            shift
            ;;
        --build)
            do_build=1
            shift
            ;;
        --dir)
            install_dir="${2:?missing value for --dir}"
            shift 2
            ;;
        --dir=*)
            install_dir="${1#--dir=}"
            shift
            ;;
        --bind)
            bind_addr="${2:?missing value for --bind}"
            shift 2
            ;;
        --bind=*)
            bind_addr="${1#--bind=}"
            shift
            ;;
        --port)
            bind_port="${2:?missing value for --port}"
            shift 2
            ;;
        --port=*)
            bind_port="${1#--port=}"
            shift
            ;;
        --sock)
            sock_path="${2:?missing value for --sock}"
            shift 2
            ;;
        --sock=*)
            sock_path="${1#--sock=}"
            shift
            ;;
        --state)
            state_path="${2:?missing value for --state}"
            shift 2
            ;;
        --state=*)
            state_path="${1#--state=}"
            shift
            ;;
        --no-service)
            no_service=1
            shift
            ;;
        --no-start)
            no_start=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"

if [[ -z "${binary_src}" ]]; then
    if [[ "${do_build}" == 1 ]]; then
        if [[ ! -x "${repo_root}/diri-odin/build_linux.sh" ]]; then
            echo "error: --build requires a local diri checkout" >&2
            exit 1
        fi
        "${repo_root}/diri-odin/build_linux.sh" --release
        binary_src="${repo_root}/diri-odin/build/linux/diri-odin"
    elif [[ -x "${repo_root}/diri-odin/build/linux/diri-odin" ]]; then
        binary_src="${repo_root}/diri-odin/build/linux/diri-odin"
    fi
fi

tmp_dir=""
cleanup() {
    if [[ -n "${tmp_dir}" && -d "${tmp_dir}" ]]; then
        rm -rf "${tmp_dir}"
    fi
}
trap cleanup EXIT

download_release_binary() {
    if [[ "$(uname -s)" != "Linux" ]]; then
        echo "error: automatic download is for Linux; pass --binary <path> on $(uname -s)" >&2
        exit 1
    fi
    local arch
    case "$(uname -m)" in
        x86_64)  arch="x86_64" ;;
        aarch64|arm64) arch="aarch64" ;;
        *)
            echo "error: unsupported architecture: $(uname -m)" >&2
            exit 1
            ;;
    esac
    for tool in curl python3; do
        if ! command -v "${tool}" >/dev/null 2>&1; then
            echo "error: ${tool} is required to download a release binary" >&2
            exit 1
        fi
    done

    tmp_dir="$(mktemp -d)"
    local release_url="${DIRI_RELEASE_URL:-}"
    if [[ -z "${release_url}" ]]; then
        local api_url="https://api.github.com/repos/${DIRI_REPO:-cristicretu/diri}/releases/latest"
        if [[ -n "${DIRI_VERSION:-}" ]]; then
            api_url="https://api.github.com/repos/${DIRI_REPO:-cristicretu/diri}/releases/tags/v${DIRI_VERSION#v}"
        fi
        release_url="$(curl -fsSL "${api_url}" | python3 -c '
import json, sys
arch = sys.argv[1]
data = json.load(sys.stdin)
for asset in data.get("assets", []):
    name = asset.get("name", "")
    if name.endswith(f"_{arch}.AppImage") or name == f"diri-odin-linux-{arch}":
        print(asset.get("browser_download_url", ""))
        sys.exit(0)
' "${arch}")"
    fi
    if [[ -z "${release_url}" ]]; then
        echo "error: no Linux ${arch} release asset found; build from source with --build or pass --binary <path>" >&2
        exit 1
    fi

    local dl="${tmp_dir}/diri-download"
    echo "Downloading ${release_url}..."
    curl -fsSL "${release_url}" -o "${dl}"
    chmod 0755 "${dl}"
    binary_src="${dl}"
}

if [[ -z "${binary_src}" ]]; then
    download_release_binary
fi

if [[ ! -f "${binary_src}" ]]; then
    echo "error: binary not found: ${binary_src}" >&2
    exit 1
fi

mkdir -p "${install_dir}"
mkdir -p "${HOME}/.diri-odin"
chmod 0700 "${HOME}/.diri-odin"

dest_bin="${install_dir}/diri-odin"
stage_bin="${dest_bin}.tmp.$$"
cp "${binary_src}" "${stage_bin}"
chmod 0755 "${stage_bin}"
mv -f "${stage_bin}" "${dest_bin}"

if [[ ! -e "${install_dir}/diri" || -L "${install_dir}/diri" ]]; then
    ln -sf "diri-odin" "${install_dir}/diri"
fi

echo "Installed ${dest_bin}"

if [[ "${no_start}" == 1 ]]; then
    exit 0
fi

daemon_args=()
[[ -n "${bind_addr}" ]] && daemon_args+=(--bind "${bind_addr}")
[[ -n "${bind_port}" ]] && daemon_args+=(--port "${bind_port}")
[[ -n "${sock_path}" ]] && daemon_args+=(--sock "${sock_path}")
[[ -n "${state_path}" ]] && daemon_args+=(--state "${state_path}")

if [[ "${no_service}" == 0 ]] && [[ "$(uname -s)" == "Linux" ]] && command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
    "${dest_bin}" daemon install-service "${daemon_args[@]+"${daemon_args[@]}"}"
elif [[ "${no_service}" == 0 ]] && [[ "$(uname -s)" == "Darwin" ]] && command -v launchctl >/dev/null 2>&1; then
    "${dest_bin}" daemon install-service "${daemon_args[@]+"${daemon_args[@]}"}"
else
    "${dest_bin}" daemon start "${daemon_args[@]+"${daemon_args[@]}"}"
fi

case ":${PATH}:" in
    *":${install_dir}:"*) ;;
    *)
        echo "Add ${install_dir} to your PATH to run \`diri\` directly."
        ;;
esac
