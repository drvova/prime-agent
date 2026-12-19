"""Re-sends bundles from a spool directory with the legacy retry count."""
from uploader.constants import LEGACY_RETRIES


def replay(spool, send):
    for bundle in spool:
        for _ in range(LEGACY_RETRIES):
            try:
                send(bundle)
                break
            except OSError:
                continue
