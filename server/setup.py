"""Provision the pinned checkpoint and verify the running oMLX API."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
from tempfile import NamedTemporaryFile
import time
from urllib.error import URLError
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener
from urllib.parse import urlsplit

MANIFEST = json.loads(Path(__file__).with_name("checkpoint.json").read_text())
MODEL = MANIFEST["repo"].split("/")[-1]


def install_file(path, content):
    if path.exists():
        return
    with NamedTemporaryFile(dir=path.parent) as output:
        output.write(content)
        output.flush()
        try:
            os.link(output.name, path)
        except FileExistsError:
            pass


def write_new_json(path, data):
    install_file(path, (json.dumps(data, indent=2) + "\n").encode())


def matches(path, entry):
    if not path.is_file() or path.stat().st_size != entry["size"]:
        return False
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest() == entry["sha256"]


def download_checkpoint(directory):
    directory.mkdir(parents=True, exist_ok=True)
    files = MANIFEST["files"]
    origin = f"https://huggingface.co/{MANIFEST['repo']}/resolve/{MANIFEST['revision']}"
    for name, entry in files.items():
        destination = directory / name
        if matches(destination, entry):
            continue
        if destination.exists() or destination.is_symlink():
            raise RuntimeError(f"{destination} differs from the pinned checkpoint. Move it aside and retry.")
        partial = destination.with_suffix(destination.suffix + ".part")
        if partial.exists() and partial.stat().st_size >= entry["size"] and not matches(partial, entry):
            partial.unlink()
        if not partial.exists() or partial.stat().st_size < entry["size"]:
            print(f"Downloading {name} ({entry['size'] / 1e6:.1f} MB)", flush=True)
            result = subprocess.run([
                "/usr/bin/curl", "--fail", "--location", "--show-error",
                "--connect-timeout", "20", "--speed-time", "60", "--speed-limit", "1024",
                "--proto", "=https", "--proto-redir", "=https",
                "--continue-at", "-", "--output", str(partial), f"{origin}/{name}?download=true",
            ])
            if result.returncode:
                raise RuntimeError(f"Download interrupted for {name}. Rerun the installer to resume.")
        if not matches(partial, entry):
            partial.unlink()
            raise RuntimeError(f"Checksum or size mismatch for {name}. Rerun the installer to download it again.")
        partial.rename(destination)


def provision(base, port):
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        probe.bind(("127.0.0.1", port))
    download_checkpoint(base / "models" / MODEL)
    (base / "logs").mkdir(exist_ok=True)
    install_file(base / "serve.py", Path(__file__).with_name("serve.py").read_bytes())

    write_new_json(base / "model_settings.json", {"version": 3, "models": {
        MODEL: {
            "trust_remote_code": True,
            "mtp_enabled": True,
            "mtp_adaptive_max_depth": 8,
            "qwen4_ple_ssd_offload": True,
            "turboquant_kv_enabled": True,
            "turboquant_kv_scheme": "turboquant",
            "turboquant_kv_bits": 8,
            "turboquant_skip_last": True,
            "max_context_window": 1048576,
            "max_tokens": 32768,
            "is_pinned": True,
            "is_default": True,
        }
    }})
    write_new_json(base / "settings.json", {
        "server": {"host": "127.0.0.1", "port": port, "cors_origins": []},
        "auth": {"secret_key": secrets.token_urlsafe(48)},
        "memory": {"memory_guard_tier": "balanced"},
        "cache": {"enabled": True, "ssd_cache_max_size": "8GB"},
    })


class NoRedirects(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def check_stats(base, url, wait, server=None):
    from itsdangerous import URLSafeTimedSerializer

    key = json.loads((base / "settings.json").read_text())["auth"]["secret_key"]
    if not isinstance(key, str) or not key:
        raise RuntimeError("oMLX settings are missing auth.secret_key.")
    token = URLSafeTimedSerializer(key).dumps({"admin": True})
    opener = build_opener(ProxyHandler({}), NoRedirects())
    deadline = time.monotonic() + wait
    while True:
        if server is not None and server.poll() is not None:
            raise RuntimeError(f"oMLX exited during startup (status {server.returncode}).")
        try:
            with opener.open(f"{url}/health", timeout=3) as response:
                health = json.load(response)
            stats_request = Request(f"{url}/admin/api/stats", headers={
                "Cookie": f"omlx_admin_session={token}",
            })
            with opener.open(stats_request, timeout=3) as response:
                memory = json.load(response)["active_models"]["memory_pressure"]
            if wait and (health.get("default_model") != MODEL or not health["engine_pool"]["loaded_count"]):
                raise RuntimeError(f"{MODEL} has not loaded.")
            if not all(isinstance(memory.get(field), (int, float)) for field in (
                "current_bytes", "soft_bytes", "hard_bytes",
            )):
                raise RuntimeError("oMLX did not report memory watermarks.")
            return
        except (URLError, OSError, ValueError, KeyError, RuntimeError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(3)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("base", type=Path)
    parser.add_argument("url")
    parser.add_argument("action", choices=("validate", "provision", "start", "check", "wait", "configure"))
    parser.add_argument("--config", type=Path)
    args = parser.parse_args()
    url = urlsplit(args.url)
    if (url.scheme != "http" or url.hostname not in {"localhost", "127.0.0.1", "::1"}
            or url.username is not None or url.path or url.query or url.fragment
            or (url.port is not None and not url.port)):
        parser.error("Use a loopback URL such as http://127.0.0.1:8084, without a trailing slash.")

    if args.action == "validate":
        return
    if args.action == "provision":
        if url.hostname != "127.0.0.1":
            parser.error("The bundled server binds to 127.0.0.1. Use that address for a fresh install.")
        provision(args.base, url.port or 80)
    elif args.action == "start":
        logs = args.base / "logs"
        logs.mkdir(exist_ok=True)
        with (logs / "server.log").open("ab") as output:
            server = subprocess.Popen(
                [sys.executable, str(args.base / "serve.py"), "--url", args.url],
                stdin=subprocess.DEVNULL, stdout=output, stderr=output, start_new_session=True,
            )
        check_stats(args.base, args.url, wait=300, server=server)
    elif args.action == "configure":
        with args.config.open("w") as output:
            json.dump({"base_path": str(args.base), "server_url": args.url,
                       "context_per_session": 32768}, output, indent=2)
            output.write("\n")
    else:
        check_stats(args.base, args.url, wait=300 if args.action == "wait" else 0)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        sys.exit(str(error))
