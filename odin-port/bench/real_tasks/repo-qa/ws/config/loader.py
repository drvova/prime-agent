"""Loads config/defaults.toml, then an optional override file named by SHIPD_CONFIG."""
import os
import tomllib
from dataclasses import dataclass

HERE = os.path.dirname(os.path.abspath(__file__))


@dataclass
class UploadConfig:
    endpoint: str
    retries: int
    backoff_ms: int
    max_backoff_ms: int


def load(path=None):
    with open(os.path.join(HERE, "defaults.toml"), "rb") as f:
        data = tomllib.load(f)
    override = path or os.environ.get("SHIPD_CONFIG")
    if override:
        with open(override, "rb") as f:
            data["upload"].update(tomllib.load(f).get("upload", {}))
    return UploadConfig(**{k: data["upload"][k] for k in UploadConfig.__dataclass_fields__})
