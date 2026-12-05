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
    owner.removal_component(removal_scripts, '0.0.0',
                            lambda *command: subprocess.run([str(value) for value in command], check=True))
    (root / 'RemovalDistribution.xml').write_bytes(owner.distribution('0.0.0', removal=True))
    subprocess.run(['productbuild', '--distribution', str(root / 'RemovalDistribution.xml'),
                    '--resources', str(resources), '--package-path', str(root), str(root / 'removal-fixture.pkg')], check=True)
    # A non-root expansion cannot establish archived ownership. Root expansion
    # restores that metadata but executes no scripts and installs no payload.
    expanded = root / 'removal-expanded'
    try:
        subprocess.run(['/usr/bin/sudo', '-n', '/usr/sbin/pkgutil', '--expand-full',
                        str(root / 'removal-fixture.pkg'), str(expanded)], check=True)
        # A restrictive builder umask can leave archived directories 0700.
        # Inspect metadata before restoration, without widening those modes.
        subprocess.run(['/usr/bin/sudo', '-n', sys.executable, '-I', '-S', '-c', '''
from pathlib import Path
import stat
import sys
scripts = Path(sys.argv[1]) / 'removal-component.pkg/Scripts'
entries = [scripts, *scripts.rglob('*')]
for path in entries:
    value = path.lstat()
    assert value.st_uid == 0 and value.st_gid == 0, 'Archived removal resources are not root:wheel'
    assert stat.S_ISDIR(value.st_mode) or stat.S_ISREG(value.st_mode)
    assert not value.st_mode & 0o022, 'Archived removal resources are writable by other accounts'
    assert not stat.S_ISREG(value.st_mode) or value.st_nlink == 1
print(f'Archived Uninstaller ownership passed for {len(entries)} entries.')
''', str(expanded)], check=True)
    finally:
        if expanded.exists():
            subprocess.run(['/usr/bin/sudo', '-n', '/usr/sbin/chown', '-R', '-P',
                            f'{os.getuid()}:{os.getgid()}', str(expanded)], check=True)
    removal_component = expanded / 'removal-component.pkg'
    payload = removal_component / 'Payload'
    assert not payload.exists() or (payload.is_dir() and not any(payload.iterdir()))
    scripts = removal_component / 'Scripts'
    copied_helper = scripts / owner.APP
    copied_executable = copied_helper / 'Contents/MacOS/AmplifierPackageInstaller'
    assert hashlib.sha256(copied_executable.read_bytes()).digest() == hashlib.sha256(
        (binaries / 'AmplifierPackageInstaller').read_bytes()).digest()
    removal_info = plistlib.loads((copied_helper / 'Contents/Info.plist').read_bytes())
    assert removal_info['AmplifierRemovalPackageResource'] is True
    assert removal_info['AmplifierRemovalSource'] == native_source
    assert removal_info['AmplifierSoftwareRemovalAdmission'] == 'executable-flock-v1'
    assert not (copied_helper / 'Contents/Resources' / owner.REMOVAL_ASSET).exists()
    assert (scripts / 'postinstall').read_bytes() == (removal_scripts / 'postinstall').read_bytes()
print('Native app, Installer and root-owned no-payload Uninstaller layouts passed; no package installed, no trust changed, no signing claim.')
