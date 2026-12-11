"""Compose a private signed full app from a completed canonical signed host run."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import shutil
import plistlib
import re
import tempfile
import zipfile
import sys

from full_update_channels import REPO, host_selection, names, validate_archive

ROOT = Path(__file__).resolve().parents[1]


def validate_setup_archive(archive, metadata):
    """Check the standalone container still carries the selected original host."""
    with zipfile.ZipFile(archive) as package:
        recovery = metadata.get('recoveryOnly', False)
        prefix = ('Amplifier Recovery.app' if recovery else 'Amplifier Host Setup.app') + '/Contents/'
        info = plistlib.loads(package.read(prefix + 'Info.plist'))
        if (info.get('CFBundleIdentifier') != 'com.microsoft.amplifier.host-setup'
                or info.get('CFBundleExecutable') != 'AmplifierHostSetup'
                or info.get('CFBundleShortVersionString') != metadata['native']['version']
                or info.get('CFBundleVersion') != metadata['native']['build']
                or info.get('AmplifierRecoveryOnly', False) is not recovery):
            raise ValueError('Standalone setup identity changed')
        for name, selected in (('host.zip', 'archive_sha256'), ('host.manifest.json', 'manifest_sha256')):
            with package.open(prefix + 'Resources/Host/' + name) as source:
                if hashlib.file_digest(source, 'sha256').hexdigest() != metadata['host'][selected]:
                    raise ValueError('Standalone setup changed its selected host bytes')


def compose_setup(selection, output, checkout, archive, *, producer_source=None, recovery_only=False):
    """Use the same sealed host and existing Mac setup/signing owners."""
    output, checkout, archive = [Path(path).resolve() for path in (output, checkout, archive)]
    if os.environ.get('AMPLIFIER_REQUIRE_NOTARIZATION') != '1':
        raise ValueError('Standalone setup requires the normal signed/notarized owner')
    actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    selected_producer = producer_source or selection['source']
    if not re.fullmatch('[0-9a-f]{40}', selected_producer) or actual != selected_producer:
        raise ValueError('Canonical setup composer source changed')
    required = ('consumer_recovery',) if recovery_only else (
        'consumer_setup', 'consumer_adoption', 'consumer_installation')
    with zipfile.ZipFile(archive) as payload:
        files = set(payload.namelist())
        missing = [name for name in required
                   if f'python/lib/python3.13/site-packages/amplifier_web/{name}.py' not in files]
        if missing:
            capability = 'public recovery command' if recovery_only else 'public setup and migration commands'
            raise ValueError(f'The selected signed host does not contain the {capability}: {", ".join(missing)}')
    native_manifest = output / 'HostSetup/HOST-SETUP-INFO.json'
    native = json.loads(native_manifest.read_bytes())
    source = subprocess.check_output(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'], text=True).strip()
    if native.get('source') != source:
        raise ValueError('Build the standalone native setup from this exact source')
    source_app = output / 'HostSetup/Amplifier Host Setup.app'
    info = plistlib.loads((source_app / 'Contents/Info.plist').read_bytes())
    metadata = {'schema_version': 1, 'product': 'amplifier-host-recovery' if recovery_only else 'amplifier-host-installer',
                'target': selection['target'], 'host': selection,
                'recoveryOnly': recovery_only, 'composerSource': selected_producer,
                'native': {'repository': REPO, 'source': source, 'version': info['CFBundleShortVersionString'],
                           'build': info['CFBundleVersion'], 'bundleIdentifier': info['CFBundleIdentifier']}}
    name = f"amplifier-unified-{'recovery' if recovery_only else 'setup'}-{selection['version']}-{selection['target']}"
    def run(*args):
        subprocess.run([str(arg) for arg in args], cwd=ROOT, check=True)
    with tempfile.TemporaryDirectory(prefix='amplifier-host-setup-compose-') as temporary:
        composed = Path(temporary).resolve() / 'composed'
        run(sys.executable, checkout / 'scripts/package_consumer_desktop.py',
            '--kind', 'host-setup', '--client', source_app, '--client-manifest', native_manifest,
            '--host-archive', archive, '--output', composed, '--target', selection['target'],
            '--host-manifest-sha256', selection['manifest_sha256'], '--host-archive-sha256', selection['archive_sha256'])
        app = composed / 'Amplifier Host Setup.app'
        if recovery_only:
            info_path = app / 'Contents/Info.plist'
            recovery_info = plistlib.loads(info_path.read_bytes())
            recovery_info.update(AmplifierRecoveryOnly=True, CFBundleDisplayName='Amplifier Recovery',
                                 CFBundleName='Amplifier Recovery')
            info_path.write_bytes(plistlib.dumps(recovery_info))
            renamed = composed / 'Amplifier Recovery.app'
            app.rename(renamed); app = renamed
        (app / 'Contents/Resources/BUILD-INFO.json').write_text(json.dumps(metadata, indent=2) + '\n')
        run('bash', ROOT / 'sign-app.sh', app, 'host-setup')
        run('ditto', '-c', '-k', '--keepParent', app, output / (name + '.zip'))
        run('bash', ROOT / 'notarize-app.sh', app, output / (name + '.zip'))
        run('bash', ROOT / 'scripts/package-dmg.sh', app, output / (name + '.dmg'),
            'host-recovery' if recovery_only else 'host-setup')
    validate_setup_archive(output / (name + '.zip'), metadata)
    metadata.update(assets={name + extension: digest(output / (name + extension)) for extension in ('.zip', '.dmg')},
                    signing={'kind': 'DeveloperID', 'notarized': True, 'diskImageNotarized': True},
                    qualificationOnly=True, publicRelease=False, nativeInstallerInteractionTested=False)
    return metadata


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def selected_host(root, run, target):
    """Bind bytes to the exact successful credential-bearing producer run."""
    root = Path(root)
    info = json.loads((root / 'SIGNED-HOST-INFO.json').read_bytes())
    producer = info.get('producer', {})
    signing = info.get('signing', {})
    qualification = info.get('qualification', {})
    reuse = info.get('runtimeReuse')
    if (run.get('status') != 'completed' or run.get('conclusion') != 'success'
            or run.get('repository', {}).get('full_name') != REPO
            or run.get('path') != '.github/workflows/signed-host-candidate.yml'
            or producer.get('repository') != REPO
            or producer.get('revision') != run.get('head_sha')
            or str(producer.get('run_id')) != str(run.get('id'))
            or info.get('schema_version') != 1 or info.get('product') != 'amplifier-unified'
            or info.get('target') != target
            or signing.get('kind') != 'DeveloperID'
            or any(signing.get(key) is not True for key in ('nativeSignaturesVerified', 'notarized', 'archiveUnchanged'))
            or qualification.get('firstChatNetworkBlocked') is not True
            or qualification.get('publicRelease') is not False
            or (reuse is None and info.get('original_inputs', {}).get('source') != info.get('source'))):
        raise ValueError('Select a completed exact signed-host candidate run')
    if reuse is not None:
        # The successful signing owner already ran the canonical locked-graph
        # check. Keep its old-runtime and new-application identities separate.
        candidate = json.loads((root / 'candidate.json').read_bytes())
        original = root / 'inputs/original-manifest.json'
        if (not isinstance(reuse, dict) or candidate.get('qualification', {}).get('runtimeReuse') != reuse
                or digest(original) != reuse.get('manifestSha256')
                or json.loads(original.read_bytes()).get('source') != info.get('original_inputs', {}).get('source')
                or candidate.get('manifestSha256') != info.get('manifest', {}).get('sha256')
                or info.get('application', {}).get('revision') != info.get('source')
                or info.get('host_producer') != {key: reuse.get('producer', {}).get(key)
                    for key in ('repository', 'revision', 'run_id', 'run_attempt')}):
            raise ValueError('Retained runtime lost its qualified signing provenance')
    selection = host_selection(dict(info, asset_name=info['archive']['name'],
                                    archive_sha256=info['archive']['sha256'],
                                    manifest_sha256=info['manifest']['sha256']))
    expected_manifest = selection['asset_name'].removesuffix('.zip') + '.manifest.json'
    if (info['manifest']['name'] != expected_manifest
            or digest(root / 'archive' / selection['asset_name']) != selection['archive_sha256']
            or digest(root / 'archive' / expected_manifest) != selection['manifest_sha256']):
        raise ValueError('Signed host handoff bytes changed')
    notary = json.loads((root / 'NOTARY-HOST.json').read_bytes())
    if (notary.get('status') != 'Accepted' or notary.get('archiveUnchanged') is not True
            or notary.get('request_id') != signing.get('notary_request_id')
            or notary.get('archive_sha256') != selection['archive_sha256']):
        raise ValueError('Signed host handoff lacks the matching accepted notary request')
    return selection


def reuse_candidate(root, output, run, jobs, *, host_run, selection):
    """Reuse the exact signed composition after a later fixture-only failure."""
    root, output = Path(root), Path(output)
    receipt = json.loads((root / 'FULL-CANDIDATE.json').read_bytes())
    metadata = receipt.get('client', {})
    completed = [step for job in jobs for step in job.get('steps', [])
                 if step.get('name') == 'Compose and sign the complete candidate using the original host ZIP']
    if (run.get('status') != 'completed' or run.get('repository', {}).get('full_name') != REPO
            or run.get('path') != '.github/workflows/full-candidate.yml'
            or metadata.get('sourceRevision') != run.get('head_sha')
            or metadata.get('bundledHost') != selection
            or str(receipt.get('hostRun')) != str(host_run)
            or receipt.get('qualificationOnly') is not True or receipt.get('publicRelease') is not False
            or len(completed) != 1 or completed[0].get('conclusion') != 'success'):
        raise ValueError('Reuse requires the completed exact signed composition, independently of its later fixture')
    files = names(selection['target'])
    for name in files.values():
        if digest(root / name) != receipt.get('assets', {}).get(name):
            raise ValueError('The previously signed full candidate bytes changed')
    validate_archive(root / files['archive'], metadata)
    output.mkdir(parents=True, exist_ok=True)
    for name in (*files.values(), 'FULL-CANDIDATE.json'):
        if (output / name).exists():
            raise ValueError('Reuse output would replace an existing candidate')
        shutil.copyfile(root / name, output / name)
    (output / 'REUSE-INFO.json').write_text(json.dumps({'schema_version': 1,
        'originalCandidateRun': run['id'], 'originalClientSource': run['head_sha'],
        'originalReceiptSha256': digest(root / 'FULL-CANDIDATE.json'),
        'publicRelease': False, 'assets': receipt['assets']}, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=('select', 'compose', 'reuse', 'host-setup'))
    parser.add_argument('--host-root', type=Path, required=True)
    parser.add_argument('--run', required=True)
    parser.add_argument('--target', required=True)
    parser.add_argument('--checkout', type=Path)
    parser.add_argument('--producer-source', help='Exact Unified composer revision, independent of the application source')
    parser.add_argument('--recovery-only', action='store_true', help='Repair an existing installation; never offer fresh setup')
    parser.add_argument('--output', type=Path, default=Path('dist'))
    parser.add_argument('--candidate-root', type=Path)
    parser.add_argument('--candidate-run')
    args = parser.parse_args()
    run = json.loads(subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/runs/{args.run}'], text=True))
    row = selected_host(args.host_root, run, args.target)
    if args.operation == 'select':
        if os.environ.get('GITHUB_OUTPUT'):
            with open(os.environ['GITHUB_OUTPUT'], 'a') as stream:
                stream.write('source=' + row['source'] + '\n')
        return
    if args.operation == 'reuse':
        previous = json.loads(subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/runs/{args.candidate_run}'], text=True))
        jobs = json.loads(subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/runs/{args.candidate_run}/jobs?per_page=100'], text=True))
        if jobs['total_count'] != len(jobs['jobs']):
            raise ValueError('Complete original composition evidence is required')
        reuse_candidate(args.candidate_root, args.output, previous, jobs['jobs'], host_run=args.run, selection=row)
        return
    if args.operation == 'host-setup':
        receipt = compose_setup(row, args.output, args.checkout, args.host_root / 'archive' / row['asset_name'],
                                producer_source=args.producer_source, recovery_only=args.recovery_only)
        receipt.update(producer={'repository': REPO, 'revision': receipt['native']['source'],
                                 'run_id': os.environ.get('GITHUB_RUN_ID')},
                       hostRun=args.run, hostReceiptSha256=digest(args.host_root / 'SIGNED-HOST-INFO.json'))
        (args.output / 'HOST-SETUP-CANDIDATE.json').write_text(json.dumps(receipt, indent=2) + '\n')
        return
    spec = importlib.util.spec_from_file_location('full_release', Path(__file__).with_name('package-full-release.py'))
    release = importlib.util.module_from_spec(spec); spec.loader.exec_module(release)
    metadata = release.compose(row, args.output, args.checkout, args.host_root / 'archive' / row['asset_name'])
    files = names(args.target)
    validate_archive(args.output / files['archive'], metadata)
    receipt = {'schema_version': 1, 'qualificationOnly': True, 'publicRelease': False,
               'client': metadata, 'hostRun': args.run,
               'hostReceiptSha256': digest(args.host_root / 'SIGNED-HOST-INFO.json'),
               'assets': {name: digest(args.output / name) for name in files.values()}}
    (args.output / 'FULL-CANDIDATE.json').write_text(json.dumps(receipt, indent=2) + '\n')


if __name__ == '__main__':
    main()
