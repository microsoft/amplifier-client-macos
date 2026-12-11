"""Select released standalone host inputs for the existing signed Mac pipeline."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from full_update_channels import HOST_REPO, REPO, TARGETS, host_selection, preserve_channels, selections


def gh(*args):
    return subprocess.check_output(['gh', *args])


def published_host(tag, target):
    if not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
        raise ValueError('Select an existing stable Unified release tag')
    release = json.loads(gh('api', f'repos/{HOST_REPO}/releases/tags/{tag}'))
    if release.get('draft') or release.get('prerelease'):
        raise ValueError('Full public downloads require a published stable host')
    source = json.loads(gh('api', f'repos/{HOST_REPO}/commits/{tag}'))['sha']
    stem = f'amplifier-unified-{tag[1:]}-{target}'
    assets = {row['name']: row for row in release['assets']}
    required = (stem + '.zip', stem + '.manifest.json')
    if any(name not in assets for name in required):
        raise ValueError('The selected Unified release has no complete standalone host for ' + target)
    digests = {}
    for name in required:
        value = assets[name].get('digest')
        if not isinstance(value, str) or not re.fullmatch(r'sha256:[a-f0-9]{64}', value):
            raise ValueError('The published host asset needs its exact GitHub SHA256 digest')
        digests[name] = value.removeprefix('sha256:')
    manifest = gh('api', assets[stem + '.manifest.json']['url'], '-H', 'Accept: application/octet-stream')
    if digests[stem + '.manifest.json'] != hashlib.sha256(manifest).hexdigest():
        raise ValueError('Host release manifest does not match its published asset digest')
    value = json.loads(manifest)
    signing = value.get('build_inputs', {}).get('signing', {})
    if (value.get('product') != 'amplifier-unified' or value.get('version') != tag[1:]
            or value.get('source') != source or value.get('target') != target
            or signing.get('adHoc') is not False
            or not str(signing.get('identity', '')).startswith('Developer ID Application:')):
        raise ValueError('Select the exact released Developer ID host payload')
    return host_selection(dict(value, asset_name=stem + '.zip', archive_sha256=digests[stem + '.zip'],
                               manifest_sha256=digests[stem + '.manifest.json']))


def select(requested, previous):
    old = selections(previous)
    desired = [(requested, target) for target in TARGETS] if requested else [
        ('v' + row['version'], row['target']) for row in old]
    selected = [published_host(tag, target) for tag, target in desired]
    preserve_channels(old, selected)
    # A rerun must not accept replacement assets under an existing release tag.
    if not requested and selected != old:
        raise ValueError('The previously published host selection changed')
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host-tag', default='')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    released = json.loads(gh('api', f'repos/{REPO}/releases?per_page=100'))
    previous = []
    if any(not row['draft'] and not row['prerelease'] for row in released):
        latest = json.loads(gh('api', f'repos/{REPO}/releases/latest'))
        asset = next(row for row in latest['assets'] if row['name'] == 'BUILD-INFO.json')
        previous = json.loads(gh('api', asset['url'], '-H', 'Accept: application/octet-stream')).get('fullPackages', [])
    value = select(args.host_tag, previous)
    args.output.write_text(json.dumps(value, indent=2) + '\n')
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as stream:
            stream.write('full_hosts=' + json.dumps(value) + '\n')


if __name__ == '__main__':
    main()
