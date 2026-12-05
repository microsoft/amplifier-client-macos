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
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
IDENTIFIER = 'com.microsoft.amplifier.online-installer'
REMOVAL_IDENTIFIER = 'com.microsoft.amplifier.software-uninstaller'
REMOVAL_ASSET = 'Amplifier-Uninstaller.pkg'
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


def stage(root, *, executable, bootstrap, config, version, build, native_source, removal_resource=False):
    root = Path(root)
    if root.exists():
        raise ValueError('Installer staging already exists; preserve the previous attempt')
    if (not re.fullmatch(r'\d+\.\d+\.\d+', version) or not re.fullmatch(r'\d+', build)
            or not re.fullmatch('[a-f0-9]{40}', native_source)):
        raise ValueError('Use the selected native app version, build and exact source')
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
            'CFBundleVersion': build, 'LSMinimumSystemVersion': plistlib.loads((ROOT / 'Info.plist').read_bytes())['LSMinimumSystemVersion'], 'NSHighResolutionCapable': True,
            'AmplifierSoftwareRemovalAdmission': 'executable-flock-v1',
            'AmplifierRemovalSource': native_source}
    if removal_resource:
        info['AmplifierRemovalPackageResource'] = True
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


def removal_scripts(directory):
    """Run only the package's signed resource helper, outside deletion targets."""
    directory = Path(directory); directory.mkdir()
    postinstall = '''#!/bin/sh
set -eu
[ "$3" = / ] || exit 1
resources="$(/usr/bin/dirname "$0")"
exec "$resources/Amplifier Installer.app/Contents/MacOS/AmplifierPackageInstaller" remove-software
'''
    path = directory / 'postinstall'; path.write_text(postinstall); path.chmod(0o755)


def removal_component(directory, version, run):
    """Archive root-owned resources without changing installed or source files."""
    directory = Path(directory)
    if directory.name != 'removal-scripts' or directory.is_symlink() or directory.parent.is_symlink():
        raise ValueError('Use the newly staged private removal scripts tree')
    directory = directory.resolve(strict=True)
    parent, original = directory.parent.stat(), directory.lstat()
    if (not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid()
            or stat.S_IMODE(parent.st_mode) != 0o700
            or not stat.S_ISDIR(original.st_mode) or original.st_uid != os.getuid()
            or original.st_gid != parent.st_gid
            or {path.name for path in directory.iterdir()} != {'postinstall', APP}):
        raise ValueError('Use the newly staged private removal scripts tree')
    for path in [directory, *directory.rglob('*')]:
        value = path.lstat()
        if ((value.st_uid, value.st_gid) != (original.st_uid, original.st_gid)
                or not (stat.S_ISDIR(value.st_mode) or stat.S_ISREG(value.st_mode))
                or (stat.S_ISREG(value.st_mode) and value.st_nlink != 1)
                or stat.S_IMODE(value.st_mode) not in (0o600, 0o644, 0o700, 0o755)
                or (stat.S_ISDIR(value.st_mode) and stat.S_IMODE(value.st_mode) not in (0o700, 0o755))):
            raise ValueError('Removal script resources must be owned plain directories and single-link files')
    component = directory.parent / 'removal-component.pkg'
    if component.exists() or component.is_symlink():
        raise ValueError('Preserve the previous removal component')
    # pkgbuild documents --ownership for its payload, not Scripts. Normalize
    # only this private generated tree, whose original metadata is uniform.
    # Restore it even after a partial chown/pkgbuild failure so ordinary temp
    # cleanup never needs a privileged recursive delete.
    try:
        run('/usr/bin/sudo', '-n', '/usr/sbin/chown', '-R', '-P', '0:0', directory)
        # Keep a restrictive caller umask intact: root reads root-owned 0700
        # script directories; only this unsigned component uses root authority.
        run('/usr/bin/sudo', '-n', '/usr/bin/pkgbuild', '--nopayload', '--identifier', REMOVAL_IDENTIFIER,
            '--version', version, '--scripts', directory, component)
    finally:
        current = directory.lstat()
        if (current.st_dev, current.st_ino) != (original.st_dev, original.st_ino):
            raise ValueError('Removal scripts staging identity changed; preserve it for inspection')
        try:
            run('/usr/bin/sudo', '-n', '/usr/sbin/chown', '-R', '-P',
                f'{original.st_uid}:{original.st_gid}', directory)
        finally:
            # pkgbuild also creates its single component as root, including a
            # possible partial output on failure. Return that exact plain file
            # even if tree restoration failed, never through an output link.
            if component.exists() or component.is_symlink():
                value = component.lstat()
                if (not stat.S_ISREG(value.st_mode) or value.st_nlink != 1
                        or value.st_uid not in (0, original.st_uid)):
                    raise ValueError('Removal component output changed; preserve it for inspection')
                run('/usr/bin/sudo', '-n', '/usr/sbin/chown',
                    f'{original.st_uid}:{original.st_gid}', component)
    return component


def distribution(version, *, removal=False):
    app_info = plistlib.loads((ROOT / 'Info.plist').read_bytes())
    minimum = app_info['LSMinimumSystemVersion']
    if not isinstance(minimum, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){1,2}', minimum):
        raise ValueError('Use the native app minimum supported macOS version')
    document = ET.Element('installer-gui-script', {'minSpecVersion': '2'})
    title = 'Remove Amplifier' if removal else 'Amplifier'
    identifier = REMOVAL_IDENTIFIER if removal else IDENTIFIER
    ET.SubElement(document, 'title').text = title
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
    choice = ET.SubElement(document, 'choice', {'id': 'bootstrap', 'title': title, 'visible': 'false'})
    ET.SubElement(choice, 'pkg-ref', {'id': identifier})
    ET.SubElement(document, 'pkg-ref', {'id': identifier, 'version': version,
                                      'onConclusion': 'None'}).text = 'removal-component.pkg' if removal else 'component.pkg'
    # Let Apple Installer own normal app closure before replacement. Otherwise
    # opening the installed path can reuse an older running same-ID companion.
    if not removal:
        closing = ET.SubElement(document, 'pkg-ref', {'id': IDENTIFIER})
        applications = ET.SubElement(closing, 'must-close')
        ET.SubElement(applications, 'app', {'id': app_info['CFBundleIdentifier']})
    return ET.tostring(document, encoding='utf-8', xml_declaration=True)


def notarize(package, notary, profile, run):
    command = ['xcrun', 'notarytool', 'submit', str(package), '--keychain-profile', profile,
               '--wait', '--timeout', '20m', '--output-format', 'json']
    if os.environ.get('AMPLIFIER_SIGNING_KEYCHAIN'):
        command += ['--keychain', os.environ['AMPLIFIER_SIGNING_KEYCHAIN']]
    with notary.open('x') as output:
        status = subprocess.run(command, cwd=ROOT, stdout=output).returncode
    result = json.loads(notary.read_bytes())
    if (status or result.get('status') != 'Accepted'
            or not isinstance(result.get('id'), str) or not 0 < len(result['id']) <= 256):
        raise ValueError('Apple did not accept this exact package; preserve the submission result')
    run('xcrun', 'stapler', 'staple', package)
    run('xcrun', 'stapler', 'validate', package)
    run('spctl', '--assess', '--type', 'install', '--verbose=2', package)
    return result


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
    removal_package = args.output / REMOVAL_ASSET
    with tempfile.TemporaryDirectory(prefix='amplifier-online-package-') as temporary:
        temporary = Path(temporary)
        def helper(root, *, removal_resource=False):
            app = stage(root, executable=executable, bootstrap=args.bootstrap, config=config,
                        version=info['CFBundleShortVersionString'], build=info['CFBundleVersion'],
                        native_source=source, removal_resource=removal_resource)
            run(sys.executable, ROOT / 'scripts/package-app-icon.py', app, ROOT / 'Assets/Amplifier.icns')
            for name, notice_source in notices.items():
                destination = app / 'Contents/Resources/Python Notices' / name
                destination.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(notice_source, destination)
            return app

        # The no-payload package carries its own helper in script resources. It
        # runs outside the installed bundles, which are the fixed removal targets.
        # Compose it first so its helper cannot recursively contain this package.
        removal_script_dir = temporary / 'removal-scripts'; removal_scripts(removal_script_dir)
        removal_helper = helper(temporary / 'removal-root', removal_resource=True)
        resource_helper = removal_script_dir / APP
        shutil.move(removal_helper, resource_helper)
        run('codesign', '--force', '--options', 'runtime', '--timestamp', '--sign', application, resource_helper)
        run('codesign', '--verify', '--deep', '--strict', resource_helper)
        removal_component(removal_script_dir, info['CFBundleShortVersionString'], run)
        (temporary / 'RemovalDistribution.xml').write_bytes(distribution(info['CFBundleShortVersionString'], removal=True))
        removal_resources = temporary / 'removal-resources'; removal_resources.mkdir()
        (removal_resources / 'welcome.html').write_text('<html><head><meta charset="utf-8"></head><body><h1>Remove Amplifier</h1><p>This removes Amplifier and its Installer from this Mac for every account. Other accounts’ chats, settings, credentials, services and running work are kept.</p><p>Removal asks for confirmation and refuses while Amplifier or its Installer is in use. No other account’s apps are closed. Shared certificate trust is kept.</p></body></html>', encoding='utf-8')
        run('productbuild', '--distribution', temporary / 'RemovalDistribution.xml', '--resources', removal_resources,
            '--package-path', temporary, '--sign', installer, removal_package)
        run('pkgutil', '--check-signature', removal_package)
        removal_notary = notarize(removal_package, args.output / 'NOTARY-UNINSTALLER.json', profile, run)
        removal_asset = {'name': removal_package.name, 'sha256': digest(removal_package),
                         'size': removal_package.stat().st_size}

        app = helper(temporary / 'root')
        resources = app / 'Contents/Resources'
        shutil.copyfile(removal_package, resources / REMOVAL_ASSET)
        (resources / 'software-removal-package.json').write_text(json.dumps({
            'schemaVersion': 1, 'asset': REMOVAL_ASSET, 'sha256': removal_asset['sha256'],
            'size': removal_asset['size'], 'version': info['CFBundleShortVersionString'],
            'build': info['CFBundleVersion'], 'nativeSource': source}, indent=2) + '\n')
        (resources / REMOVAL_ASSET).chmod(0o644)
        (resources / 'software-removal-package.json').chmod(0o644)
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
    result = notarize(package, args.output / 'NOTARY.json', profile, run)
    receipt = {'schemaVersion': 1, 'kind': 'amplifier-online-installer-macos', 'nativeSource': source,
               'bootstrapSource': args.bootstrap_source, 'bootstrapSHA256': args.bootstrap_sha256,
               'pythonLockSHA256': digest(args.unified_checkout / 'packaging/consumer/python/lock.json'),
               'architectures': sorted(architectures),
               'workspaceApplication': '/Applications/Amplifier.app',
               'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
               'asset': {'name': package.name, 'sha256': digest(package), 'size': package.stat().st_size},
               'notaryRequest': result['id'], 'signed': True, 'notarized': True,
               'removalAsset': removal_asset, 'removalNotaryRequest': removal_notary['id'],
               'nativeInstallerTested': False, 'machineTrustTested': False, 'browserTested': False,
               'publicRelease': False}
    if selected_original_receipt is not None:
        receipt['bootstrapOriginal'] = selected_original_receipt
        receipt['bootstrapOriginalSHA256'] = digest(args.original_selection)
    (args.output / 'ONLINE-INSTALLER.json').write_text(json.dumps(receipt, indent=2) + '\n')


if __name__ == '__main__':
    main()
