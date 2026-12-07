# qwen4-mlx-server

> **Set this up with your coding agent — copy-paste this line:**
>
> ```
> Clone https://github.com/Alexander-Ollman/qwen4-mlx-server, read its README, run ./install.sh to build and install the QwenKV menu bar app against my local oMLX server (respecting OMLX_BASE/OMLX_URL if mine differs from the defaults), verify the app is running and polling http://127.0.0.1:8084/health successfully, and tell me what to look for in the menu bar.
> ```

Serve **Qwen4-35B-A3B** on your Mac with [oMLX](https://github.com/jundot/omlx) (OpenAI-compatible API on `127.0.0.1:8084`), plus **QwenKV** — a tiny macOS menu bar app that shows live KV-cache / memory pressure across all your concurrent agent sessions (Pi, Codex, etc.), with one-click model load/unload and server start/stop.

```
Q4 ▰▰▰▱▱▱▱▱ 37%        ← menu bar: footprint vs soft watermark, green/amber/red
```

Clicking it shows:

- **Footprint / soft / hard watermarks** — the exact thresholds oMLX's memory
  enforcer uses (soft ⇒ KV eviction, hard ⇒ request aborts)
- **Live context: 123K tok across 2 sessions** — cumulative KV usage right now
- **Headroom: ~61 GB ≈ 1.2M tok (~37 × 32K sessions)** — calibrated by watching
  how the footprint moves as sessions generate; the learned bytes/token estimate
  persists across restarts
- **Per-session breakdown** — request id, prompt + generated tokens, tok/s
- **Unload Model / Load Model** (public API, keeps the server up)
- **Stop Server / Start Server** (SIGTERM / relaunch `serve.py` detached)
- **Launch at Login** (off by default)

## Install

Prerequisites: macOS with Xcode Command Line Tools, and an oMLX server already
serving on `127.0.0.1:8084` with its data dir at `~/.local/share/qwen4-omlx`.

```bash
git clone https://github.com/Alexander-Ollman/qwen4-mlx-server
cd qwen4-mlx-server
./install.sh
```

Overrides:

```bash
OMLX_BASE=/path/to/omlx/data OMLX_URL=http://127.0.0.1:8084 ./install.sh
```

Remove with `./uninstall.sh`.

The installer builds `widget/main.swift` (single-file Swift/AppKit, no
dependencies, no SwiftBar), ad-hoc signs it into `~/Applications/QwenKV.app`,
and writes `~/Library/Application Support/QwenKV/config.json`.

## Serving the model

`server/serve.py` is the launcher used on the dev machine: it waits for the
pinned Qwen4 snapshot and the oMLX runtime to finish downloading, then execs

```
omlx serve --base-path <data dir> --model-dir <data dir>/models \
           --host 127.0.0.1 --port 8084 --headless \
           --paged-ssd-cache-max-size 8GB
```

It is model-specific (checks shard sizes of the Qwen4-35B-A3B-oQ4e-mtp
snapshot); adapt `ROOT`, `MODEL`, and `SHARD_SIZES` for other setups, or just
run `omlx serve` yourself — the widget only needs a reachable `/health`.

## How the widget authenticates

oMLX's rich stats (`/admin/api/stats`, which include the `memory_pressure`
block) require admin auth. Rather than storing a password, the app mints its
own admin session token at runtime: oMLX admin sessions are `itsdangerous`
signed tokens keyed by `auth.secret_key` in the server's `settings.json`, which
is only readable by the local user. The app shells out to the oMLX runtime
python to sign a token, keeps it in memory (30-day validity), and re-mints on
401. Nothing secret is written to disk by the app. Everything else
(`/health`, `/api/status`, model load/unload) is public on loopback.

This design assumes a **loopback-only** oMLX server trusted to its local users.

## Notes

- Qwen4 is a hybrid-attention MoE: only every 4th layer is full attention
  (KV grows per token); the rest are linear attention (fixed state per
  session). That makes "cumulative tokens left across sessions" a good single
  gauge — footprint scales ~linearly with total context tokens.
- The headroom token estimate calibrates itself after the widget observes
  ≥30K tokens of context growth; until then it shows GB only.
- Poll interval is 5 s (`POLL_INTERVAL` in `widget/main.swift`).

## Layout

```
install.sh / uninstall.sh   build + install / remove the menu bar app
widget/main.swift           the app (AppKit NSStatusItem, single file)
widget/Info.plist           LSUIElement bundle metadata
server/serve.py             oMLX launcher for the Qwen4 snapshot
```