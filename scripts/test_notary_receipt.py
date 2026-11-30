import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('notary_receipt', Path(__file__).with_name('notary-receipt.py'))
receipt = importlib.util.module_from_spec(spec); spec.loader.exec_module(receipt)


class NotaryReceiptTests(unittest.TestCase):
    def test_uncertain_submission_is_preserved_without_echoing_diagnostic_or_changing_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary); archive = root / 'selected.zip'; archive.write_bytes(b'original')
            result = root / 'result.json'; result.write_text(json.dumps({'id': 'request-id', 'status': 'In Progress',
                                                                        'message': 'private machine diagnostic'}))
            value = receipt.record(root / 'evidence', archive, result, 69)
            self.assertEqual(value['request_id'], 'request-id')
            self.assertEqual(value['status'], 'In Progress')
            self.assertEqual(value['exit_code'], 69)
            self.assertEqual(archive.read_bytes(), b'original')
            saved = next((root / 'evidence').glob('*.json')).read_text()
            self.assertNotIn(temporary, saved)
            self.assertNotIn('private machine', saved)


if __name__ == '__main__':
    unittest.main()
