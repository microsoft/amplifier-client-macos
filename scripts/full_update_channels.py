"""Names and selection checks shared by the existing Mac release owner."""
from pathlib import Path
import base64
import hashlib
import json
import plistlib
import re
import zipfile

REPO = 'microsoft/amplifier-client-macos'
ROOT = 'https://github.com/' + REPO + '/releases'
HOST_REPO = 'microsoft/amplifier-unified'
TARGETS = ('darwin-aarch64', 'darwin-x86_64')


def names(target):
    if target not in TARGETS:
        raise ValueError('Select a supported Mac full-package target')
    stem = 'Amplifier-macOS-full-' + target
    return {'archive': stem + '.zip', 'diskImage': stem + '.dmg',
            'metadata': 'BUILD-INFO-full-' + target + '.json',
            'feed': 'appcast-full-' + target + '.xml'}


def feed_url(target):
    return ROOT + '/latest/download/' + names(target)['feed']


def host_selection(value):
    target = value.get('target')
    names(target)
    if (not re.fullmatch(r'\d+\.\d+\.\d+', str(value.get('version', '')))
            or not re.fullmatch(r'[a-f0-9]{40}', str(value.get('source', '')))
            or any(not re.fullmatch(r'[a-f0-9]{64}', str(value.get(key, '')))
                   for key in ('archive_sha256', 'manifest_sha256'))
            or value.get('asset_name') != f"amplifier-unified-{value.get('version')}-{target}.zip"):
        raise ValueError('Full package requires an exact canonical host selection')
    return {key: value[key] for key in ('target', 'version', 'source', 'archive_sha256',
                                      'manifest_sha256', 'asset_name')}


def selections(value):
    if not isinstance(value, list):
        raise ValueError('Full package selections must be a list')
    rows = [host_selection(row) for row in value]
    if len({row['target'] for row in rows}) != len(rows):
        raise ValueError('Duplicate full-package target')
    return rows


def preserve_channels(previous, current):
    """A latest-release redirect must never strand an existing full download."""
    old = {row['target']: row for row in selections(previous)}
    new = {row['target']: row for row in selections(current)}
    if old.keys() - new.keys():
        raise ValueError('This release would remove an existing full-package update channel')
    for target, row in old.items():
        if tuple(map(int, new[target]['version'].split('.'))) < tuple(map(int, row['version'].split('.'))):
            raise ValueError('This full package would downgrade its bundled host selection')


def configure_composed(app, base_info, selection, public_key):
    """Change only the composed copy, before the normal outer signing step."""
    selection = host_selection(selection)
    if len(base64.b64decode(public_key, validate=True)) != 32:
        raise ValueError('A full update requires the existing public Sparkle key')
    app = Path(app)
    host = app / 'Contents/Resources/Host'
    delivery = json.loads((host / 'delivery.json').read_bytes())
    if host_selection(delivery) != selection:
        raise ValueError('Composed delivery does not match the selected host')
    manifest = (host / 'host.manifest.json').read_bytes()
    if hashlib.sha256(manifest).hexdigest() != selection['manifest_sha256']:
        raise ValueError('Composed host manifest changed')
    bundle = json.loads(manifest)
    if any(bundle.get(key) != selection[key] for key in ('version', 'source', 'target')):
        raise ValueError('Composed host identity changed')
    signing = bundle.get('build_inputs', {}).get('signing', {})
    if (signing.get('kind') != 'macos-codesign' or signing.get('adHoc') is not False
            or not str(signing.get('identity', '')).startswith('Developer ID Application:')):
        raise ValueError('Public full packages require a Developer ID signed canonical host')
    with (host / 'host.zip').open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != selection['archive_sha256']:
            raise ValueError('Composed canonical host archive changed')
    info_path = app / 'Contents/Info.plist'
    info = plistlib.loads(info_path.read_bytes())
    if (info.get('CFBundleIdentifier') != 'com.microsoft.amplifier.macos'
            or str(info.get('CFBundleVersion')) != str(base_info['build'])
            or info.get('CFBundleShortVersionString') != base_info['version']):
        raise ValueError('Full package has a different client identity')
    info.update(SUFeedURL=feed_url(selection['target']), SUPublicEDKey=public_key,
                SURequireSignedFeed=True, SUVerifyUpdateBeforeExtraction=True,
                SUSendProfileInfo=False, SUAutomaticallyUpdate=False,
                AmplifierDistribution='full', AmplifierHostTarget=selection['target'])
    info_path.write_bytes(plistlib.dumps(info))
    metadata = dict(base_info, distribution='full', target=selection['target'],
                    updateFeed=feed_url(selection['target']), bundledHost=selection)
    metadata.pop('fullPackages', None)
    (app / 'Contents/Resources/BUILD-INFO.json').write_text(json.dumps(metadata, indent=2) + '\n')
    return metadata


def validate_archive(archive, metadata):
    """Check the signed producer's archived identity without extracting code."""
    selection = host_selection(metadata['bundledHost'])
    with zipfile.ZipFile(archive) as package:
        members = package.namelist()
        if len(members) != len(set(members)):
            raise ValueError('Full archive has duplicate entries')
        prefix = 'Amplifier.app/Contents/'
        info = plistlib.loads(package.read(prefix + 'Info.plist'))
        recorded = json.loads(package.read(prefix + 'Resources/BUILD-INFO.json'))
        delivery = json.loads(package.read(prefix + 'Resources/Host/delivery.json'))
        manifest = package.read(prefix + 'Resources/Host/host.manifest.json')
        if (recorded != metadata or host_selection(delivery) != selection
                or info.get('AmplifierDistribution') != 'full'
                or info.get('AmplifierHostTarget') != selection['target']
                or info.get('SUFeedURL') != feed_url(selection['target'])
                or info.get('CFBundleIdentifier') != metadata['bundleIdentifier']
                or str(info.get('CFBundleVersion')) != str(metadata['build'])
                or info.get('CFBundleShortVersionString') != metadata['version']
                or info.get('SURequireSignedFeed') is not True
                or info.get('SUVerifyUpdateBeforeExtraction') is not True
                or len(base64.b64decode(info.get('SUPublicEDKey', ''), validate=True)) != 32
                or hashlib.sha256(manifest).hexdigest() != selection['manifest_sha256']):
            raise ValueError('Full archive does not preserve its update channel and host selection')
        with package.open(prefix + 'Resources/Host/host.zip') as stream:
            if hashlib.file_digest(stream, 'sha256').hexdigest() != selection['archive_sha256']:
                raise ValueError('Full archive changed the canonical host payload')
