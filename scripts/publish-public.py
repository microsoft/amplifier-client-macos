"""Publish verified native releases or an original paired-installer update offer."""
import base64
import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import shutil
import sys
import xml.etree.ElementTree as ET

from full_update_channels import TARGETS, feed_url, names, preserve_channels, selections, validate_archive

REPO = 'microsoft/amplifier-client-macos'
ROOT = 'https://github.com/' + REPO + '/releases'
FEED = ROOT + '/latest/download/appcast.xml'
ARCHIVE = 'Amplifier-macOS.zip'
DISK_IMAGE = 'Amplifier-macOS.dmg'
SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
PAIRED = 'paired-installer-offer'
COMPLETE = 'complete-installer-offer'
INSTALLER_REPO = 'microsoft/amplifier-unified'
INSTALLER_NAME = 'Amplifier-Installer.pkg'
REMOVAL_NAME = 'Amplifier-Uninstaller.pkg'
REMOVAL_NOTARY = 'NOTARY-UNINSTALLER.json'
PAIRED_RECEIPTS = ('ONLINE-INSTALLER.json', 'NOTARY.json', 'selected-original.json')


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def object_file(path):
    path = Path(path)
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 1024 * 1024:
        raise ValueError('Expected a bounded original release record')
    value = json.loads(path.read_bytes())
    if not isinstance(value, dict):
        raise ValueError('Expected a release record object')
    return value


def installer_original(run, attempt, artifact, revision):
    """Bind the one retained successful producer before its artifact is acquired."""
    if (not all(re.fullmatch('[1-9][0-9]*', str(value)) for value in (run, attempt, artifact))
            or not re.fullmatch('[a-f0-9]{40}', revision)):
        raise ValueError('Select an exact original installer run, attempt, artifact and source')
    result = json.loads(gh('api', f'repos/{REPO}/actions/runs/{run}/attempts/{attempt}'))
    asset = json.loads(gh('api', f'repos/{REPO}/actions/artifacts/{artifact}'))
    try:
        started, created, ended = (datetime.fromisoformat(value.replace('Z', '+00:00')) for value in
                                   (result['run_started_at'], asset['created_at'], result['updated_at']))
        inside_attempt = all(value.tzinfo is not None for value in (started, created, ended)) and started <= created <= ended
    except (KeyError, TypeError, ValueError, AttributeError):
        inside_attempt = False
    if (result.get('id') != int(run) or result.get('run_attempt') != int(attempt)
            or result.get('head_sha') != revision or result.get('status') != 'completed'
            or result.get('conclusion') != 'success' or result.get('event') != 'workflow_dispatch'
            or result.get('path') != '.github/workflows/online-installer-candidate.yml'
            or result.get('repository', {}).get('full_name') != REPO
            or asset.get('id') != int(artifact) or asset.get('expired') is not False
            or asset.get('name') != 'amplifier-online-installer-macos'
            or asset.get('workflow_run', {}).get('id') != int(run)
            or asset.get('workflow_run', {}).get('head_sha') != revision
            or not inside_attempt
            or not re.fullmatch('sha256:[a-f0-9]{64}', str(asset.get('digest', '')))):
        raise ValueError('The selected artifact is not the exact successful original installer')
    return {'repository': REPO, 'source': revision, 'runId': str(run), 'attempt': int(attempt),
            'workflow': result['path'], 'artifact': asset['name'], 'artifactId': int(artifact),
            'transportSha256': asset['digest'].removeprefix('sha256:')}


def paired_artifacts(receipt):
    return PAIRED_RECEIPTS + ((REMOVAL_NOTARY, REMOVAL_NAME) if 'removalAsset' in receipt else ())


def verified_package(path, asset):
    if (path.is_symlink() or not path.is_file() or path.stat().st_size != asset['size']
            or digest(path) != asset['sha256']):
        raise ValueError('The acquired original paired package bytes changed')


def removal_records(directory, receipt, *, required=False):
    """Old originals have no remover; new originals must retain the entire pair."""
    if not (required or 'removalAsset' in receipt or 'removalNotaryRequest' in receipt
            or any((directory / name).exists() or (directory / name).is_symlink()
                   for name in (REMOVAL_NOTARY, REMOVAL_NAME))):
        return None
    removal = receipt.get('removalAsset')
    notary = object_file(directory / REMOVAL_NOTARY)
    if (not isinstance(removal, dict) or set(removal) != {'name', 'size', 'sha256'}
            or removal.get('name') != REMOVAL_NAME
            or type(removal.get('size')) is not int or not 0 < removal['size'] <= 2_000_000_000
            or not re.fullmatch('[a-f0-9]{64}', str(removal.get('sha256', '')))
            or notary.get('status') != 'Accepted'
            or not isinstance(notary.get('id'), str) or not 0 < len(notary['id']) <= 256
            or notary['id'] != receipt.get('removalNotaryRequest')
            or notary['id'] == receipt.get('notaryRequest')):
        raise ValueError('The original Uninstaller and its accepted notarization must be bound together')
    verified_package(directory / REMOVAL_NAME, removal)
    return removal


def paired_records(directory, revision, version, build, *, require_removal=False):
    """The offer preserves the producer's app/helper and original bootstrap binding."""
    receipt = object_file(directory / 'ONLINE-INSTALLER.json')
    notary = object_file(directory / 'NOTARY.json')
    original = object_file(directory / 'selected-original.json')
    asset = receipt.get('asset', {})
    if (receipt.get('schemaVersion') != 1 or receipt.get('kind') != 'amplifier-online-installer-macos'
            or receipt.get('nativeSource') != revision or receipt.get('version') != version
            or str(receipt.get('build')) != str(build)
            or receipt.get('architectures') != ['arm64', 'x86_64']
            or receipt.get('workspaceApplication') != '/Applications/Amplifier.app'
            or receipt.get('signed') is not True or receipt.get('notarized') is not True
            or notary.get('status') != 'Accepted' or not notary.get('id')
            or notary.get('id') != receipt.get('notaryRequest')
            or receipt.get('bootstrapOriginal') != original
            or receipt.get('bootstrapOriginalSHA256') != digest(directory / 'selected-original.json')
            or original.get('source') != receipt.get('bootstrapSource')
            or original.get('bootstrapSHA256') != receipt.get('bootstrapSHA256')
            or original.get('kind') != 'amplifier-online-bootstrap-original'
            or original.get('producer', {}).get('repository') != INSTALLER_REPO
            or not re.fullmatch(r'\d+\.\d+\.\d+', str(original.get('version', '')))
            or not re.fullmatch('[a-f0-9]{40}', str(receipt.get('bootstrapSource', '')))
            or not re.fullmatch('[a-f0-9]{64}', str(receipt.get('bootstrapSHA256', '')))
            or asset.get('name') != INSTALLER_NAME or type(asset.get('size')) is not int
            or not 0 < asset['size'] <= 2_000_000_000
            or not re.fullmatch('[a-f0-9]{64}', str(asset.get('sha256', '')))):
        raise ValueError('The paired installer records do not bind this native release')
    removal_records(directory, receipt, required=require_removal)
    return receipt, original


def published_installer(receipt, original):
    """Reuse already-public bytes; GitHub's digest must equal the original package."""
    tag = 'v' + original['version']
    release = json.loads(gh('api', f'repos/{INSTALLER_REPO}/releases/tags/{tag}'))
    source = json.loads(gh('api', f'repos/{INSTALLER_REPO}/commits/{tag}'))
    matches = [row for row in release.get('assets', []) if row.get('name') == INSTALLER_NAME]
    url = f'https://github.com/{INSTALLER_REPO}/releases/download/{tag}/{INSTALLER_NAME}'
    if (release.get('draft') is not False or release.get('prerelease') is not False
            or release.get('tag_name') != tag or source.get('sha') != receipt['bootstrapSource']
            or len(matches) != 1 or matches[0].get('browser_download_url') != url
            or matches[0].get('digest') != 'sha256:' + receipt['asset']['sha256']
            or matches[0].get('size') != receipt['asset']['size']):
        raise ValueError('The paired installer is not published as its exact original bytes')
    return {'url': url, 'sha256': receipt['asset']['sha256'], 'size': receipt['asset']['size'],
            'releaseTag': tag, 'assetId': matches[0]['id']}


def prepare_paired(original_directory, output, revision, tag, producer):
    """Prepare an informational offer, without rebuilding or re-signing a package."""
    if not re.fullmatch('[a-f0-9]{40}', revision) or not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
        raise ValueError('Select the exact native source and stable version tag')
    native = plistlib.loads(subprocess.check_output(['git', 'show', revision + ':Info.plist']))
    version, build = native['CFBundleShortVersionString'], native['CFBundleVersion']
    if (tag != 'v' + version or producer.get('source') != revision
            or native.get('CFBundleIdentifier') != 'com.microsoft.amplifier.macos'):
        raise ValueError('The installer source and native release tag must agree')
    output.mkdir(parents=True, exist_ok=False)
    for name in PAIRED_RECEIPTS:
        source = original_directory / ('online-installer-evidence' if name == 'selected-original.json' else 'online-installer') / name
        object_file(source)
        shutil.copyfile(source, output / name)
    receipt = object_file(output / 'ONLINE-INSTALLER.json')
    removal_folder = original_directory / 'online-installer'
    if removal_records(removal_folder, receipt) is not None:
        for name in (REMOVAL_NOTARY, REMOVAL_NAME):
            shutil.copyfile(removal_folder / name, output / name)
    marker = native.get('AmplifierSoftwareRemovalAdmission')
    if marker not in (None, 'executable-flock-v1'):
        raise ValueError('The native removal admission protocol is not supported')
    receipt, original = paired_records(output, revision, version, build, require_removal=marker is not None)
    package = original_directory / 'online-installer' / INSTALLER_NAME
    verified_package(package, receipt['asset'])
    selected = published_installer(receipt, original)
    info = {'product': 'Amplifier for Mac', 'bundleIdentifier': native['CFBundleIdentifier'],
            'version': version, 'build': build, 'sourceRevision': revision,
            'architectures': ['arm64', 'x86_64'], 'notarizationRequired': True,
            'updateFeed': FEED, 'distribution': PAIRED, 'fullPackages': [],
            'minimumSystemVersion': native['LSMinimumSystemVersion'],
            'pairedInstaller': selected, 'originalProducer': producer}
    if 'removalAsset' in receipt:
        if marker != 'executable-flock-v1':
            raise ValueError('The removal package requires the matching native admission marker')
        info['softwareRemoval'] = {'url': ROOT + '/download/' + tag + '/' + REMOVAL_NAME,
                                   **receipt['removalAsset']}
    (output / 'BUILD-INFO.json').write_text(json.dumps(info, indent=2) + '\n')
    (output / 'SHA256SUMS').write_text(''.join(digest(output / name) + '  ' + name + '\n' for name in paired_artifacts(receipt)))
    return info


def informational_feed(directory):
    info = object_file(directory / 'BUILD-INFO.json')
    complete = info.get('distribution') == COMPLETE
    if complete:
        if ({row['target'] for row in selections(info.get('fullPackages'))} != set(TARGETS)
                or not re.fullmatch(r'\d+\.\d+(?:\.\d+)?', str(info.get('minimumSystemVersion', '')))):
            raise ValueError('The complete installer offer needs both Mac architectures')
    else:
        paired_records(directory, info['sourceRevision'], info['version'], info['build'])
    ET.register_namespace('sparkle', SPARKLE[1:-1])
    rss = ET.Element('rss', {'version': '2.0'})
    channel = ET.SubElement(rss, 'channel')
    ET.SubElement(channel, 'title').text = 'Amplifier for Mac'
    item = ET.SubElement(channel, 'item')
    ET.SubElement(item, 'title').text = 'Amplifier ' + info['version']
    ET.SubElement(item, SPARKLE + 'version').text = str(info['build'])
    ET.SubElement(item, SPARKLE + 'shortVersionString').text = info['version']
    ET.SubElement(item, SPARKLE + 'minimumSystemVersion').text = info['minimumSystemVersion']
    ET.SubElement(item, SPARKLE + 'informationalUpdate')
    ET.SubElement(item, 'link').text = (ROOT + '/tag/v' + info['version'] if complete
                                      else info['pairedInstaller']['url'])
    ET.SubElement(item, 'description').text = (
        'Download the complete Amplifier app for your Mac and install it once. '
        'Your chats and settings stay in place. The complete app then uses its normal update channel.'
        if complete else
        'Download the complete signed installer to update Amplifier and its setup helper together. '
        'Open the downloaded package and follow macOS Installer. Downloading does not install an update. '
        'The installer preserves your chats and settings and asks before changing this Mac’s service.')
    return ET.tostring(rss, encoding='utf-8', xml_declaration=True) + b'\n'


def validate_paired(directory, info, tag, revision):
    build = int(info['build'])
    receipt, original = paired_records(directory, revision, tag[1:], build, require_removal='softwareRemoval' in info)
    expected_url = (f'https://github.com/{INSTALLER_REPO}/releases/download/v{original["version"]}/'
                    + INSTALLER_NAME)
    selected = info.get('pairedInstaller', {})
    producer = info.get('originalProducer', {})
    if (build < 1 or info.get('product') != 'Amplifier for Mac'
            or info.get('bundleIdentifier') != 'com.microsoft.amplifier.macos'
            or info.get('notarizationRequired') is not True or info.get('updateFeed') != FEED
            or info.get('version') != tag[1:] or info.get('sourceRevision') != revision
            or info.get('architectures') != ['arm64', 'x86_64'] or info.get('fullPackages') != []
            or not re.fullmatch(r'\d+\.\d+(?:\.\d+)?', str(info.get('minimumSystemVersion', '')))
            or selected.get('url') != expected_url or selected.get('sha256') != receipt['asset']['sha256']
            or selected.get('size') != receipt['asset']['size']
            or selected.get('releaseTag') != 'v' + original['version']
            or type(selected.get('assetId')) is not int or selected['assetId'] < 1
            or producer.get('repository') != REPO or producer.get('source') != revision
            or producer.get('workflow') != '.github/workflows/online-installer-candidate.yml'
            or producer.get('artifact') != 'amplifier-online-installer-macos'
            or not all(re.fullmatch('[1-9][0-9]*', str(producer.get(key, '')))
                       for key in ('runId', 'attempt', 'artifactId'))
            or not re.fullmatch('[a-f0-9]{64}', str(producer.get('transportSha256', '')))):
        raise ValueError('The paired installer offer does not describe this exact release')
    expected_removal = ({'url': ROOT + '/download/' + tag + '/' + REMOVAL_NAME, **receipt['removalAsset']}
                        if 'removalAsset' in receipt else None)
    if info.get('softwareRemoval') != expected_removal or ('softwareRemoval' in info and expected_removal is None):
        raise ValueError('The removal download must bind the exact original package and native release')
    expected = {name: digest(directory / name) for name in paired_artifacts(receipt)}
    rows = [line.split() for line in (directory / 'SHA256SUMS').read_text().splitlines()]
    if len(rows) != len(expected) or any(len(row) != 2 for row in rows) or dict((row[1], row[0]) for row in rows) != expected:
        raise ValueError('Paired installer record checksum mismatch')
    root = ET.fromstring((directory / 'appcast.xml').read_bytes())
    items = root.findall('./channel/item')
    if len(items) != 1:
        raise ValueError('Expected exactly one paired installer offer')
    item = items[0]
    informational = item.findall(SPARKLE + 'informationalUpdate')
    if (root.findall('.//enclosure') or root.findall('.//' + SPARKLE + 'deltas')
            or len(informational) != 1 or informational[0].attrib or len(informational[0])
            or (informational[0].text or '').strip()
            or len(item.findall('link')) != 1 or item.findtext('link') != expected_url
            or any(len(item.findall(SPARKLE + name)) != 1
                   for name in ('version', 'shortVersionString', 'minimumSystemVersion'))
            or item.findtext(SPARKLE + 'version') != str(build)
            or item.findtext(SPARKLE + 'shortVersionString') != tag[1:]
            or item.findtext(SPARKLE + 'minimumSystemVersion') != info['minimumSystemVersion']):
        raise ValueError('The feed must offer the complete installer without automatic installation')
    return build


def validate(directory, tag, revision):
    if not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
        raise ValueError('Only stable version tags may enter the public update channel')
    info = json.loads((directory / 'BUILD-INFO.json').read_text())
    if info.get('distribution') == PAIRED:
        return validate_paired(directory, info, tag, revision)
    if (info.get('product') != 'Amplifier for Mac' or info.get('bundleIdentifier') != 'com.microsoft.amplifier.macos'
            or info.get('notarizationRequired') is not True or info.get('diskImageNotarizationRequired') is not True or info.get('updateFeed') != FEED
            or info.get('version') != tag[1:] or info.get('sourceRevision') != revision):
        raise ValueError('Expected the signed, notarized build for this source and public channel')
    build = int(info['build'])
    if build < 1:
        raise ValueError('Build number must be positive')
    full = selections(info.get('fullPackages', []))
    artifacts = [] if info.get('distribution') == COMPLETE else [ARCHIVE, DISK_IMAGE]
    artifacts += [names(row['target'])[key] for row in full for key in ('archive', 'diskImage')]
    expected = {}
    for name in artifacts:
        with (directory / name).open('rb') as stream:
            expected[name] = hashlib.file_digest(stream, 'sha256').hexdigest()
    rows = [line.split() for line in (directory / 'SHA256SUMS').read_text().splitlines()]
    if (len(rows) != len(expected) or any(len(row) != 2 for row in rows)
            or {row[1]: row[0] for row in rows} != expected):
        raise ValueError('Release checksum mismatch')
    feed = ET.fromstring((directory / 'appcast.xml').read_bytes())
    if info.get('distribution') == COMPLETE:
        # Old paired installs get a normal one-time download, never app-only
        # replacement. The complete app itself uses its existing target feed.
        expected = ET.fromstring(informational_feed(directory))
        if ET.tostring(feed) != ET.tostring(expected):
            raise ValueError('The complete installer offer must not install an app-only update')
    else:
        archive = directory / ARCHIVE
        enclosures = feed.findall('./channel/item/enclosure')
        if len(enclosures) != 1:
            raise ValueError('Expected exactly one update')
        enclosure = enclosures[0]
        if (enclosure.get('url') != ROOT + '/download/' + tag + '/' + ARCHIVE
                or int(enclosure.get('length', '0')) != archive.stat().st_size
                or int(feed.findtext('./channel/item/' + SPARKLE + 'version', '0')) != build
                or len(base64.b64decode(enclosure.get(SPARKLE + 'edSignature', ''), validate=True)) != 64):
            raise ValueError('Appcast does not describe this signed archive')
    for selection in full:
        target = selection['target']
        files = names(target)
        metadata = json.loads((directory / files['metadata']).read_bytes())
        if (metadata.get('distribution') != 'full' or metadata.get('target') != target
                or metadata.get('bundledHost') != selection or metadata.get('updateFeed') != feed_url(target)
                or any(metadata.get(key) != info[key] for key in ('product', 'bundleIdentifier', 'version', 'build',
                        'sourceRevision', 'notarizationRequired', 'diskImageNotarizationRequired'))):
            raise ValueError('Full update metadata does not describe this release and host selection')
        validate_archive(directory / files['archive'], metadata)
        full_feed = ET.fromstring((directory / files['feed']).read_bytes())
        enclosures = full_feed.findall('./channel/item/enclosure')
        if len(enclosures) != 1:
            raise ValueError('Expected exactly one full-package update')
        item = enclosures[0]
        if (item.get('url') != ROOT + '/download/' + tag + '/' + files['archive']
                or int(item.get('length', '0')) != (directory / files['archive']).stat().st_size
                or int(full_feed.findtext('./channel/item/' + SPARKLE + 'version', '0')) != build
                or len(base64.b64decode(item.get(SPARKLE + 'edSignature', ''), validate=True)) != 64):
            raise ValueError('Full appcast does not describe this signed full archive')
    # Cryptographic feed/archive verification happened in the macOS build job;
    # this publisher accepts only that run's artifact, never external input.
    return build


def gh(*args):
    return subprocess.check_output(['gh', *args], text=True)


def main():
    directory, notes = Path(sys.argv[1]), Path(sys.argv[2])
    tag = os.environ['RELEASE_TAG']
    build = validate(directory, tag, os.environ['SOURCE_REVISION'])
    if not os.environ.get('GH_TOKEN'):
        raise ValueError('A repository-scoped release credential is required')
    repo = json.loads(gh('api', 'repos/' + REPO))
    if repo['private']:
        raise ValueError('The release repository must be public')
    # The public source tag must already exist and identify this exact build.
    tag_commit = json.loads(gh('api', 'repos/' + REPO + '/commits/' + tag))
    if tag_commit['sha'] != os.environ['SOURCE_REVISION']:
        raise ValueError('The public source tag does not match the built revision')
    releases = json.loads(gh('api', 'repos/' + REPO + '/releases?per_page=100'))
    if any(row['tag_name'] == tag for row in releases):
        raise ValueError('Release already exists; never replace published update assets')
    if any(not row['draft'] and not row['prerelease'] for row in releases):
        latest = json.loads(gh('api', 'repos/' + REPO + '/releases/latest'))
        asset = next(row for row in latest['assets'] if row['name'] == 'BUILD-INFO.json')
        previous = json.loads(gh('api', asset['url'], '-H', 'Accept: application/octet-stream'))
        if int(previous['build']) >= build:
            raise ValueError('Refusing to move the public update channel backward')
        current = json.loads((directory / 'BUILD-INFO.json').read_bytes())
        preserve_channels(previous.get('fullPackages', []), current.get('fullPackages', []))
        if previous.get('distribution') in {PAIRED, COMPLETE} and current.get('distribution') not in {PAIRED, COMPLETE}:
            raise ValueError('An app-only update cannot replace the paired installer delivery')
    # Publish an explicit artifact allowlist; never signing logs or credentials.
    info = json.loads((directory / 'BUILD-INFO.json').read_bytes())
    if info.get('distribution') == PAIRED:
        receipt, original = paired_records(directory, os.environ['SOURCE_REVISION'], tag[1:], build)
        if published_installer(receipt, original) != info['pairedInstaller']:
            raise ValueError('The public paired installer changed before feed publication')
        artifacts = (*paired_artifacts(receipt), 'SHA256SUMS', 'BUILD-INFO.json', 'appcast.xml')
    elif info.get('distribution') == COMPLETE:
        artifacts = ('SHA256SUMS', 'BUILD-INFO.json', 'appcast.xml')
    else:
        artifacts = (ARCHIVE, DISK_IMAGE, 'SHA256SUMS', 'BUILD-INFO.json', 'appcast.xml')
    assets = [str(directory / name) for name in artifacts]
    assets += [str(directory / name) for row in selections(info.get('fullPackages', []))
               for name in names(row['target']).values()]
    gh('release', 'create', tag, *assets, '--repo', REPO, '--verify-tag',
       '--draft', '--title', 'Amplifier for Mac ' + tag[1:], '--notes-file', str(notes))
    # The latest-feed redirect switches only after all assets exist in the draft.
    gh('release', 'edit', tag, '--repo', REPO, '--draft=false', '--latest')


if __name__ == '__main__':
    if sys.argv[1:2] == ['check-paired-original']:
        parser = argparse.ArgumentParser()
        parser.add_argument('--run', required=True)
        parser.add_argument('--attempt', required=True)
        parser.add_argument('--artifact', required=True)
        parser.add_argument('--revision', required=True)
        parser.add_argument('--output', type=Path, required=True)
        args = parser.parse_args(sys.argv[2:])
        value = installer_original(args.run, args.attempt, args.artifact, args.revision)
        with args.output.open('x') as stream:
            json.dump(value, stream, indent=2); stream.write('\n')
    elif sys.argv[1:2] == ['prepare-paired']:
        parser = argparse.ArgumentParser()
        parser.add_argument('--original', type=Path, required=True)
        parser.add_argument('--producer', type=Path, required=True)
        parser.add_argument('--revision', required=True)
        parser.add_argument('--tag', required=True)
        parser.add_argument('--output', type=Path, required=True)
        args = parser.parse_args(sys.argv[2:])
        prepare_paired(args.original, args.output, args.revision, args.tag, object_file(args.producer))
    elif sys.argv[1:2] in (['write-paired-feed'], ['write-complete-feed']):
        directory = Path(sys.argv[2])
        with (directory / 'appcast.xml').open('wb' if sys.argv[1] == 'write-complete-feed' else 'xb') as stream:
            stream.write(informational_feed(directory))
    else:
        main()
