"""Retry policy for uploads."""
from uploader.constants import MAX_ATTEMPTS


def backoff(attempt, cfg):
    return min(cfg.backoff_ms * (2 ** attempt), cfg.max_backoff_ms)


def effective_attempts(cfg):
    """Total attempts for one upload: the first try plus cfg.retries retries, capped."""
    return min(cfg.retries + 1, MAX_ATTEMPTS)
