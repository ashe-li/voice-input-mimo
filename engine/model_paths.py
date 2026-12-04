"""Local-first model resolution for the MiMo ASR engine.

`mimo_mlx.load_asr(download=True)` calls `huggingface_hub.snapshot_download`
on every cold load, which makes a network round-trip to huggingface.co even
when the weights are already on disk. When the network path is broken (e.g.
IPv6 black-holed while a default route still exists) that call hangs in
SYN_SENT and the whole engine stops answering. If both model directories are
already complete locally, load them directly and skip the network entirely.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Optional, Tuple

REQUIRED_CONFIG = "config.json"
WEIGHT_GLOB = "*.safetensors"


SHARD_INDEX = "model.safetensors.index.json"


def _shards_complete(path: Path) -> bool:
    """If a shard index exists, every shard it lists must be present."""
    index = path / SHARD_INDEX
    if not index.is_file():
        return True
    try:
        weight_map = json.loads(index.read_text()).get("weight_map", {})
    except (OSError, ValueError):
        return False
    return all((path / name).is_file() for name in set(weight_map.values()))


def model_dir_ready(path: Path) -> bool:
    """A model dir is usable when it has a config and complete weight files."""
    if not path.is_dir():
        return False
    if not (path / REQUIRED_CONFIG).is_file():
        return False
    if not any(path.glob(WEIGHT_GLOB)):
        return False
    return _shards_complete(path)


def local_model_dirs(
    precision: str,
    model_root: Path,
    presets: dict,
    audio_tokenizer_name: str,
) -> Optional[Tuple[Path, Path]]:
    """Return (asr_dir, audio_tokenizer_dir) if both exist locally, else None."""
    preset = presets.get(str(precision).lower())
    if preset is None:
        return None
    asr_dir = model_root / Path(preset).name
    tokenizer_dir = model_root / audio_tokenizer_name
    if model_dir_ready(asr_dir) and model_dir_ready(tokenizer_dir):
        return asr_dir, tokenizer_dir
    return None
