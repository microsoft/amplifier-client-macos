"""Exercise real Apple package tooling, without installing or signing anything."""
import importlib.util
from pathlib import Path
import subprocess
import shutil
import plistlib
import hashlib
import sys
import tempfile

if sys.platform != 'darwin':
    raise SystemExit('The package tool check requires macOS')
spec = importlib.util.spec_from_file_location('online_installer', Path(__file__).with_name('package-online-installer.py'))
owner = importlib.util.module_from_spec(spec); spec.loader.exec_module(owner)
with tempfile.TemporaryDirectory(prefix='amplifier-package-tools-') as temporary:
    root = Path(temporary)
    owner.installer_scripts(root / 'scripts')
    # Package the actual compiled native app and Installer, without executing
    # their setup scripts or changing this runner's installation/trust.
    binaries = Path(subprocess.check_output(['swift', 'build', '-c', 'release', '--arch', 'arm64',
        '--arch', 'x86_64', '--show-bin-path'], text=True).strip())
    bootstrap = root / 'synthetic-bootstrap.pyz'; bootstrap.write_bytes(b'never executed')
    staging = root / 'payload'
    installer = owner.stage(staging, executable=binaries / 'AmplifierPackageInstaller',
        bootstrap=bootstrap, config={'fixture': 'never executed'}, version='0.0.0', build='0')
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
print('Native app and Installer package layout passed; no package installed, no trust changed, no signing claim.')
