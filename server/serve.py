from pathlib import Path
import json
import os
import socket
import time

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

if __name__ == '__main__':
    deadline = time.monotonic() + 6 * 3600
    print('Waiting for the pinned model snapshot and the oMLX runtime.', flush=True)
    while not (OMLX.is_file() and all_model_files_ready()):
        if time.monotonic() >= deadline:
            raise SystemExit('Model or runtime did not finish downloading.')
        time.sleep(5)

    index = json.loads((MODEL / 'model.safetensors.index.json').read_text())
    if not all((MODEL / shard).is_file() for shard in set(index['weight_map'].values())):
        raise SystemExit('A shard referenced in the model index is missing.')
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 8084))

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
        '--model-dir', str(ROOT / 'models'), '--host', '127.0.0.1', '--port', '8084',
        '--headless', '--paged-ssd-cache-max-size', '8GB'])
