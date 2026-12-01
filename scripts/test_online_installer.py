import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

SPEC = importlib.util.spec_from_file_location('online_installer', Path(__file__).with_name('package-online-installer.py'))
MODULE = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(MODULE)


class OnlineInstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='amplifier-online-package-test-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bootstrap = self.root / 'bootstrap.pyz'; self.bootstrap.write_bytes(b'synthetic canonical bootstrap')
        self.checksum = MODULE.digest(self.bootstrap)
        self.pins = {target: {'url': 'https://example.com/immutable-python.tar.gz', 'sha256': 'a' * 64,
                             'size': 1234, 'executable': 'python/bin/python3.13'} for target in MODULE.TARGETS}

    def test_pin_validation_requires_exact_bootstrap_and_both_architectures(self):
        result = MODULE.configuration(self.bootstrap, self.checksum, self.pins)
        self.assertEqual(result['python'], self.pins)
        self.assertEqual(result['bootstrapSHA256'], self.checksum)
        for checksum, pins in [('f' * 64, self.pins), (self.checksum, {'darwin-aarch64': self.pins['darwin-aarch64']})]:
            with self.subTest(checksum=checksum, pins=tuple(pins)), self.assertRaises(ValueError):
                MODULE.configuration(self.bootstrap, checksum, pins)

    def test_pins_refuse_credentials_downgrade_bad_bounds_and_executable_escape(self):
        changes = [{'url': 'http://example.com/python'}, {'url': 'https://name:password@example.com/python'},
                   {'url': 'https://example.com/python#fragment'}, {'size': True}, {'size': 0}, {'size': 200_000_001},
                   {'sha256': 'latest'}, {'executable': '../../unowned/python'}, {'unexpected': 1}]
        for change in changes:
            with self.subTest(change=change):
                pins = copy.deepcopy(self.pins); pins['darwin-aarch64'].update(change)
                with self.assertRaises(ValueError):
                    MODULE.configuration(self.bootstrap, self.checksum, pins)

    def test_symlink_bootstrap_is_not_an_input_owner(self):
        alias = self.root / 'alias.pyz'; alias.symlink_to(self.bootstrap)
        with self.assertRaises(ValueError):
            MODULE.configuration(alias, self.checksum, self.pins)

    def test_installed_payload_contains_only_native_bootstrap_and_fixed_public_inputs(self):
        executable = self.root / 'native'; executable.write_bytes(b'synthetic native code')
        config = MODULE.configuration(self.bootstrap, self.checksum, self.pins)
        stage = self.root / 'staging'
        app = MODULE.stage(stage, executable=executable, bootstrap=self.bootstrap, config=config, version='1.2.3', build='42')
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'], MODULE.IDENTIFIER)
        self.assertEqual(info['CFBundleExecutable'], 'AmplifierPackageInstaller')
        files = {str(path.relative_to(app)): path for path in app.rglob('*') if path.is_file()}
        self.assertEqual(set(files), {'Contents/Info.plist', 'Contents/MacOS/AmplifierPackageInstaller',
                                     'Contents/Resources/amplifier-unified-bootstrap.pyz', 'Contents/Resources/bootstrap.json'})
        self.assertEqual(MODULE.digest(files['Contents/Resources/amplifier-unified-bootstrap.pyz']), self.checksum)
        self.assertEqual(files['Contents/MacOS/AmplifierPackageInstaller'].stat().st_mode & 0o777, 0o755)
        self.assertEqual(json.loads(files['Contents/Resources/bootstrap.json'].read_bytes()), config)
        with self.assertRaises(ValueError):
            MODULE.stage(stage, executable=executable, bootstrap=self.bootstrap, config=config, version='1.2.3', build='42')
        self.assertEqual(MODULE.digest(files['Contents/Resources/amplifier-unified-bootstrap.pyz']), self.checksum)

    def test_apple_installer_requires_local_system_domain_without_restart(self):
        document = ET.fromstring(MODULE.distribution('1.2.3'))
        self.assertEqual(document.find('domains').attrib, {'enable_anywhere': 'false',
            'enable_currentUserHome': 'false', 'enable_localSystem': 'true'})
        package = document.findall('pkg-ref')[0]
        self.assertEqual(package.attrib['onConclusion'], 'None')
        self.assertEqual(package.text, 'component.pkg')
        scripts = self.root / 'scripts'; MODULE.installer_scripts(scripts)
        for path in scripts.iterdir():
            subprocess.run(['/bin/sh', '-n', str(path)], check=True)
        # On a nonboot target preflight must fail without executing privileged
        # setup. The fixed installed path cannot be redirected by the caller.
        result = subprocess.run(['/bin/sh', str(scripts / 'preinstall'), 'unused', '/tmp', '/Volumes/Other'], capture_output=True)
        self.assertNotEqual(result.returncode, 0)

    def test_installer_and_application_signatures_are_separate_and_same_team(self):
        valid = {'AMPLIFIER_SIGNING_IDENTITY': 'Developer ID Application: Example (ABCDEFGHIJ)',
                 'AMPLIFIER_INSTALLER_SIGNING_IDENTITY': 'Developer ID Installer: Example (ABCDEFGHIJ)',
                 'AMPLIFIER_NOTARY_PROFILE': 'owned-profile'}
        self.assertEqual(MODULE.signing(valid), tuple(valid.values()))
        for change in [{'AMPLIFIER_INSTALLER_SIGNING_IDENTITY': ''}, {'AMPLIFIER_SIGNING_IDENTITY': '-'},
                       {'AMPLIFIER_NOTARY_PROFILE': ''},
                       {'AMPLIFIER_INSTALLER_SIGNING_IDENTITY': 'Developer ID Installer: Other (1234567890)'}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                MODULE.signing({**valid, **change})

    def test_optional_installer_key_uses_disposable_signing_owner_and_removes_input(self):
        for include_installer in [False, True]:
            with self.subTest(include_installer=include_installer), tempfile.TemporaryDirectory() as temporary:
                environment = {name: 'synthetic-test-value' for name in ['AMPLIFIER_CERTIFICATE_PASSWORD',
                    'AMPLIFIER_SIGNING_IDENTITY', 'AMPLIFIER_NOTARY_KEY_P8', 'AMPLIFIER_NOTARY_KEY_ID', 'AMPLIFIER_NOTARY_ISSUER_ID']}
                environment.update(RUNNER_TEMP=temporary, GITHUB_ENV=str(Path(temporary) / 'env'), AMPLIFIER_CERTIFICATE_P12='Zml4dHVyZQ==')
                if include_installer:
                    environment.update(AMPLIFIER_INSTALLER_CERTIFICATE_P12='Zml4dHVyZQ==',
                        AMPLIFIER_INSTALLER_CERTIFICATE_PASSWORD='synthetic-test-value',
                        AMPLIFIER_INSTALLER_SIGNING_IDENTITY='Developer ID Installer: Example (ABCDEFGHIJ)')
                calls = []
                def run(command, **kwargs):
                    calls.append(command)
                    return subprocess.CompletedProcess(command, 0, '', '')
                with patch.dict('os.environ', environment, clear=True), patch('sys.argv', ['ci-signing.py']), patch('subprocess.run', run):
                    runpy.run_path(str(Path(__file__).with_name('ci-signing.py')))
                imports = [call for call in calls if call[:2] == ('security', 'import')]
                self.assertEqual(len(imports), 2 if include_installer else 1)
                if include_installer:
                    self.assertIn('/usr/bin/productbuild', imports[-1]); self.assertIn('/usr/bin/productsign', imports[-1])
                self.assertEqual(list(Path(temporary).rglob('*.p12')), [])
                self.assertEqual(list(Path(temporary).rglob('*.p8')), [])

    def test_partial_installer_signing_inputs_fail_before_keychain_effects(self):
        with patch.dict('os.environ', {'RUNNER_TEMP': str(self.root), 'AMPLIFIER_INSTALLER_SIGNING_IDENTITY': 'present'}, clear=True), \
                patch('sys.argv', ['ci-signing.py']), patch('subprocess.run') as run:
            with self.assertRaises(SystemExit):
                runpy.run_path(str(Path(__file__).with_name('ci-signing.py')))
            run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
