"""Unit tests for engine/model_paths.py — local-first model resolution.

Run from repo root:
    PYTHONPATH=. <main-checkout>/server/.venv/bin/python \\
        -m pytest scripts/test_model_paths.py -q
"""

from __future__ import annotations

import tempfile
from pathlib import Path

from engine.model_paths import local_model_dirs, model_dir_ready

PRESETS = {"int4": Path("models/MiMo-V2.5-ASR-int4")}
TOKENIZER = "MiMo-Audio-Tokenizer"


def _make_model(path: Path, *, config: bool = True, weights: bool = True) -> None:
    path.mkdir(parents=True)
    if config:
        (path / "config.json").write_text("{}")
    if weights:
        (path / "model.safetensors").write_bytes(b"x")


def test_model_dir_ready_requires_config_and_weights() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        assert not model_dir_ready(root / "missing")
        _make_model(root / "no-config", config=False)
        assert not model_dir_ready(root / "no-config")
        _make_model(root / "no-weights", weights=False)
        assert not model_dir_ready(root / "no-weights")
        _make_model(root / "ok")
        assert model_dir_ready(root / "ok")


def test_local_model_dirs_returns_paths_when_both_present() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        _make_model(root / "MiMo-V2.5-ASR-int4")
        _make_model(root / TOKENIZER)
        result = local_model_dirs("INT4", root, PRESETS, TOKENIZER)
        assert result == (root / "MiMo-V2.5-ASR-int4", root / TOKENIZER)


def test_local_model_dirs_none_when_tokenizer_missing() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        _make_model(root / "MiMo-V2.5-ASR-int4")
        assert local_model_dirs("int4", root, PRESETS, TOKENIZER) is None


def test_local_model_dirs_none_for_unknown_precision() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        _make_model(root / "MiMo-V2.5-ASR-int4")
        _make_model(root / TOKENIZER)
        assert local_model_dirs("bf16", root, PRESETS, TOKENIZER) is None
