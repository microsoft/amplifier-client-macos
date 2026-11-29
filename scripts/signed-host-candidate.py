"""Bind a native signing candidate to canonical Unified producer inputs/output."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess

TARGETS = ('darwin-aarch64', 'darwin-x86_64')


def sha256(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def validate_original(checkout, source, run_id, target):
    if target not in TARGETS or not re.fullmatch('[a-f0-9]{40}', source) or not re.fullmatch('[0-9]+', run_id):
        raise ValueError('Select an exact Unified source, original run and Mac target')
    actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    if actual != source:
        raise ValueError('Canonical producer checkout does not match its source')
    spec = importlib.util.spec_from_file_location('canonical_inputs', checkout / 'scripts/consumer_desktop_inputs.py')
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    def request(path):
        return json.loads(subprocess.check_output(['gh', 'api', path], text=True))
    run = request('repos/microsoft/amplifier-unified/actions/runs/' + run_id)
    jobs = request('repos/microsoft/amplifier-unified/actions/runs/' + run_id + '/jobs?per_page=100')
    if jobs['total_count'] != len(jobs['jobs']):
        raise ValueError('The full original job evidence is required')
    module.validate_host_run(run, jobs['jobs'], source=source, target=target)
    prepare = [job for job in jobs['jobs'] if job.get('name') == 'prepare-candidate']
    if len(prepare) != 1 or prepare[0].get('conclusion') != 'success':
        raise ValueError('Select the run that produced its own exact wheel and resolution inputs')


def receipt(payload, native_output, inputs, *, source, target, original_run, producer_source, producer_run):
    payload, native_output, inputs = map(Path, (payload, native_output, inputs))
    bundle = json.loads((payload / 'bundle.json').read_bytes())
    candidate = json.loads((native_output / 'candidate.json').read_bytes())
    first_chat = json.loads((native_output / 'first-chat/first-chat-result.json').read_bytes())
    signing = bundle.get('build_inputs', {}).get('signing', {})
    if (bundle.get('product') != 'amplifier-unified' or bundle.get('source') != source
            or bundle.get('target') != target or signing.get('adHoc') is not False
            or signing.get('kind') != 'macos-codesign' or not signing.get('files')
            or not str(signing.get('identity', '')).startswith('Developer ID Application:')):
        raise ValueError('Expected the canonical Developer ID signed native host payload')
    if (any(first_chat.get(key) is not True for key in ('ok', 'externalNetworkBlocked', 'workersExited', 'payloadUnchanged'))
            or first_chat.get('isolation') != 'macos-seatbelt-loopback-only' or first_chat.get('source') != source):
        raise ValueError('The same signed payload must pass actual offline Work preparation/chat')
    stem = f"amplifier-unified-{bundle['version']}-{target}"
    archive, manifest = native_output / 'archive' / (stem + '.zip'), native_output / 'archive' / (stem + '.manifest.json')
    if (sha256(archive) != candidate.get('sha256') or sha256(manifest) != candidate.get('manifestSha256')
            or sha256(payload / 'bundle.json') != candidate.get('manifestSha256')
            or candidate.get('revision') != source or candidate.get('target') != target):
        raise ValueError('Canonical signed archive differs from its producer receipt')
    inventory = {file.relative_to(inputs).as_posix(): sha256(file) for file in sorted(inputs.rglob('*')) if file.is_file()}
    notary = json.loads((native_output / 'NOTARY-HOST.json').read_bytes())
    if notary.get('status') != 'Accepted' or notary.get('archive_sha256') != sha256(archive):
        raise ValueError('The unchanged canonical host archive must be accepted by the existing notary owner')
    return {'schema_version': 1, 'product': 'amplifier-unified', 'version': bundle['version'],
            'source': source, 'target': target,
            'producer': {'repository': 'microsoft/amplifier-client-macos', 'revision': producer_source, 'run_id': producer_run},
            'original_inputs': {'repository': 'microsoft/amplifier-unified', 'run_id': original_run,
                                'source': source, 'files': inventory},
            'archive': {'name': archive.name, 'sha256': sha256(archive), 'bytes': archive.stat().st_size},
            'manifest': {'name': manifest.name, 'sha256': sha256(manifest)},
            'signing': {'kind': 'DeveloperID', 'nativeSignaturesVerified': True, 'notarized': True,
                        'notary_request_id': notary['request_id'], 'archiveUnchanged': True},
            'qualification': {'firstChatNetworkBlocked': True, 'syntheticInference': True, 'publicRelease': False}}


def notarize(native_output):
    candidate = json.loads((native_output / 'candidate.json').read_bytes())
    name = f"amplifier-unified-{candidate['version']}-{candidate['target']}.zip"
    archive = native_output / 'archive' / name
    before = sha256(archive)
    if before != candidate['sha256']:
        raise ValueError('The canonical archive changed before notarization')
    command = ['xcrun', 'notarytool', 'submit', str(archive), '--keychain-profile', os.environ['AMPLIFIER_NOTARY_PROFILE'],
               '--wait', '--timeout', '20m', '--output-format', 'json']
    if os.environ.get('AMPLIFIER_SIGNING_KEYCHAIN'):
        command += ['--keychain', os.environ['AMPLIFIER_SIGNING_KEYCHAIN']]
    result = subprocess.run(command, capture_output=True, check=False)
    try:
        observed = json.loads(result.stdout)
    except (ValueError, UnicodeDecodeError):
        observed = {}
    receipt = {'schema_version': 1, 'archive_name': name, 'archive_sha256': before,
               'request_id': observed.get('id'), 'status': observed.get('status', 'Unknown'),
               'exit_code': result.returncode,
               'result_sha256': hashlib.sha256(result.stdout).hexdigest(),
               'error_sha256': hashlib.sha256(result.stderr).hexdigest(),
               'archiveUnchanged': sha256(archive) == before}
    (native_output / 'NOTARY-HOST.json').write_text(json.dumps(receipt, indent=2) + '\n')
    if result.returncode or observed.get('status') != 'Accepted' or not receipt['archiveUnchanged']:
        raise ValueError('Apple did not accept the unchanged canonical host archive; inspect the saved submission')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=('validate', 'notarize', 'receipt'))
    parser.add_argument('--checkout', type=Path, required=True)
    parser.add_argument('--source', required=True)
    parser.add_argument('--original-run', required=True)
    parser.add_argument('--target', choices=TARGETS, required=True)
    parser.add_argument('--inputs', type=Path)
    parser.add_argument('--native-output', type=Path)
    args = parser.parse_args()
    if args.operation == 'validate':
        validate_original(args.checkout, args.source, args.original_run, args.target)
    elif args.operation == 'notarize':
        notarize(args.native_output)
    else:
        value = receipt(args.native_output / 'host', args.native_output, args.inputs,
                        source=args.source, target=args.target, original_run=args.original_run,
                        producer_source=os.environ['GITHUB_SHA'], producer_run=os.environ['GITHUB_RUN_ID'])
        (args.native_output / 'SIGNED-HOST-INFO.json').write_text(json.dumps(value, indent=2) + '\n')


if __name__ == '__main__':
    main()
