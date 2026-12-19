"""Upload client."""
import time

from config import loader
from uploader import policy


class UploadError(Exception):
    pass


def upload(bundle, send, cfg=None, sleep=time.sleep):
    cfg = cfg or loader.load()
    last = None
    for attempt in range(policy.effective_attempts(cfg)):
        try:
            return send(cfg.endpoint, bundle)
        except OSError as err:
            last = err
            sleep(policy.backoff(attempt, cfg) / 1000)
    raise UploadError(f"gave up: {last}")
