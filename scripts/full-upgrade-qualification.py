"""Exercise Sparkle's real installer against an owned signed full-app baseline.

This uses Sparkle's supported external-bundle CLI, not a replacement updater.
It does not claim menu interaction, live host adoption or an actual user profile.
"""
import argparse
import functools
import hashlib
import http.server
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import threading
import time

from full_update_channels import feed_url, names, validate_archive

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def baseline_metadata(app):
    """The fixture changes version only; full channel and payload stay intact."""
    info_path = app / 'Contents/Info.plist'
    info = plistlib.loads(info_path.read_bytes())
    if info.get('AmplifierDistribution') != 'full' or info.get('SUFeedURL') != feed_url(info.get('AmplifierHostTarget')):
        raise ValueError('An exact full-package channel is required')
    info.update(CFBundleShortVersionString='0.0.0', CFBundleVersion='0',
                SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False)
    info_path.write_bytes(plistlib.dumps(info))
    path = app / 'Contents/Resources/BUILD-INFO.json'
    metadata = json.loads(path.read_bytes())
    metadata.update(version='0.0.0', build='0', qualificationOnly=True)
    path.write_text(json.dumps(metadata, indent=2) + '\n')


def verify_installed(app, metadata):
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    recorded = json.loads((app / 'Contents/Resources/BUILD-INFO.json').read_bytes())
    if (recorded != metadata or str(info.get('CFBundleVersion')) != str(metadata['build'])
            or info.get('CFBundleShortVersionString') != metadata['version']
            or info.get('AmplifierDistribution') != 'full'
            or info.get('AmplifierHostTarget') != metadata['target']
            or info.get('SUFeedURL') != feed_url(metadata['target'])):
        raise ValueError('Sparkle did not install the complete selected client/channel')
    host = app / 'Contents/Resources/Host'
    if (digest(host / 'host.zip') != metadata['bundledHost']['archive_sha256']
            or digest(host / 'host.manifest.json') != metadata['bundledHost']['manifest_sha256']):
        raise ValueError('The installed full app lost its exact canonical host payload')


def upstream_direct_definitions(configuration):
    """Use the pinned owner's Objective-C ABI definitions, not empty stubs."""
    lines = configuration.read_text().splitlines()
    selected = [line.split('=', 1)[1].split() for line in lines
                if line.startswith('GCC_PREPROCESSOR_DEFINITIONS_COMMON =')]
    expected = {'SPU_OBJC_DIRECT=__attribute__((objc_direct))',
                'SPU_OBJC_DIRECT_MEMBERS=__attribute__((objc_direct_members))'}
    values = [value for row in selected for value in row if value.startswith('SPU_OBJC_DIRECT')]
    if len(selected) != 1 or len(values) != 2 or set(values) != expected:
        raise ValueError('The pinned Sparkle Objective-C build definitions need review')
    return ['-D' + value for value in values]


def build_updater_cli(root, run):
    """The pinned binary release omits the CLI; build its unchanged owner source."""
    lock = json.loads((ROOT / 'Package.resolved').read_bytes())
    pin = next(row for row in lock['pins'] if row['identity'] == 'sparkle')
    sources = [path for path in (ROOT / '.build/checkouts').iterdir() if path.name.lower() == 'sparkle']
    if len(sources) != 1 or pin['state']['version'] != '2.10.0':
        raise ValueError('Qualification requires the exact reviewed Sparkle source selection')
    source = sources[0]
    revision = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
    if revision != pin['state']['revision']:
        raise ValueError('Sparkle CLI source differs from the app dependency lock')
    subprocess.run(['git', '-C', str(source), 'diff', '--exit-code', 'HEAD', '--', 'sparkle-cli',
                    'Configurations/ConfigCommon.xcconfig'], check=True,
                   capture_output=True)
    configuration = source / 'Configurations/ConfigCommon.xcconfig'
    definitions = upstream_direct_definitions(configuration)
    original_framework = ROOT / '.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework'
    app = root / 'tools/sparkle.app'
    binary = app / 'Contents/MacOS/sparkle'
    binary.parent.mkdir(parents=True)
    frameworks = app / 'Contents/Frameworks'; frameworks.mkdir()
    run(['ditto', original_framework, frameworks / 'Sparkle.framework'], 'sparkle-framework-copy')
    files = [source / 'sparkle-cli' / name for name in ('main.m', 'SPUCommandLineDriver.m', 'SPUCommandLineUserDriver.m')]
    run(['xcrun', 'clang', '-fobjc-arc', '-fblocks', '-mmacosx-version-min=13.0', *definitions, '-F', frameworks,
         '-framework', 'Sparkle', '-framework', 'Cocoa', '-Wl,-rpath,@executable_path/../Frameworks',
         *files, '-o', binary], 'sparkle-cli-build')
    info = plistlib.loads((source / 'sparkle-cli/Info.plist').read_bytes())
    info.update(CFBundleExecutable='sparkle', CFBundleIdentifier='com.microsoft.amplifier.qualification.sparkle',
                CFBundleName='Sparkle qualification', CFBundleShortVersionString='2.10.0', CFBundleVersion='1',
                LSMinimumSystemVersion='13.0', LSUIElement=True)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    run(['codesign', '--force', '--sign', '-', app], 'sparkle-cli-sign')
    return binary, {'source': revision, 'version': pin['state']['version'],
                    'files': {path.name: digest(path) for path in files},
                    'configurationSha256': digest(configuration), 'compileDefinitions': definitions,
                    'frameworkSha256': digest(original_framework / 'Versions/B/Sparkle'),
                    'executableSha256': digest(binary), 'qualificationOnly': True}


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *_):
        pass


def qualify(target, output):
    if os.environ.get('GITHUB_ACTIONS') != 'true' or os.environ.get('RUNNER_OS') != 'macOS':
        raise ValueError('Run this fixture only on a disposable hosted Mac runner')
    root = Path(output).resolve()
    if not root.is_relative_to(Path(os.environ['RUNNER_TEMP']).resolve()) or root.exists():
        raise ValueError('Use a new task-owned directory under RUNNER_TEMP')
    if os.environ.get('AMPLIFIER_REQUIRE_NOTARIZATION') != '1':
        raise ValueError('The signed qualification uses the existing notary owner')
    files = names(target)
    archive = ROOT / 'dist' / files['archive']
    metadata = json.loads((ROOT / 'dist' / files['metadata']).read_bytes())
    validate_archive(archive, metadata)
    root.mkdir(parents=True)
    baseline, feed = root / 'baseline', root / 'feed'
    baseline.mkdir(); feed.mkdir()
    app = baseline / 'Amplifier.app'
    receipt = {'schema_version': 1, 'qualificationOnly': True, 'ok': False,
               'driver': 'Sparkle 2.10.0 supported external-bundle CLI',
               'target': target, 'candidate': metadata, 'candidateArchiveSha256': digest(archive),
               'hostInstalledOrChanged': False, 'menuInteractionTested': False}
    server = None
    thread = None
    started = time.monotonic()
    def run(command, name, *, input=None, timeout=1200):
        value = subprocess.run([str(v) for v in command], cwd=ROOT, input=input,
                               capture_output=True, timeout=timeout, check=False)
        (root / (name + '.log')).write_bytes((value.stdout + value.stderr)[-65536:])
        receipt[name] = {'exitCode': value.returncode}
        if value.returncode:
            raise ValueError(name + ' failed; inspect the retained bounded fixture log')
        return value
    try:
        cli, cli_receipt = build_updater_cli(root, run)
        receipt['updaterTool'] = cli_receipt
        run(['ditto', '-x', '-k', archive, baseline], 'extract')
        baseline_metadata(app)
        # Sparkle's external-bundle CLI reads this local identity; the fixture
        # is never launched or distributed. Only the final candidate needs an
        # archive and Apple notarization. sign-app also verifies the signature.
        receipt['baseline'] = {
            'scope': 'local-only-non-distribution',
            'sourceArchiveSha256': receipt['candidateArchiveSha256'],
            'changedFiles': {name: digest(app / name) for name in
                             ('Contents/Info.plist', 'Contents/Resources/BUILD-INFO.json')}}
        run(['bash', 'sign-app.sh', app], 'baseline-sign')
        shutil.copyfile(archive, feed / files['archive'])
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(QuietHandler, directory=str(feed)))
        server.daemon_threads = True
        origin = f'http://127.0.0.1:{server.server_address[1]}/'
        seed = os.environ['AMPLIFIER_SPARKLE_PRIVATE_KEY'].encode()
        run([ROOT / '.build/artifacts/sparkle/Sparkle/bin/generate_appcast', '--ed-key-file', '-',
             '--maximum-deltas', '0', '--download-url-prefix', origin, '-o', feed / 'appcast.xml', feed],
            'feed-generate', input=seed)
        run([ROOT / '.build/artifacts/sparkle/Sparkle/bin/sign_update', '--verify', '--ed-key-file', '-',
             feed / 'appcast.xml'], 'feed-verify', input=seed)
        if digest(feed / files['archive']) != receipt['candidateArchiveSha256']:
            raise ValueError('Qualification changed the selected full update archive')
        thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
        run([cli, app, '--check-immediately', '--feed-url', origin + 'appcast.xml',
             '--user-agent-name', 'Amplifier-owned-full-upgrade-qualification', '--verbose'],
            'sparkle-install', timeout=600)
        verify_installed(app, metadata)
        run(['codesign', '--verify', '--deep', '--strict', app], 'installed-signature')
        run(['spctl', '--assess', '--type', 'execute', '--verbose=2', app], 'installed-assessment')
        receipt.update(ok=True, fullChannelPreserved=True, hostPayloadPreserved=True,
                       fromBuild='0', toBuild=str(metadata['build']),
                       feedSha256=digest(feed / 'appcast.xml'))
    except Exception as exc:
        receipt['error'] = str(exc)
        raise
    finally:
        if server:
            if thread is not None:
                server.shutdown()
            server.server_close()
        # No shared application, service, keychain or account is owned here.
        if baseline.exists():
            shutil.rmtree(baseline)
        if (root / 'tools').exists():
            shutil.rmtree(root / 'tools')
        receipt['cleanup'] = {'baselineRemoved': not baseline.exists(), 'updaterToolRemoved': not (root / 'tools').exists(),
                              'listenerClosed': server is None or server.fileno() == -1}
        receipt['elapsedSeconds'] = round(time.monotonic() - started, 3)
        (root / 'QUALIFICATION.json').write_text(json.dumps(receipt, indent=2) + '\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    qualify(args.target, args.output)
