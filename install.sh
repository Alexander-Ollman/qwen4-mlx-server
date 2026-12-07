#!/usr/bin/env bash
# QwenKV installer — builds and installs the oMLX KV-pressure menu bar app.
#
# Prerequisites:
#   - macOS with Xcode Command Line Tools (swiftc)
#   - An oMLX server serving a model on http://127.0.0.1:8084 (loopback),
#     with its data dir at ~/.local/share/qwen4-omlx (settings.json inside)
#
# Environment overrides:
#   OMLX_BASE  oMLX base/data directory      (default: ~/.local/share/qwen4-omlx)
#   OMLX_URL   server URL                    (default: http://127.0.0.1:8084)
#
# Usage: ./install.sh
set -euo pipefail

OMLX_BASE="${OMLX_BASE:-$HOME/.local/share/qwen4-omlx}"
OMLX_URL="${OMLX_URL:-http://127.0.0.1:8084}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$HOME/Applications/QwenKV.app"
CONFIG_DIR="$HOME/Library/Application Support/QwenKV"

log() { printf '\033[32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Checks -----------------------------------------------------------------

command -v swiftc >/dev/null 2>&1 || die "swiftc not found. Install Xcode Command Line Tools: xcode-select --install"
[ -d "$OMLX_BASE" ] || die "oMLX base directory not found: $OMLX_BASE (set OMLX_BASE to override)"
[ -f "$OMLX_BASE/settings.json" ] || die "settings.json not found under $OMLX_BASE — is oMLX set up?"
[ -x "$OMLX_BASE/runtime/bin/python" ] || die "omlx runtime python not found under $OMLX_BASE/runtime/bin"

if curl -sf --max-time 3 "$OMLX_URL/health" >/dev/null 2>&1; then
    log "oMLX server is up at $OMLX_URL"
else
    log "WARNING: no oMLX server answering at $OMLX_URL yet — the widget will show 'Q4 off' until it is."
fi

# --- Build ------------------------------------------------------------------

log "Compiling QwenKV menu bar app…"
mkdir -p "$APP/Contents/MacOS"
cp "$HERE/widget/Info.plist" "$APP/Contents/Info.plist"
swiftc -O "$HERE/widget/main.swift" -o "$APP/Contents/MacOS/QwenKV"

# Ad-hoc sign so SMAppService (Launch at Login) behaves reliably
codesign --force --sign - "$APP" >/dev/null 2>&1 || log "note: ad-hoc codesign skipped"

# --- Config -----------------------------------------------------------------

log "Writing config to $CONFIG_DIR/config.json"
mkdir -p "$CONFIG_DIR"
cat > "$CONFIG_DIR/config.json" <<EOF
{
  "base_path": "$OMLX_BASE",
  "server_url": "$OMLX_URL",
  "context_per_session": 32768
}
EOF

# --- Launch -----------------------------------------------------------------

log "Restarting QwenKV…"
pkill -x QwenKV 2>/dev/null || true
sleep 1
open "$APP"

log "Done. Look for 'Q4 ▰▰▰▱▱▱▱▱ …' in your menu bar."
log "Launch at Login is OFF by default — enable it from the app menu."