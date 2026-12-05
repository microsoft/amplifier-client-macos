"""Exercise real Apple package tooling, without installing or signing anything."""
import importlib.util
from pathlib import Path
import subprocess
import shutil
import plistlib
import hashlib
import os
import sys
import tempfile

if sys.platform != 'darwin':
    raise SystemExit('The package tool check requires macOS')
spec = importlib.util.spec_from_file_location('online_installer', Path(__file__).with_name('package-online-installer.py'))
owner = importlib.util.module_from_spec(spec); spec.loader.exec_module(owner)
with tempfile.TemporaryDirectory(prefix='amplifier-package-tools-') as temporary:
    root = Path(temporary)
    # Required known-process cases use real root authority. The separate ambient
    # scan reports unknown/refusal honestly; runner-wide absence is not assumed.
    scan = root / 'shared-software-root-scan'
    subprocess.run(['clang', '-I', str(owner.ROOT / 'Sources/HostProcess/include'),
                    str(owner.ROOT / 'Sources/HostProcess/HostProcess.c'),
                    str(owner.ROOT / 'Checks/SoftwareUse/main.c'), '-o', str(scan)], check=True)
    if os.environ.get('GITHUB_ACTIONS') == 'true' and os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted':
        subprocess.run(['sudo', '-n', '/usr/bin/env', '-i', 'GITHUB_ACTIONS=true',
                        'RUNNER_ENVIRONMENT=github-hosted', str(scan)], check=True)
    else:
        print('Root process scan not run: this is not the ordinary disposable hosted check.')
    owner.installer_scripts(root / 'scripts')
    # Package the actual compiled native app and Installer, without executing
    # their setup scripts or changing this runner's installation/trust.
    binaries = Path(subprocess.check_output(['swift', 'build', '-c', 'release', '--arch', 'arm64',
        '--arch', 'x86_64', '--show-bin-path'], text=True).strip())
    native_source = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=owner.ROOT, text=True).strip()
    bootstrap = root / 'synthetic-bootstrap.pyz'; bootstrap.write_bytes(b'never executed')
    staging = root / 'payload'
    installer = owner.stage(staging, executable=binaries / 'AmplifierPackageInstaller',
        bootstrap=bootstrap, config={'fixture': 'never executed'}, version='0.0.0', build='0', native_source=native_source)
    workspace = staging / 'Applications/Amplifier.app'
    shutil.copytree(owner.ROOT / 'dist/Amplifier.app', workspace, symlinks=True)
    components = root / 'components.plist'
    components.write_bytes(owner.package_components(staging, [installer, workspace]))
    subprocess.run(['pkgbuild', '--root', str(staging), '--identifier', owner.IDENTIFIER,
                    '--version', '0.0.0', '--ownership', 'recommended', '--install-location', '/',
                    '--scripts', str(root / 'scripts'), '--component-plist', str(components),
                    str(root / 'component.pkg')], check=True)
    (root / 'Distribution.xml').write_bytes(owner.distribution('0.0.0'))
    resources = root / 'resources'; resources.mkdir()
    (resources / 'welcome.html').write_text('<html><body>Package tooling fixture only.</body></html>')
    subprocess.run(['productbuild', '--distribution', str(root / 'Distribution.xml'),
                    '--resources', str(resources), '--package-path', str(root), str(root / 'fixture.pkg')], check=True)
    subprocess.run(['pkgutil', '--expand-full', str(root / 'fixture.pkg'), str(root / 'expanded')], check=True)
    assert (root / 'expanded/Distribution').is_file()
    extracted = root / 'expanded/component.pkg/Payload'
    for bundle, executable in [(installer, 'AmplifierPackageInstaller'), (workspace, 'Amplifier')]:
        original = bundle / 'Contents/MacOS' / executable
        copied = extracted / bundle.relative_to(staging) / 'Contents/MacOS' / executable
        assert hashlib.sha256(copied.read_bytes()).digest() == hashlib.sha256(original.read_bytes()).digest()
    installed_info = plistlib.loads((extracted / 'Applications/Amplifier.app/Contents/Info.plist').read_bytes())
    assert installed_info['CFBundleIdentifier'] == 'com.microsoft.amplifier.macos'
    assert (extracted / 'Applications/Amplifier.app/Contents/Frameworks/Sparkle.framework').is_dir()
    # The same compiled helper is a script resource of the no-payload remover.
    # Expand it without executing any package script or changing shared software.
    removal_scripts = root / 'removal-scripts'; owner.removal_scripts(removal_scripts)
    removal_helper = owner.stage(root / 'removal-payload', executable=binaries / 'AmplifierPackageInstaller',
        bootstrap=bootstrap, config={'fixture': 'never executed'}, version='0.0.0', build='0',
        native_source=native_source, removal_resource=True)
    shutil.move(removal_helper, removal_scripts / owner.APP)
    subprocess.run(['pkgbuild', '--nopayload', '--identifier', owner.REMOVAL_IDENTIFIER,
                    '--version', '0.0.0', '--scripts', str(removal_scripts),
                    str(root / 'removal-component.pkg')], check=True)
    (root / 'RemovalDistribution.xml').write_bytes(owner.distribution('0.0.0', removal=True))
    subprocess.run(['productbuild', '--distribution', str(root / 'RemovalDistribution.xml'),
                    '--resources', str(resources), '--package-path', str(root), str(root / 'removal-fixture.pkg')], check=True)
    subprocess.run(['pkgutil', '--expand-full', str(root / 'removal-fixture.pkg'), str(root / 'removal-expanded')], check=True)
    removal_component = root / 'removal-expanded/removal-component.pkg'
    payload = removal_component / 'Payload'
    assert not payload.exists() or (payload.is_dir() and not any(payload.iterdir()))
    copied_helper = removal_component / 'Scripts' / owner.APP
    copied_executable = copied_helper / 'Contents/MacOS/AmplifierPackageInstaller'
    assert hashlib.sha256(copied_executable.read_bytes()).digest() == hashlib.sha256(
        (binaries / 'AmplifierPackageInstaller').read_bytes()).digest()
    removal_info = plistlib.loads((copied_helper / 'Contents/Info.plist').read_bytes())
    assert removal_info['AmplifierRemovalPackageResource'] is True
    assert removal_info['AmplifierRemovalSource'] == native_source
    assert removal_info['AmplifierSoftwareRemovalAdmission'] == 'executable-flock-v1'
    assert not (copied_helper / 'Contents/Resources' / owner.REMOVAL_ASSET).exists()
    assert (removal_component / 'Scripts/postinstall').read_bytes() == (removal_scripts / 'postinstall').read_bytes()
print('Native app, Installer and no-payload Uninstaller layouts passed; no package installed, no trust changed, no signing claim.')
