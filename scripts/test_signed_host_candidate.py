import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('signed_host_candidate', Path(__file__).with_name('signed-host-candidate.py'))
producer = importlib.util.module_from_spec(spec); spec.loader.exec_module(producer)


class SignedHostTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'archive').mkdir()
        self.archive = self.root / 'archive/amplifier-unified-1.2.3-darwin-aarch64.zip'
        self.archive.write_bytes(b'original canonical signed host zip')
        self.digest = producer.sha256(self.archive)
        (self.root / 'candidate.json').write_text(json.dumps({'version': '1.2.3', 'target': 'darwin-aarch64', 'sha256': self.digest}))

    def test_notary_submission_preserves_original_archive_and_records_exact_request(self):
        result = subprocess.CompletedProcess([], 0, b'{"id":"synthetic-request","status":"Accepted"}', b'')
        with patch.dict(os.environ, AMPLIFIER_NOTARY_PROFILE='test-profile'), patch.object(producer.subprocess, 'run', return_value=result) as run:
            producer.notarize(self.root)
        self.assertEqual(producer.sha256(self.archive), self.digest)
        recorded = json.loads((self.root / 'NOTARY-HOST.json').read_bytes())
        self.assertEqual(recorded['request_id'], 'synthetic-request')
        self.assertTrue(recorded['archiveUnchanged'])
        self.assertEqual(run.call_args.args[0][:4], ['xcrun', 'notarytool', 'submit', str(self.archive)])
        self.assertNotIn('staple', run.call_args.args[0])

    def test_uncertain_notary_result_is_retained_and_not_retried(self):
        result = subprocess.CompletedProcess([], 69, b'{"id":"synthetic-request","status":"In Progress"}', b'timed out')
        with patch.dict(os.environ, AMPLIFIER_NOTARY_PROFILE='test-profile'), patch.object(producer.subprocess, 'run', return_value=result) as run:
            with self.assertRaisesRegex(ValueError, 'saved submission'):
                producer.notarize(self.root)
        recorded = json.loads((self.root / 'NOTARY-HOST.json').read_bytes())
        self.assertEqual(recorded['status'], 'In Progress')
        self.assertEqual(recorded['exit_code'], 69)
        self.assertEqual(run.call_count, 1)

    def test_changed_archive_is_rejected_before_submission(self):
        self.archive.write_bytes(b'changed')
        with patch.object(producer.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'changed before'):
                producer.notarize(self.root)
        run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
