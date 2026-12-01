"""Bind a native signing candidate to canonical Unified producer inputs/output."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import zipfile

TARGETS = ('darwin-aarch64', 'darwin-x86_64')


def sha256(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def exact_checkout(checkout, source, label):
    if not isinstance(source, str) or not re.fullmatch('[a-f0-9]{40}', source):
        raise ValueError('Select an exact ' + label + ' source')
    actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    dirty = subprocess.check_output(['git', '-C', str(checkout), 'status', '--porcelain'], text=True).strip()
    if actual != source or dirty:
        raise ValueError(label + ' checkout must be clean and match its exact source')


def run_identity(source, run_id, attempt):
    if (not isinstance(source, str) or not re.fullmatch('[a-f0-9]{40}', source)
            or not re.fullmatch('[1-9][0-9]*', str(run_id))
            or not re.fullmatch('[1-9][0-9]*', str(attempt))):
        raise ValueError('Select exact source, positive run ID and attempt')
    return {'repository': 'microsoft/amplifier-unified', 'revision': source,
            'run_id': str(run_id), 'run_attempt': str(attempt)}


def canonical_inputs(checkout):
    spec = importlib.util.spec_from_file_location('canonical_inputs', checkout / 'scripts/consumer_desktop_inputs.py')
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module


def validate_original(checkout, source, run_id, target, *, producer_source=None,
                      original_attempt=1, application_checkout=None,
                      application_run=None, application_attempt=1):
    producer_source = producer_source or source
    host = run_identity(producer_source, run_id, original_attempt)
    run_id = host['run_id']
    if target not in TARGETS or (producer_source != source and not application_run):
        raise ValueError('Separate producer sources require an original application run')
    exact_checkout(checkout, producer_source, 'Producer')
    exact_checkout(application_checkout or checkout, source, 'Application')
    module = canonical_inputs(checkout)
    def request(path):
        return json.loads(subprocess.check_output(['gh', 'api', path], text=True))
    run = request('repos/microsoft/amplifier-unified/actions/runs/' + run_id)
    if (str(run.get('id')) != host['run_id'] or str(run.get('run_attempt')) != host['run_attempt']
            or run.get('path') != '.github/workflows/consumer-host-candidates.yml'):
        raise ValueError('Select the exact native producer workflow and attempt')
    jobs = request('repos/microsoft/amplifier-unified/actions/runs/' + run_id
                   + '/attempts/' + host['run_attempt'] + '/jobs?per_page=100')
    if jobs['total_count'] != len(jobs['jobs']):
        raise ValueError('The full original job evidence is required')
    module.validate_host_run(run, jobs['jobs'], source=producer_source, target=target)
    if application_run:
        app = run_identity(source, application_run, application_attempt)
        observed = request('repos/microsoft/amplifier-unified/actions/runs/' + app['run_id'])
        if str(observed.get('id')) != app['run_id']:
            raise ValueError('The original application run identity changed')
        module.validate_application_run(observed, source=source, attempt=int(app['run_attempt']))
    else:
        prepare = [job for job in jobs['jobs'] if job.get('name') == 'prepare-candidate']
        if (len(prepare) != 1 or prepare[0].get('status') != 'completed'
                or prepare[0].get('conclusion') != 'success'):
            raise ValueError('Select the run that produced its own exact wheel and resolution inputs')


def validate_frozen_application(inputs, *, source, application_run, application_attempt):
    if not application_run:
        return
    selected = run_identity(source, application_run, application_attempt)
    saved = json.loads((Path(inputs) / 'frozen/application-run.json').read_bytes())
    if (any(saved.get(key) != value for key, value in selected.items())
            or saved.get('workflow') != '.github/workflows/release.yml'
            or saved.get('status') != 'completed' or saved.get('conclusion') != 'success'):
        raise ValueError('Frozen native inputs belong to a different original application run')


def canonical_composition(checkout):
    spec = importlib.util.spec_from_file_location(
        'canonical_composition', Path(checkout) / 'scripts/package_consumer_composition.py')
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module.composition


def composition_receipt(payload, native_output, inputs, candidate, *, checkout, version, source, target):
    """Bind the original common app and existing split to the final signed host."""
    distributions = inputs / 'distributions'
    wheels = list(distributions.glob('*.whl'))
    if len(wheels) != 1 or wheels[0].name != f'amplifier_unified-{version}-py3-none-any.whl':
        raise ValueError('Retain the one exact original application wheel')
    wheel = wheels[0]
    info = wheel.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError('The original application wheel must be a regular unlinked file')
    with zipfile.ZipFile(wheel) as package:
        supports_composition = 'amplifier_web/consumer_composition.py' in package.namelist()
    common = distributions / f'amplifier-application-{version}.zip'
    split = native_output / 'composition'
    if not supports_composition and not common.exists() and not common.is_symlink():
        if 'composition' in candidate or split.exists() or split.is_symlink():
            raise ValueError('Historical application cannot claim a composed runtime')
        return None
    shared = canonical_composition(checkout)
    shared.verify_application(wheel, common, version=version, revision=source)
    runtime = split / f'amplifier-runtime-{version}-{target}.zip'
    verified = shared.verify_runtime(payload, common, runtime,
        expected_manifest_sha256=candidate['manifestSha256'], target=target)

    def facts(path):
        info = shared.bundles._regular(path)
        return {'name': path.name, 'sha256': sha256(path), 'size': info.st_size}

    value = {'application': facts(common),
             'runtime': {**facts(runtime), 'inputSha256': verified['composition']['inputSha256']},
             'completeManifestSha256': candidate['manifestSha256']}
    saved = json.loads((split / 'inputs.json').read_bytes(), object_pairs_hook=shared.bundles._object)
    if value != candidate.get('composition') or value != saved:
        raise ValueError('Final signed composition differs from its original producer binding')
    return value


def receipt(payload, native_output, inputs, *, source, target, original_run, producer_source, producer_run,
            checkout, unified_producer_source=None, original_attempt=1, application_run=None,
            application_attempt=1, producer_attempt=1):
    payload, native_output, inputs = map(Path, (payload, native_output, inputs))
    unified_producer_source = unified_producer_source or source
    if unified_producer_source != source and not application_run:
        raise ValueError('Separate producer sources require an original application run')
    run_identity(producer_source, producer_run, producer_attempt)
    host_producer = run_identity(unified_producer_source, original_run, original_attempt)
    application = run_identity(source, application_run or original_run,
                               application_attempt if application_run else original_attempt)
    validate_frozen_application(inputs, source=source, application_run=application_run,
                                application_attempt=application_attempt)
    if application_run:
        prepared = json.loads((native_output / 'producer-inputs.json').read_bytes())
        if (prepared.get('source') != source or prepared.get('applicationSource') != source
                or prepared.get('producerSource') != unified_producer_source):
            raise ValueError('The native build lost its separate producer/application source binding')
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
    composition = composition_receipt(payload, native_output, inputs, candidate, checkout=checkout,
                                      version=bundle['version'], source=source, target=target)
    result = {'schema_version': 1, 'product': 'amplifier-unified', 'version': bundle['version'],
            'source': source, 'target': target,
            'producer': {'repository': 'microsoft/amplifier-client-macos', 'revision': producer_source, 'run_id': producer_run},
            'producer_run_attempt': str(producer_attempt),
            'application': application, 'host_producer': host_producer,
            'original_inputs': {'repository': 'microsoft/amplifier-unified', 'run_id': original_run,
                                'source': source, 'files': inventory},
            'archive': {'name': archive.name, 'sha256': sha256(archive), 'bytes': archive.stat().st_size},
            'manifest': {'name': manifest.name, 'sha256': sha256(manifest)},
            'signing': {'kind': 'DeveloperID', 'nativeSignaturesVerified': True, 'notarized': True,
                        'notary_request_id': notary['request_id'], 'archiveUnchanged': True},
            'qualification': {'firstChatNetworkBlocked': True, 'syntheticInference': True, 'publicRelease': False}}
    if composition is not None:
        result['composition'] = composition
    return result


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
    parser.add_argument('operation', choices=('validate', 'validate-inputs', 'notarize', 'receipt'))
    parser.add_argument('--checkout', type=Path, required=True)
    parser.add_argument('--source', required=True)
    parser.add_argument('--original-run', required=True)
    parser.add_argument('--producer-source')
    parser.add_argument('--original-attempt', type=int, default=1)
    parser.add_argument('--application-checkout', type=Path)
    parser.add_argument('--application-run')
    parser.add_argument('--application-attempt', type=int, default=1)
    parser.add_argument('--target', choices=TARGETS, required=True)
    parser.add_argument('--inputs', type=Path)
    parser.add_argument('--native-output', type=Path)
    args = parser.parse_args()
    if args.operation == 'validate':
        validate_original(args.checkout, args.source, args.original_run, args.target,
                          producer_source=args.producer_source, original_attempt=args.original_attempt,
                          application_checkout=args.application_checkout, application_run=args.application_run,
                          application_attempt=args.application_attempt)
    elif args.operation == 'validate-inputs':
        validate_frozen_application(args.inputs, source=args.source, application_run=args.application_run,
                                    application_attempt=args.application_attempt)
    elif args.operation == 'notarize':
        notarize(args.native_output)
    else:
        exact_checkout(args.checkout, args.producer_source or args.source, 'Producer')
        value = receipt(args.native_output / 'host', args.native_output, args.inputs,
                        checkout=args.checkout,
                        source=args.source, target=args.target, original_run=args.original_run,
                        producer_source=os.environ['GITHUB_SHA'], producer_run=os.environ['GITHUB_RUN_ID'],
                        unified_producer_source=args.producer_source, original_attempt=args.original_attempt,
                        application_run=args.application_run, application_attempt=args.application_attempt,
                        producer_attempt=os.environ['GITHUB_RUN_ATTEMPT'])
        (args.native_output / 'SIGNED-HOST-INFO.json').write_text(json.dumps(value, indent=2) + '\n')


if __name__ == '__main__':
    main()
