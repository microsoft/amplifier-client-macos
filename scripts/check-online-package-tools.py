"""Exercise real Apple package tooling, without installing or signing anything."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile

if sys.platform != 'darwin':
    raise SystemExit('The package tool check requires macOS')
spec = importlib.util.spec_from_file_location('online_installer', Path(__file__).with_name('package-online-installer.py'))
owner = importlib.util.module_from_spec(spec); spec.loader.exec_module(owner)
with tempfile.TemporaryDirectory(prefix='amplifier-package-tools-') as temporary:
    root = Path(temporary)
    owner.installer_scripts(root / 'scripts')
    # A nopayload fixture exercises the same script and Distribution parser.
    # Its scripts are packaged, never executed; it is not a consumer candidate.
    subprocess.run(['pkgbuild', '--nopayload', '--identifier', owner.IDENTIFIER,
                    '--version', '0.0.0', '--scripts', str(root / 'scripts'), str(root / 'component.pkg')], check=True)
    (root / 'Distribution.xml').write_bytes(owner.distribution('0.0.0'))
    resources = root / 'resources'; resources.mkdir()
    (resources / 'welcome.html').write_text('<html><body>Package tooling fixture only.</body></html>')
    subprocess.run(['productbuild', '--distribution', str(root / 'Distribution.xml'),
                    '--resources', str(resources), '--package-path', str(root), str(root / 'fixture.pkg')], check=True)
    subprocess.run(['pkgutil', '--expand', str(root / 'fixture.pkg'), str(root / 'expanded')], check=True)
    assert (root / 'expanded/Distribution').is_file()
print('Apple package tool smoke passed; no package installed, no trust changed, no signing claim.')
