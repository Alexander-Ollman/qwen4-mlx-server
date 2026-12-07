# Qwen4 on Apple silicon

Serve Qwen4-35B-A3B through oMLX and watch memory usage across Pi, Orca, and other coding agents from the QwenKV menu bar app. The gauge shows the total server footprint against oMLX’s memory limits. The menu shows context and generation speed for active requests, queued prompts, and estimated headroom.

## Install

Use an Apple silicon Mac running macOS 15 or later with Xcode Command Line Tools. Run `xcode-select --install` if those tools are missing. The checkpoint takes 35.2 GB on disk. Allow additional space for the runtime, the 8 GB prefix cache and the model’s SSD offload files. Available memory determines the usable context on your Mac.

```sh
git clone https://github.com/Alexander-Ollman/qwen4-mlx-server
cd qwen4-mlx-server
./install.sh
```

After cloning, you can also double-click `Install.command` in Finder.

On a fresh Mac, the installer sets up Python 3.12 and the [oMLX 0.8.5 release wheel](https://github.com/jundot/omlx/releases/tag/v0.8.5) under `~/.local/share/qwen4-omlx`. The MLX grammar path uses oMLX’s PyTorch compatibility stub. The installer reuses `uv` if available and otherwise downloads a verified copy. It downloads the [pinned MLX checkpoint](https://huggingface.co/mlx-community/Qwen4-35B-A3B-oQ4e-mtp/tree/1818a053e7a73515b84be7661dd628c4db7e375f), checks the files against the bundled SHA-256 manifest, and configures oMLX to run the checkpoint's tokenizer code. Rerun the same command to resume an interrupted download. If you already have the pinned checkpoint, place its files in `~/.local/share/qwen4-omlx/models/Qwen4-35B-A3B-oQ4e-mtp` before running the installer so it can verify and reuse them. The server uses the model and cache settings from the [serving guide](https://alexander-ollman.github.io/qwen4-on-apple-silicon/).

When the model and memory stats are ready, the installer builds and opens QwenKV. Look for **Q4** in the menu bar. Point your coding agent at `http://127.0.0.1:8084/v1` and select `Qwen4-35B-A3B-oQ4e-mtp`.

## Existing servers and alternate ports

```sh
OMLX_BASE=/path/to/omlx/data OMLX_URL=http://127.0.0.1:8085 ./install.sh
```

Use `--widget-only` for a running headless oMLX server whose data directory contains `settings.json` and `runtime/bin/python` with `itsdangerous`. The widget authenticates to `/admin/api/stats` with a session signed locally using the oMLX settings file. It keeps the session in memory and uses loopback URLs.

Use `--server-only` to set up and start the server without installing QwenKV. Existing oMLX settings files are preserved. Logs for the bundled launcher are at `$OMLX_BASE/logs/server.log` if you have set `OMLX_BASE`, or under the default data directory. The menu bar can start and stop servers launched by the bundled launcher. The model load and unload controls use the oMLX API. Unloading a model ends that model’s active requests.

The headroom estimate uses observed footprint and context changes. Launch at Login is optional in the QwenKV menu. Disable it before running `./uninstall.sh` to remove the widget and its config. The runtime and checkpoint stay in the data directory.

To stop the bundled server from Terminal, run the following with the same base directory and port you installed with.

```sh
cd ~/.local/share/qwen4-omlx
runtime/bin/python serve.py --stop --url http://127.0.0.1:8084
```
