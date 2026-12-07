from pathlib import Path
import argparse
import fcntl
import json
import os
import signal
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent
MODEL = ROOT / 'models' / 'Qwen4-35B-A3B-oQ4e-mtp'
OMLX = ROOT / 'runtime' / 'bin' / 'omlx'
SHARD_SIZES = (5000135784, 5000135846, 5014005763, 5101663561,
               5133842457, 5133842480, 4831851600)
METADATA = ('config.json', 'tokenizer_config.json', 'tokenization_qwen4.py',
            'encoding_qwen4.py', 'processing_qwen4.py', 'tiktoken.model',
            'processor_config.json', 'preprocessor_config.json',
            'video_preprocessor_config.json', 'model.safetensors.index.json')

def all_model_files_ready():
    for n, size in enumerate(SHARD_SIZES, start=1):
        file = MODEL / f'model-{n:05d}-of-00007.safetensors'
        if not file.is_file() or file.stat().st_size != size:
            return False
    return all((MODEL / name).is_file() for name in METADATA)

def port_from_url(value):
    url = urlsplit(value)
    if (url.scheme != 'http' or url.hostname != '127.0.0.1'
            or url.username is not None or url.path or url.query or url.fragment
            or url.port == 0):
        raise ValueError('Use http://127.0.0.1:PORT for the bundled oMLX server.')
    return url.port or 80


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--url', default='http://127.0.0.1:8084')
    parser.add_argument('--stop', action='store_true')
    args = parser.parse_args()
    port = port_from_url(args.url)

    if not args.stop and not (OMLX.is_file() and all_model_files_ready()):
        raise SystemExit('Runtime or checkpoint is incomplete. Rerun the installer.')
    lock_path = ROOT / f'server-{port}.pid'
    with lock_path.open('r+' if args.stop else 'a+') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not args.stop:
                raise SystemExit('The managed oMLX server is already starting or running.')
            lock.seek(0)
            pid = int(lock.read().strip())
            if pid <= 1:
                raise SystemExit('The managed server PID is invalid.')
            os.kill(pid, signal.SIGTERM)
            return
        if args.stop:
            raise SystemExit('This endpoint is not running under the bundled launcher.')
        lock.seek(0)
        lock.truncate()
        lock.write(f'{os.getpid()}\n')
        lock.flush()
        os.set_inheritable(lock.fileno(), True)
        run_server(port)


def run_server(port):
    index = json.loads((MODEL / 'model.safetensors.index.json').read_text())
    if not all((MODEL / shard).is_file() for shard in set(index['weight_map'].values())):
        raise SystemExit('A shard referenced in the model index is missing.')

    os.environ['HF_HUB_OFFLINE'] = '1'
    os.environ['TOKENIZERS_PARALLELISM'] = 'false'
    os.environ['OMLX_HF_CACHE_ENABLED'] = '0'
    # Keep oMLX's SSH worker shim within this server's own data directory.
    runtime = OMLX.with_name('python')
    entry = (
        "from functools import partial; from pathlib import Path; import sys; "
        "from omlx.cluster import worker_shim; "
        "worker_shim.ensure_cluster_python_shim = partial("
        "worker_shim.ensure_cluster_python_shim, home=Path(sys.argv.pop(1))); "
        "from omlx.cli import main; sys.exit(main())"
    )
    os.execv(str(runtime), [str(runtime), '-c', entry, str(ROOT), 'serve', '--base-path', str(ROOT),
        '--model-dir', str(ROOT / 'models'), '--host', '127.0.0.1', '--port', str(port),
        '--headless', '--paged-ssd-cache-max-size', '8GB'])


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(str(error)) from error
