import unittest

from config.loader import UploadConfig
from uploader.policy import effective_attempts


class PolicyTest(unittest.TestCase):
    def test_cap(self):
        cfg = UploadConfig(endpoint="x", retries=10, backoff_ms=1, max_backoff_ms=2)
        self.assertEqual(effective_attempts(cfg), 6)
