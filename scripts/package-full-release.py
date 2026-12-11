"""Compose full Mac channels with the canonical Unified builder, then sign normally.

Only the release job calls this with published host selections. No host is
installed or started; Sparkle continues to own replacement of Amplifier.app.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

from full_update_channels import HOST_REPO, configure_composed, names, selections

ROOT = Path(__file__).resolve().parents[1]


def run(*args, **kwargs):
    subprocess.run([str(arg) for arg in args], check=True, cwd=ROOT, **kwargs)


def compose(row, output, checkout, archive):
    """One canonical composition/signing path for public and candidate packages."""
    output, checkout, archive = map(lambda path: Path(path).resolve(), (output, checkout, archive))
    base_info = json.loads((output / 'BUILD-INFO.json').read_bytes())
    if os.environ.get('AMPLIFIER_REQUIRE_NOTARIZATION') != '1':
        raise ValueError('Full assembly uses the normal signed/notarized pipeline')
    if not base_info.get('notarizationRequired') or not base_info.get('diskImageNotarizationRequired'):
        raise ValueError('Build the qualified client before composing full downloads')
    actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    if actual != row['source']:
        raise ValueError('Canonical composer source changed')
    files = names(row['target'])
    with tempfile.TemporaryDirectory(prefix='amplifier-full-compose-') as temporary:
        # macOS spells its default temporary directory through /var -> /private/var.
        # The canonical installer intentionally rejects aliased staging parents.
        composed = Path(temporary).resolve() / 'composed'
        run(sys.executable, checkout / 'scripts/package_consumer_desktop.py',
            '--client', output / 'Amplifier.app', '--client-manifest', output / 'CLIENT-INFO.json',
            '--host-archive', archive, '--output', composed,
            '--target', row['target'], '--host-manifest-sha256', row['manifest_sha256'],
            '--host-archive-sha256', row['archive_sha256'])
        app = composed / 'Amplifier.app'
        metadata = configure_composed(app, base_info, row, os.environ['AMPLIFIER_UPDATE_PUBLIC_KEY'])
        archive = output / files['archive']
        run('bash', ROOT / 'sign-app.sh', app)
        run('ditto', '-c', '-k', '--keepParent', app, archive)
        run('bash', ROOT / 'notarize-app.sh', app, archive)
        run('bash', ROOT / 'scripts/package-dmg.sh', app, output / files['diskImage'])
        (output / files['metadata']).write_text(json.dumps(metadata, indent=2) + '\n')
        env = dict(os.environ, AMPLIFIER_UPDATE_FEED_URL=metadata['updateFeed'])
        run('bash', ROOT / 'scripts/generate-appcast.sh', archive, output / files['feed'], env=env)
    return metadata


def build(rows, output):
    rows = selections(rows)
    output = Path(output).resolve()
    base_info = json.loads((output / 'BUILD-INFO.json').read_bytes())
    if not rows:
        return
    if os.environ.get('AMPLIFIER_REQUIRE_NOTARIZATION') != '1':
        raise ValueError('Full release assembly uses the normal signed/notarized pipeline')
    if not base_info.get('notarizationRequired') or not base_info.get('diskImageNotarizationRequired'):
        raise ValueError('Build the qualified client before composing full downloads')
    for row in rows:
        with tempfile.TemporaryDirectory(prefix='amplifier-full-release-') as temporary:
            stage = Path(temporary)
            checkout, inputs = stage / 'unified', stage / 'inputs'
            inputs.mkdir()
            run('git', 'init', checkout)
            run('git', '-C', checkout, 'fetch', '--depth=1', 'https://github.com/' + HOST_REPO, row['source'])
            run('git', '-C', checkout, 'checkout', '--detach', 'FETCH_HEAD')
            actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
            if actual != row['source']:
                raise ValueError('Canonical composer source changed')
            run('gh', 'release', 'download', 'v' + row['version'], '--repo', HOST_REPO,
                '--pattern', row['asset_name'], '--dir', inputs)
            compose(row, output, checkout, inputs / row['asset_name'])
    # Publish the expanded selection only after every required channel completed.
    base_info['fullPackages'] = rows
    base_info['distribution'] = 'complete-installer-offer'
    base_info['minimumSystemVersion'] = plistlib.loads(
        (output / 'Amplifier.app/Contents/Info.plist').read_bytes())['LSMinimumSystemVersion']
    (output / 'BUILD-INFO.json').write_text(json.dumps(base_info, indent=2) + '\n')
    assets = ['Amplifier-macOS.zip', 'Amplifier-macOS.dmg']
    assets += [names(row['target'])[kind] for row in rows for kind in ('archive', 'diskImage')]
    with (output / 'SHA256SUMS').open('w') as stream:
        for name in assets:
            with (output / name).open('rb') as asset:
                stream.write(hashlib.file_digest(asset, 'sha256').hexdigest() + '  ' + name + '\n')
    run('bash', ROOT / 'scripts/generate-appcast.sh', '--complete-installer-offer', output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--selections', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist')
    args = parser.parse_args()
    build(json.loads(args.selections.read_bytes()), args.output)
