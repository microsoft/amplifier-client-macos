"""Retain an optional finite notary receipt without credentials or machine paths."""
import hashlib
import json
import os
from pathlib import Path
import sys


def record(directory, archive, result_file, exit_code):
    directory, archive, result_file = map(Path, (directory, archive, result_file))
    result = result_file.read_bytes()
    try:
        parsed = json.loads(result)
    except (ValueError, UnicodeDecodeError):
        parsed = {}
    with archive.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
    value = {'schema_version': 1, 'archive_name': archive.name, 'archive_sha256': digest,
             'request_id': parsed.get('id'), 'status': parsed.get('status', 'Unknown'),
             'exit_code': int(exit_code), 'result_sha256': hashlib.sha256(result).hexdigest()}
    directory.mkdir(parents=True, exist_ok=True)
    (directory / (archive.name + '.' + digest[:16] + '.json')).write_text(json.dumps(value, indent=2) + '\n')
    return value


if __name__ == '__main__' and os.environ.get('AMPLIFIER_NOTARY_RECEIPTS_DIR'):
    record(os.environ['AMPLIFIER_NOTARY_RECEIPTS_DIR'], *sys.argv[1:])
