"""Compose a private signed full app from a completed canonical signed host run."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import shutil

from full_update_channels import REPO, host_selection, names, validate_archive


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
            or info.get('original_inputs', {}).get('source') != info.get('source')):
        raise ValueError('Select a completed exact signed-host candidate run')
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
    parser.add_argument('operation', choices=('select', 'compose', 'reuse'))
    parser.add_argument('--host-root', type=Path, required=True)
    parser.add_argument('--run', required=True)
    parser.add_argument('--target', required=True)
    parser.add_argument('--checkout', type=Path)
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
