#!/usr/bin/env bash
set -euo pipefail
umask 077

OMLX_BASE="${OMLX_BASE:-$HOME/.local/share/qwen4-omlx}"
OMLX_URL="${OMLX_URL:-http://127.0.0.1:8084}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$HOME/Applications/QwenKV.app"
CONFIG_DIR="$HOME/Library/Application Support/QwenKV"
WHEEL="omlx-0.8.5-cp312-cp312-macosx_15_0_universal2.whl"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
    --help|-h)
        printf 'Usage: %s [--widget-only | --server-only]\n' "$0"
        exit 0
        ;;
    ''|--widget-only|--server-only) ;;
    *) die "Unknown option: $1" ;;
esac
[ "$#" -le 1 ] || die "Pass at most one option."
mode="${1:-}"

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] ||
    die "Run this installer in a native terminal on an Apple silicon Mac."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ] ||
    die "oMLX 0.8.5 requires macOS 15 or later."
xcrun --find swiftc >/dev/null 2>&1 ||
    die "Install Xcode Command Line Tools with xcode-select --install, then rerun this script."

fetch_release() {
    local url="$1" destination="$2" digest="$3" actual
    if [ -f "$destination" ]; then
        actual="$(shasum -a 256 "$destination")"
        [ "${actual%% *}" != "$digest" ] || return 0
    fi
    curl --fail --location --retry 3 --connect-timeout 20 --show-error \
        --proto '=https' --proto-redir '=https' -o "$destination.part" "$url"
    actual="$(shasum -a 256 "$destination.part")"
    [ "${actual%% *}" = "$digest" ] || die "SHA-256 mismatch for $url"
    mv -f "$destination.part" "$destination"
}

mkdir -p "$OMLX_BASE"
OMLX_BASE="$(cd "$OMLX_BASE" && pwd -P)"
python="$OMLX_BASE/runtime/bin/python"
setup="$HERE/server/setup.py"
ready=false

if [ -f "$OMLX_BASE/settings.json" ] && [ -x "$python" ]; then
    ready=true
elif [ "$mode" = --widget-only ]; then
    die "Widget-only install needs settings.json and runtime/bin/python in $OMLX_BASE."
fi

if [ "$ready" = false ]; then
    echo "Setting up oMLX 0.8.5 and Python 3.12…"
    downloads="$OMLX_BASE/downloads"
    mkdir -p "$downloads"
    if command -v uv >/dev/null 2>&1; then
        UV="$(command -v uv)"
    else
        fetch_release https://github.com/astral-sh/uv/releases/download/0.13.1/uv-aarch64-apple-darwin.tar.gz \
            "$downloads/uv.tar.gz" cfe454573412ff7380d15fc7dae5997ab53ffce72fce0a78e91ddbc84001acd2
        tar -xzf "$downloads/uv.tar.gz" -C "$downloads" uv-aarch64-apple-darwin/uv
        UV="$downloads/uv-aarch64-apple-darwin/uv"
    fi
    if [ ! -x "$python" ]; then
        UV_PYTHON_INSTALL_DIR="$OMLX_BASE/python" "$UV" venv --python 3.12.12 "$OMLX_BASE/runtime"
    fi
    fetch_release "https://github.com/jundot/omlx/releases/download/v0.8.5/$WHEEL" \
        "$downloads/$WHEEL" 97b89298d279ee1cad8b501cea2da539cce828d95f7faace339030a921a907cf
    "$UV" pip install --python "$python" "$downloads/$WHEEL"
    # oMLX's MLX grammar path supplies a torch compatibility stub. The wheel
    # supplies the other native-macOS dependencies declared by these packages.
    "$UV" pip install --python "$python" --no-deps xgrammar==0.2.9 apache-tvm-ffi==0.1.11
    echo "Preparing the pinned Qwen4 checkpoint (35.2 GB)…"
    "$python" "$setup" "$OMLX_BASE" "$OMLX_URL" provision
fi

"$python" "$setup" "$OMLX_BASE" "$OMLX_URL" validate
if ! stats_result="$("$python" "$setup" "$OMLX_BASE" "$OMLX_URL" check 2>&1)"; then
    if [ "$mode" = --widget-only ] || [ ! -f "$OMLX_BASE/serve.py" ]; then
        die "oMLX memory stats at $OMLX_URL are unavailable: $stats_result"
    fi
    if curl -sS --noproxy "*" --max-time 3 -o /dev/null "$OMLX_URL/health" 2>/dev/null; then
        case "$stats_result" in
            *"HTTP Error 503"*)
                "$python" "$setup" "$OMLX_BASE" "$OMLX_URL" wait ||
                    die "Qwen4 did not become ready. See $OMLX_BASE/logs/server.log."
                ;;
            *) die "A server is already responding at $OMLX_URL, but memory stats are unavailable: $stats_result" ;;
        esac
    else
        echo "Starting Qwen4 at $OMLX_URL…"
        "$python" "$setup" "$OMLX_BASE" "$OMLX_URL" start ||
            die "Qwen4 did not become ready. See $OMLX_BASE/logs/server.log."
    fi
fi

echo "OpenAI-compatible endpoint: $OMLX_URL/v1"
[ "$mode" != --server-only ] || exit 0

echo "Building QwenKV…"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/QwenKV.app"
mkdir -p "$bundle/Contents/MacOS"
cp "$HERE/widget/Info.plist" "$bundle/Contents/Info.plist"
swiftc -O -target arm64-apple-macosx15.0 "$HERE/widget/main.swift" -o "$bundle/Contents/MacOS/QwenKV"
codesign --force --sign - "$bundle"
mkdir -p "$HOME/Applications" "$CONFIG_DIR"
"$python" "$setup" "$OMLX_BASE" "$OMLX_URL" configure --config "$stage/config.json"
pkill -x QwenKV 2>/dev/null || true
ditto "$bundle" "$APP"
codesign --verify --strict "$APP"
mv -f "$stage/config.json" "$CONFIG_DIR/config.json"
open "$APP"
echo "QwenKV is ready. Look for Q4 in the menu bar."
