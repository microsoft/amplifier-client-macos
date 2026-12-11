"""Bind a native signing candidate to canonical Unified producer inputs/output."""
import argparse
from datetime import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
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
                      application_run=None, application_attempt=1, retained_runtime_source=None):
    producer_source = producer_source or source
    host = run_identity(retained_runtime_source or producer_source, run_id, original_attempt)
    run_id = host['run_id']
    if target not in TARGETS or ((producer_source != source or retained_runtime_source) and not application_run):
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
    module.validate_host_run(run, jobs['jobs'], source=host['revision'], target=target)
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
    if retained_runtime_source:
        assets = request('repos/microsoft/amplifier-unified/actions/runs/' + run_id + '/artifacts?per_page=100')
        if assets.get('total_count') != len(assets.get('artifacts', [])):
            raise ValueError('The complete retained artifact listing is required')
        rows = [row for row in assets['artifacts'] if row.get('name') == 'consumer-host-' + target]
        if len(rows) != 1:
            raise ValueError('Select one original runtime artifact')
        asset = rows[0]
        started, created, ended = (datetime.fromisoformat(value.replace('Z', '+00:00'))
                                  for value in (run['run_started_at'], asset['created_at'], run['updated_at']))
        if (asset.get('expired') is not False or not started <= created <= ended
                or asset.get('workflow_run', {}).get('id') != int(run_id)
                or asset.get('workflow_run', {}).get('head_sha') != retained_runtime_source
                or not re.fullmatch('sha256:[a-f0-9]{64}', str(asset.get('digest', '')))):
            raise ValueError('Retained runtime artifact does not belong to the selected original attempt')
        return {**host, 'artifactId': asset['id'], 'artifact': asset['name'],
                'transportSha256': asset['digest'].removeprefix('sha256:')}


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


def canonical_tools(checkout):
    """Use the selected existing build/sign/graph owners, without materializing."""
    sys.path.insert(0, str(Path(checkout) / 'scripts'))
    sys.path.insert(0, str(checkout))
    import consumer_codesign
    import consumer_native_qualification
    import package_consumer_archive
    import package_consumer_host
    return consumer_codesign, consumer_native_qualification, package_consumer_archive, package_consumer_host


def reuse_runtime(checkout, inputs, output, *, source, producer_source, target, runtime_sha256, identity):
    """Sign a verified retained runtime and compose the new original app once."""
    if not re.fullmatch('[a-f0-9]{64}', runtime_sha256 or ''):
        raise ValueError('Select the exact retained runtime archive digest')
    if not str(identity).startswith('Developer ID Application:'):
        raise ValueError('Retained runtime signing requires Developer ID')
    inputs, output = Path(inputs), Path(output)
    shared = canonical_composition(checkout)
    codesign, qualification, sealing, packaging = canonical_tools(checkout)
    retained = inputs / 'retained'
    original = qualification.load(retained / 'candidate.json')
    shared._identity(original.get('version'), original.get('source'))
    selection = qualification.load(inputs / 'runtime-original.json')
    prepared = qualification.load(retained / 'producer-inputs.json')
    if (original.get('target') != target or prepared.get('producerSource') != selection['revision']
            or prepared.get('source') != original.get('source')):
        raise ValueError('Retained native inputs differ from their original producer')
    original_manifest = retained / 'archive' / f"amplifier-unified-{original['version']}-{target}.manifest.json"
    if sha256(original_manifest) != original.get('manifestSha256'):
        raise ValueError('Retained native manifest changed')
    native = qualification.load(original_manifest, limit=shared.bundles.MAX_MANIFEST_BYTES)
    if any(original.get(key) != native.get(key) for key in ('source', 'version', 'target')):
        raise ValueError('Retained candidate identity differs from its original manifest')
    qualification.verify(original['qualification'], manifest=native,
                          manifest_sha256=original['manifestSha256'], inputs=retained / 'inputs')
    selected = original.get('composition', {}).get('runtime', {})
    name = f"amplifier-runtime-{original['version']}-{target}.zip"
    runtime = retained / 'composition' / name
    if (selected.get('name') != name or selected.get('sha256') != runtime_sha256
            or shared.bundles._regular(runtime).st_size != selected.get('size')
            or sha256(runtime) != runtime_sha256
            or qualification.load(retained / 'composition/inputs.json') != original.get('composition')):
        raise ValueError('Retained runtime bytes differ from the original composition')
    raw_runtime, runtime_manifest = shared._read_runtime_manifest(runtime)
    if runtime_manifest['composition']['inputSha256'] != selected.get('inputSha256'):
        raise ValueError('Retained runtime input closure changed')
    wheels = list((inputs / 'distributions').glob('*.whl'))
    if len(wheels) != 1:
        raise ValueError('Select one original application wheel')
    version = packaging.read_wheel(wheels[0]).version
    common = inputs / 'distributions' / f'amplifier-application-{version}.zip'
    application = shared.verify_application(wheels[0], common, version=str(version), revision=source)
    output.mkdir(parents=True, exist_ok=False)
    proof = output / 'inputs'; proof.mkdir()
    for name in ('materialization.json', 'wheel-receipts.json', 'uv.lock'):
        shutil.copyfile(retained / 'inputs' / name, proof / name)
    shutil.copyfile(original_manifest, proof / 'original-manifest.json')
    shutil.copyfile(retained / 'candidate.json', proof / 'original-candidate.json')
    (proof / 'original-runtime.json').write_bytes(raw_runtime)
    (proof / 'application.json').write_bytes(shared._json(application))
    reuse = {name + 'Sha256': sha256(proof / ('original-' + name + '.json'))
             for name in ('manifest', 'candidate', 'runtime')}
    reuse.update(archive=selected, producer=selection)
    reuse['applicationSha256'] = sha256(proof / 'application.json')
    manifest_path = output / 'composed.manifest.json'
    manifest = shared.write_manifest(common, runtime, manifest_path,
                                     expected_runtime_inputs=selected['inputSha256'])
    def facts(path):
        return {'name': path.name, 'sha256': sha256(path), 'size': path.stat().st_size}
    def artifact(path):
        return {'url': 'https://github.com/microsoft/amplifier-unified/releases/download/v' + str(version) + '/' + path.name,
                **{key: value for key, value in facts(path).items() if key != 'name'}}
    recipe = {'schemaVersion': 2, 'kind': 'amplifier-release', 'version': str(version), 'revision': source,
              'target': target, 'sequence': 1, 'application': artifact(common),
              'runtime': {'url': 'https://github.com/microsoft/amplifier-unified/releases/download/v'
                                + str(version) + '/' + runtime.name,
                          'sha256': runtime_sha256, 'size': selected['size']},
              'manifest': artifact(manifest_path)}
    host = output / 'host'
    shared.compose(common, runtime, manifest_path, host, recipe=recipe)
    manifest['build_inputs']['signing'] = codesign.sign_runtime(host, python=host / manifest['python'], identity=identity)
    manifest['files'] = [row for row in packaging.inventory(host) if row['path'] != 'bundle.json']
    (host / 'bundle.json').write_bytes(shared._json(manifest))
    # These originals and the transformed inventory are separate facts. This
    # verifies every preserved dependency/file before executing the new app.
    qualification.reused_graph(manifest, proof, reuse)
    split = output / 'composition'; split.mkdir()
    signed_runtime = split / f'amplifier-runtime-{version}-{target}.zip'
    signed = shared.package_runtime(host, common, signed_runtime,
        expected_manifest_sha256=sha256(host / 'bundle.json'), target=target)
    manifest['composition']['runtimeInputSha256'] = signed['composition']['inputSha256']
    (host / 'bundle.json').write_bytes(shared._json(manifest))
    sealed = sealing.seal(host, output / 'archive', expected_sha256=sha256(host / 'bundle.json'), target=target)
    composition = {'application': facts(common),
                   'runtime': {**facts(signed_runtime), 'inputSha256': signed['composition']['inputSha256']},
                   'completeManifestSha256': sealed['manifestSha256']}
    candidate = {**sealed, 'schema_version': 1, 'candidate': True, 'published': False,
                 'firstChatQualified': False, 'nativeInstallQualified': False, 'composition': composition,
                 'qualification': qualification.qualify(host, inputs=proof, runtime_reuse=reuse)}
    (output / 'candidate.json').write_text(json.dumps(candidate, indent=2) + '\n')
    (split / 'inputs.json').write_text(json.dumps(composition, indent=2) + '\n')
    result = {'schema_version': 1, 'source': source, 'applicationSource': source,
              'producerSource': producer_source, 'target': target, 'runtimeReuse': reuse,
              'configurationSha256': prepared.get('configurationSha256')}
    if result['configurationSha256']:
        config = retained / 'runtime-configuration.json'
        if sha256(config) != result['configurationSha256']:
            raise ValueError('Retained runtime configuration changed')
        shutil.copyfile(config, output / 'runtime-configuration.json')
    (output / 'producer-inputs.json').write_text(json.dumps(result, indent=2) + '\n')
    return candidate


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
            application_attempt=1, producer_attempt=1, retained_runtime_source=None):
    payload, native_output, inputs = map(Path, (payload, native_output, inputs))
    unified_producer_source = unified_producer_source or source
    if unified_producer_source != source and not application_run:
        raise ValueError('Separate producer sources require an original application run')
    run_identity(producer_source, producer_run, producer_attempt)
    host_producer = run_identity(retained_runtime_source or unified_producer_source, original_run, original_attempt)
    application = run_identity(source, application_run or original_run,
                               application_attempt if application_run else original_attempt)
    if not retained_runtime_source:
        validate_frozen_application(inputs, source=source, application_run=application_run,
                                    application_attempt=application_attempt)
    if application_run:
        prepared = json.loads((native_output / 'producer-inputs.json').read_bytes())
        if (prepared.get('source') != source or prepared.get('applicationSource') != source
                or prepared.get('producerSource') != unified_producer_source):
            raise ValueError('The native build lost its separate producer/application source binding')
    bundle = json.loads((payload / 'bundle.json').read_bytes())
    candidate = json.loads((native_output / 'candidate.json').read_bytes())
    reuse = candidate.get('qualification', {}).get('runtimeReuse')
    original_source = source
    if retained_runtime_source:
        if (not application_run or not isinstance(reuse, dict)
                or any(reuse.get('producer', {}).get(key) != value for key, value in host_producer.items())
                or prepared.get('runtimeReuse') != reuse
                or json.loads((inputs / 'runtime-original.json').read_bytes()) != reuse['producer']):
            raise ValueError('The retained runtime lost its original producer binding')
        _, native_qualification, _, _ = canonical_tools(checkout)
        native_qualification.verify(candidate['qualification'], manifest=bundle,
            manifest_sha256=candidate['manifestSha256'], inputs=native_output / 'inputs')
        original_source = json.loads((native_output / 'inputs/original-manifest.json').read_bytes())['source']
    elif reuse is not None:
        raise ValueError('Retained runtime must be selected explicitly')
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
    # A retained native artifact is bound by its original archive/transport
    # digests and finite qualification inputs; do not hash its duplicate full
    # archives again merely to list them here.
    inventory = {file.relative_to(inputs).as_posix(): sha256(file) for file in sorted(inputs.rglob('*'))
                 if file.is_file() and (not retained_runtime_source or not file.is_relative_to(inputs / 'retained'))}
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
                                'source': original_source, 'files': inventory},
            'archive': {'name': archive.name, 'sha256': sha256(archive), 'bytes': archive.stat().st_size},
            'manifest': {'name': manifest.name, 'sha256': sha256(manifest)},
            'signing': {'kind': 'DeveloperID', 'nativeSignaturesVerified': True, 'notarized': True,
                        'notary_request_id': notary['request_id'], 'archiveUnchanged': True},
            'qualification': {'firstChatNetworkBlocked': True, 'syntheticInference': True, 'publicRelease': False}}
    if composition is not None:
        result['composition'] = composition
    if reuse is not None:
        result['runtimeReuse'] = reuse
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
    parser.add_argument('operation', choices=('validate', 'validate-inputs', 'reuse-runtime', 'notarize', 'receipt'))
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
    parser.add_argument('--retained-runtime-source')
    parser.add_argument('--retained-runtime-sha256')
    args = parser.parse_args()
    if args.operation == 'validate':
        if bool(args.retained_runtime_source) != bool(args.retained_runtime_sha256):
            raise ValueError('Select the retained runtime producer and archive digest together')
        value = validate_original(args.checkout, args.source, args.original_run, args.target,
                          producer_source=args.producer_source, original_attempt=args.original_attempt,
                          application_checkout=args.application_checkout, application_run=args.application_run,
                          application_attempt=args.application_attempt,
                          retained_runtime_source=args.retained_runtime_source)
        if args.retained_runtime_source:
            if not re.fullmatch('[a-f0-9]{64}', args.retained_runtime_sha256 or ''):
                raise ValueError('Select the exact retained runtime archive digest')
            args.inputs.mkdir(parents=True, exist_ok=True)
            (args.inputs / 'runtime-original.json').write_text(json.dumps(value, indent=2) + '\n')
            with Path(os.environ['GITHUB_OUTPUT']).open('a') as stream:
                stream.write('runtime_artifact=' + str(value['artifactId']) + '\n')
    elif args.operation == 'validate-inputs':
        validate_frozen_application(args.inputs, source=args.source, application_run=args.application_run,
                                    application_attempt=args.application_attempt)
    elif args.operation == 'notarize':
        notarize(args.native_output)
    elif args.operation == 'reuse-runtime':
        exact_checkout(args.checkout, args.producer_source or args.source, 'Producer')
        reuse_runtime(args.checkout, args.inputs, args.native_output, source=args.source,
                      producer_source=args.producer_source or args.source, target=args.target,
                      runtime_sha256=args.retained_runtime_sha256,
                      identity=os.environ['AMPLIFIER_SIGNING_IDENTITY'])
    else:
        exact_checkout(args.checkout, args.producer_source or args.source, 'Producer')
        value = receipt(args.native_output / 'host', args.native_output, args.inputs,
                        checkout=args.checkout,
                        source=args.source, target=args.target, original_run=args.original_run,
                        producer_source=os.environ['GITHUB_SHA'], producer_run=os.environ['GITHUB_RUN_ID'],
                        unified_producer_source=args.producer_source, original_attempt=args.original_attempt,
                        application_run=args.application_run, application_attempt=args.application_attempt,
                        producer_attempt=os.environ['GITHUB_RUN_ATTEMPT'],
                        retained_runtime_source=args.retained_runtime_source)
        (args.native_output / 'SIGNED-HOST-INFO.json').write_text(json.dumps(value, indent=2) + '\n')


if __name__ == '__main__':
    main()
