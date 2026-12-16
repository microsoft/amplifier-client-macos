"""Copy original signed full-Mac feeds into the installed apps' channel URLs.

Remote inputs are bound to GitHub Release asset digests. Offline inputs require
SHA256SUMS entries for both XML files. Parsing never rewrites the signed bytes;
Sparkle's signing/qualification owner and installed verifier retain crypto checks.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET


REPO = 'microsoft/amplifier-client-macos'
TARGET_REPO = 'microsoft/amplifier-unified'
CHANNELS = ('experimental', 'preview', 'recommended')
TARGETS = ('darwin-aarch64', 'darwin-x86_64')
FEEDS = tuple(f'appcast-full-{target}.xml' for target in TARGETS)
SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
SIGNATURE = re.compile(
    rb'<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/=]+)\nlength: ([0-9]+)\n-->\n?\Z')


def version(tag):
    if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', tag):
        raise ValueError('Select a stable release tag, such as v0.1.28')
    return tag[1:]


def channels(value):
    selected = value.split(',')
    if not selected or len(set(selected)) != len(selected) or any(c not in CHANNELS for c in selected):
        raise argparse.ArgumentTypeError('Select distinct channels from ' + ','.join(CHANNELS))
    return selected


def repository(value):
    if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', value):
        raise argparse.ArgumentTypeError('Expected a GitHub owner/repository')
    return value


def verify_feed(data, expected_digest, tag, name, repo=REPO):
    """Return the build only after digest, identity and signature-block checks."""
    release_version = version(tag)
    if (not isinstance(expected_digest, str) or not re.fullmatch(r'sha256:[a-f0-9]{64}', expected_digest)
            or 'sha256:' + hashlib.sha256(data).hexdigest() != expected_digest):
        raise ValueError(f'{name}: SHA-256 digest mismatch or missing digest')
    signature = SIGNATURE.search(data)
    if (data.count(b'<!-- sparkle-signatures:') != 1 or signature is None
            or int(signature[2]) != signature.start()
            or len(base64.b64decode(signature[1], validate=True)) != 64):
        raise ValueError(f'{name}: missing or damaged sparkle-signatures block')
    root = ET.fromstring(data)
    items = root.findall('./channel/item')
    if len(items) != 1:
        raise ValueError(f'{name}: expected one full-app update')
    item = items[0]
    build = item.findtext(SPARKLE + 'version', '')
    if (len(item.findall(SPARKLE + 'shortVersionString')) != 1
            or item.findtext(SPARKLE + 'shortVersionString') != release_version
            or len(item.findall(SPARKLE + 'version')) != 1
            or not re.fullmatch('[1-9][0-9]*', build)):
        raise ValueError(f'{name}: release version/build does not match {tag}')
    target = TARGETS[FEEDS.index(name)]
    enclosure = item.findall('enclosure')
    expected_urls = {
        f'https://github.com/{repo}/releases/download/{tag}/Amplifier-macOS-full-{target}.zip',
        f'https://github.com/{repo}/releases/download/{tag}/Amplifier-macOS-thin.zip',
    }
    if len(enclosure) != 1 or enclosure[0].get('url') not in expected_urls:
        raise ValueError(f'{name}: archive must match this release and architecture')
    return int(build)


def gh(*args):
    return subprocess.check_output(['gh', *args])


def load_feeds(tag, repo=REPO, local_dir=None):
    version(tag)
    if local_dir is None:
        release = json.loads(gh('api', f'repos/{repo}/releases/tags/{tag}'))
        if (release.get('tag_name') != tag or release.get('draft') is not False
                or release.get('prerelease') is not False):
            raise ValueError('Expected the exact published stable release')
        rows = release.get('assets', [])
        feeds = {}
        for name in FEEDS:
            matches = [asset for asset in rows if asset.get('name') == name]
            if len(matches) != 1 or type(matches[0].get('id')) is not int or matches[0]['id'] < 1:
                raise ValueError(f'{name}: expected one published asset')
            asset = matches[0]
            data = gh('api', f'repos/{repo}/releases/assets/{asset["id"]}',
                      '-H', 'Accept: application/octet-stream')
            verify_feed(data, asset.get('digest', ''), tag, name, repo)
            feeds[name] = data
    else:
        directory = Path(local_dir)
        checksums = {}
        for line in (directory / 'SHA256SUMS').read_text().splitlines():
            fields = line.split()
            if len(fields) != 2 or not re.fullmatch('[a-f0-9]{64}', fields[0]):
                raise ValueError('Expected SHA256SUMS with SHA-256 and filename columns')
            if fields[1] in checksums:
                raise ValueError('Duplicate SHA256SUMS filename')
            checksums[fields[1]] = fields[0]
        feeds = {}
        for name in FEEDS:
            path = directory / name
            if path.is_symlink() or not path.is_file():
                raise ValueError(f'{name}: expected an original regular file')
            data = path.read_bytes()
            verify_feed(data, 'sha256:' + checksums.get(name, ''), tag, name, repo)
            feeds[name] = data
    builds = {ET.fromstring(data).findtext('./channel/item/' + SPARKLE + 'version') for data in feeds.values()}
    if len(builds) != 1:
        raise ValueError('Both architectures must have the same native build')
    return feeds


def git(*args, cwd=None, binary=False):
    # Supply GitHub credentials only for this process, never in the URL, clone's
    # config or logs. Local bare repositories use the same path in unit tests.
    return subprocess.check_output(
        ['git', '-c', 'credential.helper=', '-c', 'credential.helper=!gh auth git-credential', *args],
        cwd=cwd, text=not binary)


def publish(feeds, tag, target, branch='release-channels', selected_channels=CHANNELS):
    """One fresh shallow clone, one commit and a non-forced push; no retry."""
    release_version = version(tag)
    if set(feeds) != set(FEEDS):
        raise ValueError('Both full-Mac feeds are required')
    channels(','.join(selected_channels))
    git('check-ref-format', '--branch', branch)
    with tempfile.TemporaryDirectory(prefix='amplifier-mac-feeds-') as temporary:
        checkout = Path(temporary) / 'channels'
        git('clone', '--depth', '1', '--single-branch', '--branch', branch, '--', target, str(checkout))
        paths = []
        for channel in selected_channels:
            folder = checkout / 'macos' / channel
            if any(path.is_symlink() for path in (checkout / 'macos', folder)):
                raise ValueError('Channel directories must not be symlinks')
            for name, data in feeds.items():
                path = folder / name
                if path.is_symlink():
                    raise ValueError('Channel feeds must not be symlinks')
                if path.exists() and path.read_bytes() != data:
                    previous = ET.fromstring(path.read_bytes()).findtext('./channel/item/' + SPARKLE + 'version', '')
                    incoming = ET.fromstring(data).findtext('./channel/item/' + SPARKLE + 'version', '')
                    if not previous.isdigit() or int(previous) >= int(incoming):
                        raise ValueError(f'{channel}/{name}: refusing a backward or changed same-build feed')
                folder.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)  # Never serialize XML or normalize newlines.
                if path.read_bytes() != data:
                    raise ValueError('Copied feed bytes changed')
                paths.append(str(path.relative_to(checkout)))
        git('add', '--', *paths, cwd=checkout)
        for channel in selected_channels:
            for name, data in feeds.items():
                if git('show', f':macos/{channel}/{name}', cwd=checkout, binary=True) != data:
                    raise ValueError('Git filters changed signed feed bytes; nothing was published')
        if not git('diff', '--cached', '--name-only', cwd=checkout).strip():
            print('Signed Mac feeds are already up to date; no commit or push.')
            return False
        git('-c', 'user.name=github-actions[bot]',
            '-c', 'user.email=41898282+github-actions[bot]@users.noreply.github.com',
            'commit', '-m', f'Publish signed Mac {release_version} update feeds', cwd=checkout)
        git('push', 'origin', f'HEAD:refs/heads/{branch}', cwd=checkout)
        head = git('rev-parse', 'HEAD', cwd=checkout).strip()
        observed = git('ls-remote', 'origin', f'refs/heads/{branch}', cwd=checkout).split()
        if not observed or observed[0] != head:
            raise ValueError('Push returned but the target branch no longer matches; inspect before retrying')
        print(f'Published signed Mac {release_version} feeds to {",".join(selected_channels)} ({head}).')
        return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--tag', required=True)
    parser.add_argument('--channels', type=channels, default=list(CHANNELS))
    parser.add_argument('--repo', type=repository, default=REPO)
    parser.add_argument('--target-repo', type=repository, default=TARGET_REPO)
    parser.add_argument('--target-branch', default='release-channels')
    parser.add_argument('--local-dir', type=Path, help='Original feeds and SHA256SUMS (must include both XML digests)')
    parser.add_argument('--dry-run', action='store_true', help='Validate inputs only; do not clone, commit or push')
    args = parser.parse_args()
    feeds = load_feeds(args.tag, args.repo, args.local_dir)
    if args.dry_run:
        print(f'Validated both original signed Mac {version(args.tag)} feeds; no publication requested.')
        return
    publish(feeds, args.tag, f'https://github.com/{args.target_repo}.git',
            args.target_branch, args.channels)


if __name__ == '__main__':
    main()