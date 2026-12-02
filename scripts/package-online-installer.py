"""Build a signed Apple package around exact Unified bootstrap inputs.

No release selection, latest download, PyPI resolution or unsigned fallback lives
here. The caller supplies the canonical bootstrap and maintained Python lock.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
IDENTIFIER = 'com.microsoft.amplifier.online-installer'
LOCATION = 'Library/Application Support/Amplifier Installer'
APP = 'Amplifier Installer.app'
TARGETS = {'darwin-aarch64', 'darwin-x86_64'}
BOOTSTRAP_REPOSITORY = 'microsoft/amplifier-unified'
BOOTSTRAP_WORKFLOW = 'windows-private-shell.yml'
BOOTSTRAP_ARTIFACT = 'online-bootstrap'


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def valid_hash(value):
    return isinstance(value, str) and re.fullmatch('[a-f0-9]{64}', value) is not None


def configuration(bootstrap, expected_hash, pins):
    bootstrap = Path(bootstrap)
    if (bootstrap.is_symlink() or not bootstrap.is_file() or bootstrap.stat().st_size > 8_388_608
            or not valid_hash(expected_hash) or digest(bootstrap) != expected_hash):
        raise ValueError('Select the exact recorded canonical bootstrap bytes')
    if not isinstance(pins, dict) or set(pins) != TARGETS:
        raise ValueError('Select both canonical bare-Python targets')
    for target, pin in pins.items():
        if not isinstance(pin, dict) or set(pin) != {'url', 'sha256', 'size', 'executable'}:
            raise ValueError(f'Invalid bare-Python fields for {target}')
        url = urlsplit(pin['url'])
        if (url.scheme != 'https' or not url.hostname or url.username or url.password or url.fragment
                or not valid_hash(pin['sha256']) or type(pin['size']) is not int
                or not 0 < pin['size'] <= 200_000_000 or pin['executable'] != 'python/bin/python3.13'):
            raise ValueError(f'Invalid bare-Python selection for {target}')
    return {'schemaVersion': 1, 'bootstrapSHA256': expected_hash, 'python': pins}


def shared_module(checkout, source, name):
    """Load an existing canonical owner only from the selected clean source."""
    checkout = Path(checkout).resolve()
    selected = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    if (not re.fullmatch('[a-f0-9]{40}', source) or selected != source
            or subprocess.check_output(['git', '-C', str(checkout), 'status', '--porcelain', '--untracked-files=no'])):
        raise ValueError('Select the clean exact Unified bootstrap source')
    spec = importlib.util.spec_from_file_location('canonical_' + name, checkout / 'scripts' / (name + '.py'))
    shared = importlib.util.module_from_spec(spec); spec.loader.exec_module(shared)
    return shared


def shared_inputs(checkout, bootstrap, expected_hash, source):
    """Use the canonical builder/lock; this adapter owns no dependency pins."""
    checkout = Path(checkout).resolve()
    shared = shared_module(checkout, source, 'package_consumer_bootstrap')
    metadata = shared.bootstrap(bootstrap, expected_hash)
    if metadata.get('source') != source:
        raise ValueError('The bootstrap was built from another Unified source')
    pins, notices = {}, {}
    for target in sorted(TARGETS):
        asset = shared.python_asset(target, root=checkout)
        pins[target] = {key: asset[key] for key in ('url', 'sha256', 'size')}
        pins[target]['executable'] = 'python/' + asset['executable']
        if not asset['notices']:
            raise ValueError('The Python selection has no license notices')
        for name, expected in asset['notices'].items():
            if Path(name).name != name:
                raise ValueError('The Python notice name is not a single file')
            path = checkout / 'packaging/consumer/python/notices' / shared.TARGETS[target] / name
            if path.is_symlink() or digest(path) != expected:
                raise ValueError('The original Python notice bytes changed')
            notices[f'{target}/{name}'] = path
    return configuration(bootstrap, expected_hash, pins), notices


def select_original(*, checkout, source, checksum, run, attempt, artifact, output):
    """Acquire an original through Unified's existing artifact reader, never build it."""
    if (not valid_hash(checksum) or not re.fullmatch('[1-9][0-9]*', run)
            or type(attempt) is not int or attempt < 1 or type(artifact) is not int or artifact < 1):
        raise ValueError('Select the exact original bootstrap hash, run, attempt and artifact')
    handoff = shared_module(checkout, source, 'consumer_release_handoff')
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=False)
    folder = output / 'artifact'
    proof = handoff.Github().artifact(BOOTSTRAP_REPOSITORY,
        {'runId': run, 'attempt': attempt, 'source': source},
        workflows=[BOOTSTRAP_WORKFLOW], name=BOOTSTRAP_ARTIFACT, destination=folder)
    if proof['artifactId'] != artifact:
        raise ValueError('The selected original bootstrap artifact changed')
    bootstrap = folder / 'online-bootstrap/amplifier-unified-bootstrap.pyz'
    original_receipt = folder / 'online-bootstrap/bootstrap-receipt.json'
    if (original_receipt.is_symlink() or not original_receipt.is_file()
            or original_receipt.stat().st_size > 1024 * 1024):
        raise ValueError('The original bootstrap receipt is missing or unsafe')
    receipt = json.loads(original_receipt.read_bytes())
    if (not isinstance(receipt, dict) or receipt.get('sha256') != checksum or receipt.get('source') != source
            or not isinstance(receipt.get('version'), str) or not re.fullmatch(r'\d+\.\d+\.\d+', receipt['version'])):
        raise ValueError('The original bootstrap receipt does not bind the selected bytes and source')
    # The receipt's temporary producer path is evidence, never a path to execute.
    shared = shared_module(checkout, source, 'package_consumer_bootstrap')
    metadata = shared.bootstrap(bootstrap, checksum)
    if metadata.get('source') != source or metadata.get('version') != receipt['version']:
        raise ValueError('The original bootstrap inventory and receipt disagree')
    shared_inputs(checkout, bootstrap, checksum, source)
    selection = {'schemaVersion': 1, 'kind': 'amplifier-online-bootstrap-original',
                 'producer': proof, 'source': source, 'version': receipt['version'],
                 'bootstrapSHA256': checksum, 'bootstrapReceiptSHA256': digest(original_receipt)}
    path = output / 'selection.json'
    path.write_text(json.dumps(selection, indent=2) + '\n')
    return bootstrap, path


def selected_original(path, *, source, checksum):
    """Carry the already validated original acquisition into the signed receipt."""
    path = Path(path)
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 1024 * 1024:
        raise ValueError('Select the retained original bootstrap acquisition receipt')
    value = json.loads(path.read_bytes())
    producer = value.get('producer', {}) if isinstance(value, dict) else {}
    if (not isinstance(value, dict) or value.get('schemaVersion') != 1
            or value.get('kind') != 'amplifier-online-bootstrap-original'
            or value.get('source') != source or value.get('bootstrapSHA256') != checksum
            or producer.get('repository') != BOOTSTRAP_REPOSITORY or producer.get('source') != source
            or producer.get('workflow') != '.github/workflows/' + BOOTSTRAP_WORKFLOW
            or producer.get('artifact') != BOOTSTRAP_ARTIFACT
            or not valid_hash(value.get('bootstrapReceiptSHA256'))
            or not valid_hash(producer.get('transportSha256'))):
        raise ValueError('The original bootstrap acquisition does not match the package inputs')
    return value


def stage(root, *, executable, bootstrap, config, version, build):
    root = Path(root)
    if root.exists():
        raise ValueError('Installer staging already exists; preserve the previous attempt')
    if not re.fullmatch(r'\d+\.\d+\.\d+', version) or not re.fullmatch(r'\d+', build):
        raise ValueError('Use the selected native app version and build')
    app = root / LOCATION / APP
    binary = app / 'Contents/MacOS/AmplifierPackageInstaller'
    resources = app / 'Contents/Resources'
    binary.parent.mkdir(parents=True); resources.mkdir()
    shutil.copyfile(executable, binary); binary.chmod(0o755)
    shutil.copyfile(bootstrap, resources / 'amplifier-unified-bootstrap.pyz')
    shutil.copyfile(ROOT / 'Assets/Amplifier.icns', resources / 'Amplifier.icns')
    shutil.copyfile(ROOT / 'LICENSE', resources / 'Amplifier-Icon-LICENSE.txt')
    shutil.copyfile(ROOT / 'Assets/README.md', resources / 'Amplifier-Icon-Source.md')
    (resources / 'bootstrap.json').write_text(json.dumps(config, sort_keys=True, indent=2) + '\n')
    info = {'CFBundleIdentifier': IDENTIFIER, 'CFBundleName': 'Amplifier Installer',
            'CFBundleDisplayName': 'Amplifier Installer', 'CFBundleExecutable': binary.name,
            'CFBundleIconFile': 'Amplifier.icns',
            'CFBundlePackageType': 'APPL', 'CFBundleShortVersionString': version,
            'CFBundleVersion': build, 'LSMinimumSystemVersion': plistlib.loads((ROOT / 'Info.plist').read_bytes())['LSMinimumSystemVersion'], 'NSHighResolutionCapable': True}
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    for path in root.rglob('*'):
        if path.is_dir():
            path.chmod(0o755)
        elif path != binary:
            path.chmod(0o644)
    return app


def package_components(root, bundles):
    return plistlib.dumps([
        {'RootRelativeBundlePath': str(Path(value).relative_to(root)),
         'BundleIsRelocatable': False, 'BundleHasStrictIdentifier': True,
         'BundleOverwriteAction': 'upgrade'} for value in bundles
    ])

def installer_scripts(directory):
    directory = Path(directory); directory.mkdir()
    preflight = '''#!/bin/sh
set -eu
[ "$3" = / ] || { echo 'Install Amplifier on the running Mac.' >&2; exit 1; }
owner='/Library/Application Support/Amplifier Installer'
if [ -e "$owner" ] || [ -L "$owner" ]; then
  [ ! -L "$owner" ] && [ -d "$owner" ] || exit 1
  [ "$(/usr/bin/stat -f '%u:%Lp' "$owner")" = '0:755' ] || exit 1
fi
'''
    postinstall = '''#!/bin/sh
set -eu
[ "$3" = / ] || exit 1
exec '/Library/Application Support/Amplifier Installer/Amplifier Installer.app/Contents/MacOS/AmplifierPackageInstaller' install
'''
    for name, text in [('preinstall', preflight), ('postinstall', postinstall)]:
        path = directory / name; path.write_text(text); path.chmod(0o755)


def distribution(version):
    app_info = plistlib.loads((ROOT / 'Info.plist').read_bytes())
    minimum = app_info['LSMinimumSystemVersion']
    if not isinstance(minimum, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){1,2}', minimum):
        raise ValueError('Use the native app minimum supported macOS version')
    document = ET.Element('installer-gui-script', {'minSpecVersion': '2'})
    ET.SubElement(document, 'title').text = 'Amplifier'
    ET.SubElement(document, 'options', {'customize': 'never', 'require-scripts': 'true',
                                       'rootVolumeOnly': 'true', 'hostArchitectures': 'arm64,x86_64'})
    ET.SubElement(document, 'domains', {'enable_anywhere': 'false', 'enable_currentUserHome': 'false',
                                      'enable_localSystem': 'true'})
    volume = ET.SubElement(document, 'volume-check', {'script': 'true'})
    allowed = ET.SubElement(volume, 'allowed-os-versions')
    ET.SubElement(allowed, 'os-version', {'min': minimum})
    ET.SubElement(document, 'welcome', {'file': 'welcome.html', 'mime-type': 'text/html'})
    outline = ET.SubElement(document, 'choices-outline')
    ET.SubElement(outline, 'line', {'choice': 'bootstrap'})
    choice = ET.SubElement(document, 'choice', {'id': 'bootstrap', 'title': 'Amplifier', 'visible': 'false'})
    ET.SubElement(choice, 'pkg-ref', {'id': IDENTIFIER})
    ET.SubElement(document, 'pkg-ref', {'id': IDENTIFIER, 'version': version,
                                      'onConclusion': 'None'}).text = 'component.pkg'
    # Let Apple Installer own normal app closure before replacement. Otherwise
    # opening the installed path can reuse an older running same-ID companion.
    closing = ET.SubElement(document, 'pkg-ref', {'id': IDENTIFIER})
    applications = ET.SubElement(closing, 'must-close')
    ET.SubElement(applications, 'app', {'id': app_info['CFBundleIdentifier']})
    return ET.tostring(document, encoding='utf-8', xml_declaration=True)


def signing(environment):
    application = environment.get('AMPLIFIER_SIGNING_IDENTITY', '')
    installer = environment.get('AMPLIFIER_INSTALLER_SIGNING_IDENTITY', '')
    profile = environment.get('AMPLIFIER_NOTARY_PROFILE', '')
    if not application.startswith('Developer ID Application:') or not installer.startswith('Developer ID Installer:') or not profile:
        raise ValueError('A signed package requires Application and Installer Developer IDs and notarization')
    team = re.compile(r'\(([A-Z0-9]{10})\)$')
    left, right = team.search(application), team.search(installer)
    if not left or not right or left.group(1) != right.group(1):
        raise ValueError('The application and Installer identities must belong to the same team')
    return application, installer, profile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if sys.argv[1:2] == ['select-original']:
        parser.add_argument('--unified-checkout', type=Path, required=True)
        parser.add_argument('--bootstrap-source', required=True)
        parser.add_argument('--bootstrap-sha256', required=True)
        parser.add_argument('--original-run', required=True)
        parser.add_argument('--original-attempt', type=int, required=True)
        parser.add_argument('--original-artifact', type=int, required=True)
        parser.add_argument('--output', type=Path, required=True)
        args = parser.parse_args(sys.argv[2:])
        bootstrap, selection = select_original(checkout=args.unified_checkout, source=args.bootstrap_source,
            checksum=args.bootstrap_sha256, run=args.original_run, attempt=args.original_attempt,
            artifact=args.original_artifact, output=args.output)
        if os.environ.get('GITHUB_OUTPUT'):
            with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
                output.write(f'bootstrap={bootstrap}\nselection={selection}\n')
        print(json.dumps({'bootstrap': str(bootstrap), 'selection': str(selection)}))
        return
    parser.add_argument('--bootstrap', type=Path, required=True)
    parser.add_argument('--bootstrap-sha256', required=True)
    parser.add_argument('--bootstrap-source', required=True)
    parser.add_argument('--unified-checkout', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--original-selection', type=Path)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.error('Build Apple Installer packages on macOS')
    if not re.fullmatch('[a-f0-9]{40}', args.bootstrap_source):
        parser.error('Select the exact canonical bootstrap source')
    config, notices = shared_inputs(args.unified_checkout, args.bootstrap, args.bootstrap_sha256, args.bootstrap_source)
    selected_original_receipt = (selected_original(args.original_selection, source=args.bootstrap_source,
                                                  checksum=args.bootstrap_sha256) if args.original_selection else None)
    application, installer, profile = signing(os.environ)
    desktop_spec = importlib.util.spec_from_file_location('online_desktop_staging', ROOT / 'scripts/stage-desktop-app.py')
    desktop = importlib.util.module_from_spec(desktop_spec); desktop_spec.loader.exec_module(desktop)
    desktop.validate_updates(os.environ, required=True)
    if args.output.exists():
        parser.error('Output already exists; do not replace an earlier package')
    source = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    if subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=no'], cwd=ROOT):
        parser.error('Build from a clean committed native source')
    info = plistlib.loads((ROOT / 'Info.plist').read_bytes())
    def run(*command):
        subprocess.run([str(value) for value in command], cwd=ROOT, check=True)
    run('swift', 'build', '-c', 'release', '--arch', 'arm64', '--arch', 'x86_64')
    binaries = Path(subprocess.check_output(['swift', 'build', '-c', 'release', '--arch', 'arm64', '--arch', 'x86_64', '--show-bin-path'], cwd=ROOT, text=True).strip())
    executable = binaries / 'AmplifierPackageInstaller'
    architectures = subprocess.check_output(['lipo', '-archs', executable], text=True).split()
    if set(architectures) != {'arm64', 'x86_64'} or set(subprocess.check_output(
            ['lipo', '-archs', binaries / 'Amplifier'], text=True).split()) != {'arm64', 'x86_64'}:
        raise ValueError('The installer and workspace must support both Mac architectures')
    args.output.mkdir(parents=True)
    package = args.output / 'Amplifier-Installer.pkg'
    with tempfile.TemporaryDirectory(prefix='amplifier-online-package-') as temporary:
        temporary = Path(temporary)
        app = stage(temporary / 'root', executable=executable, bootstrap=args.bootstrap, config=config,
                    version=info['CFBundleShortVersionString'], build=info['CFBundleVersion'])
        run(sys.executable, ROOT / 'scripts/package-app-icon.py', app, ROOT / 'Assets/Amplifier.icns')
        for name, notice_source in notices.items():
            destination = app / 'Contents/Resources/Python Notices' / name
            destination.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(notice_source, destination)
        run('codesign', '--force', '--options', 'runtime', '--timestamp', '--sign', application, app)
        run('codesign', '--verify', '--deep', '--strict', app)
        workspace = temporary / 'root/Applications/Amplifier.app'
        run(sys.executable, ROOT / 'scripts/stage-desktop-app.py', '--require-updates', '--app', workspace,
            '--binaries', binaries, '--framework',
            ROOT / '.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework')
        run('bash', ROOT / 'sign-app.sh', workspace)
        # Both bundles have fixed product-owned locations. Apple Installer must
        # not relocate the app into an old download or another user's folder.
        components = temporary / 'components.plist'
        components.write_bytes(package_components(temporary / 'root', [app, workspace]))
        scripts = temporary / 'scripts'; installer_scripts(scripts)
        run('pkgbuild', '--root', temporary / 'root', '--identifier', IDENTIFIER,
            '--version', info['CFBundleShortVersionString'], '--ownership', 'recommended', '--install-location', '/',
            '--scripts', scripts, '--component-plist', components, temporary / 'component.pkg')
        (temporary / 'Distribution.xml').write_bytes(distribution(info['CFBundleShortVersionString']))
        resources = temporary / 'resources'; resources.mkdir()
        (resources / 'welcome.html').write_text('<html><head><meta charset="utf-8"></head><body><h1>Amplifier</h1><p>Set up or repair Amplifier for the signed-in account. Chats, settings, private keys and the sign-in service remain with that account.</p><p>Internet access is required. Recommended is the default for a new installation; repair keeps the existing channel and update preferences unless you choose otherwise.</p><p>Administrator approval allows this installation’s constrained local certificate for all users of this Mac. Confirm the intended account before setup.</p></body></html>', encoding='utf-8')
        run('productbuild', '--distribution', temporary / 'Distribution.xml', '--resources', resources,
            '--package-path', temporary, '--sign', installer, package)
        run('pkgutil', '--check-signature', package)
    notary = args.output / 'NOTARY.json'
    command = ['xcrun', 'notarytool', 'submit', str(package), '--keychain-profile', profile,
               '--wait', '--timeout', '20m', '--output-format', 'json']
    if os.environ.get('AMPLIFIER_SIGNING_KEYCHAIN'):
        command += ['--keychain', os.environ['AMPLIFIER_SIGNING_KEYCHAIN']]
    with notary.open('w') as output:
        status = subprocess.run(command, cwd=ROOT, stdout=output).returncode
    result = json.loads(notary.read_bytes())
    if status or result.get('status') != 'Accepted':
        raise ValueError('Apple did not accept this exact package; preserve the submission result')
    run('xcrun', 'stapler', 'staple', package)
    run('xcrun', 'stapler', 'validate', package)
    run('spctl', '--assess', '--type', 'install', '--verbose=2', package)
    receipt = {'schemaVersion': 1, 'kind': 'amplifier-online-installer-macos', 'nativeSource': source,
               'bootstrapSource': args.bootstrap_source, 'bootstrapSHA256': args.bootstrap_sha256,
               'pythonLockSHA256': digest(args.unified_checkout / 'packaging/consumer/python/lock.json'),
               'architectures': sorted(architectures),
               'workspaceApplication': '/Applications/Amplifier.app',
               'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
               'asset': {'name': package.name, 'sha256': digest(package), 'size': package.stat().st_size},
               'notaryRequest': result['id'], 'signed': True, 'notarized': True,
               'nativeInstallerTested': False, 'machineTrustTested': False, 'browserTested': False,
               'publicRelease': False}
    if selected_original_receipt is not None:
        receipt['bootstrapOriginal'] = selected_original_receipt
        receipt['bootstrapOriginalSHA256'] = digest(args.original_selection)
    (args.output / 'ONLINE-INSTALLER.json').write_text(json.dumps(receipt, indent=2) + '\n')


if __name__ == '__main__':
    main()
