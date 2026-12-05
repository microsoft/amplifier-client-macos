import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import runpy
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import xml.etree.ElementTree as ET

SPEC = importlib.util.spec_from_file_location('online_installer', Path(__file__).with_name('package-online-installer.py'))
MODULE = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(MODULE)


class OnlineInstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='amplifier-online-package-test-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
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
        app = MODULE.stage(stage, executable=executable, bootstrap=self.bootstrap, config=config,
                           version='1.2.3', build='42', native_source='b' * 40)
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'], MODULE.IDENTIFIER)
        self.assertEqual(info['CFBundleExecutable'], 'AmplifierPackageInstaller')
        self.assertEqual(info['CFBundleIconFile'], 'Amplifier.icns')
        self.assertEqual(info['AmplifierSoftwareRemovalAdmission'], 'executable-flock-v1')
        self.assertEqual(info['AmplifierRemovalSource'], 'b' * 40)
        self.assertNotIn('AmplifierRemovalPackageResource', info)
        files = {str(path.relative_to(app)): path for path in app.rglob('*') if path.is_file()}
        self.assertEqual(set(files), {'Contents/Info.plist', 'Contents/MacOS/AmplifierPackageInstaller',
                                     'Contents/Resources/amplifier-unified-bootstrap.pyz', 'Contents/Resources/bootstrap.json',
                                     'Contents/Resources/Amplifier.icns', 'Contents/Resources/Amplifier-Icon-LICENSE.txt',
                                     'Contents/Resources/Amplifier-Icon-Source.md'})
        self.assertEqual(MODULE.digest(files['Contents/Resources/Amplifier.icns']),
                         MODULE.digest(MODULE.ROOT / 'Assets/Amplifier.icns'))
        for name, source in [('Amplifier-Icon-LICENSE.txt', 'LICENSE'), ('Amplifier-Icon-Source.md', 'Assets/README.md')]:
            self.assertEqual(files['Contents/Resources/' + name].read_bytes(), (MODULE.ROOT / source).read_bytes())
        self.assertEqual(MODULE.digest(files['Contents/Resources/amplifier-unified-bootstrap.pyz']), self.checksum)
        self.assertEqual(files['Contents/MacOS/AmplifierPackageInstaller'].stat().st_mode & 0o777, 0o755)
        self.assertEqual(json.loads(files['Contents/Resources/bootstrap.json'].read_bytes()), config)
        with self.assertRaises(ValueError):
            MODULE.stage(stage, executable=executable, bootstrap=self.bootstrap, config=config,
                         version='1.2.3', build='42', native_source='b' * 40)
        self.assertEqual(MODULE.digest(files['Contents/Resources/amplifier-unified-bootstrap.pyz']), self.checksum)

    def test_apple_installer_requires_local_system_domain_without_restart(self):
        document = ET.fromstring(MODULE.distribution('1.2.3'))
        self.assertEqual(document.find('domains').attrib, {'enable_anywhere': 'false',
            'enable_currentUserHome': 'false', 'enable_localSystem': 'true'})
        self.assertEqual(document.find('volume-check').attrib, {'script': 'true'})
        self.assertEqual(document.find('volume-check/allowed-os-versions/os-version').attrib,
                         {'min': plistlib.loads((MODULE.ROOT / 'Info.plist').read_bytes())['LSMinimumSystemVersion']})
        package = document.findall('pkg-ref')[0]
        self.assertEqual(package.attrib['onConclusion'], 'None')
        self.assertEqual(package.text, 'component.pkg')
        # Apple's schema combines same-ID references; the archive URL and
        # normal close requirement must be in separate references.
        references = document.findall('pkg-ref')
        self.assertEqual(len(references), 2)
        self.assertEqual(references[1].attrib, {'id': package.attrib['id']})
        self.assertIsNone(references[1].text)
        self.assertEqual([app.attrib for app in references[1].findall('must-close/app')],
                         [{'id': 'com.microsoft.amplifier.macos'}])
        scripts = self.root / 'scripts'; MODULE.installer_scripts(scripts)
        for path in scripts.iterdir():
            subprocess.run(['/bin/sh', '-n', str(path)], check=True)
        # On a nonboot target preflight must fail without executing privileged
        # setup. The fixed installed path cannot be redirected by the caller.
        result = subprocess.run(['/bin/sh', str(scripts / 'preinstall'), 'unused', '/tmp', '/Volumes/Other'], capture_output=True)
        self.assertNotEqual(result.returncode, 0)

    def test_removal_package_never_closes_apps_and_runs_only_its_resource_helper_on_root_volume(self):
        document = ET.fromstring(MODULE.distribution('1.2.3', removal=True))
        self.assertEqual(document.find('title').text, 'Remove Amplifier')
        self.assertEqual(document.find('options').get('rootVolumeOnly'), 'true')
        self.assertEqual(document.find('domains').get('enable_currentUserHome'), 'false')
        self.assertEqual(document.findall('.//must-close'), [])
        self.assertEqual(document.findall('pkg-ref')[0].text, 'removal-component.pkg')
        self.assertEqual(document.findall('pkg-ref')[0].get('id'), MODULE.REMOVAL_IDENTIFIER)
        scripts = self.root / 'removal-scripts'; MODULE.removal_scripts(scripts)
        script = scripts / 'postinstall'
        subprocess.run(['/bin/sh', '-n', str(script)], check=True)
        result = subprocess.run(['/bin/sh', str(script), 'unused', '/tmp', '/Volumes/Other'], capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        # A synthetic resource helper proves the fixed script-relative dispatch;
        # the caller's working directory and package arguments cannot redirect it.
        executable = scripts / MODULE.APP / 'Contents/MacOS/AmplifierPackageInstaller'
        executable.parent.mkdir(parents=True)
        executable.write_text('#!/bin/sh\n[ "$#" = 1 ] && [ "$1" = remove-software ]\n')
        executable.chmod(0o755)
        result = subprocess.run(['/bin/sh', str(script), 'untrusted', '/elsewhere', '/'],
                                cwd=self.root, capture_output=True)
        self.assertEqual(result.returncode, 0)

    def removal_staging(self, root):
        scripts = root / 'removal-scripts'; MODULE.removal_scripts(scripts)
        executable = root / 'native'; executable.write_bytes(b'synthetic native resource')
        helper = MODULE.stage(root / 'payload', executable=executable, bootstrap=self.bootstrap,
                              config={}, version='1.2.3', build='42', native_source='b' * 40,
                              removal_resource=True)
        helper.rename(scripts / MODULE.APP)
        return scripts

    def test_removal_component_normalizes_only_private_script_metadata_and_restores_it(self):
        scripts = self.removal_staging(self.root)
        original = scripts.stat()
        before = {path.relative_to(scripts): MODULE.digest(path) for path in scripts.rglob('*') if path.is_file()}
        run = Mock()
        component = MODULE.removal_component(scripts, '1.2.3', run)
        commands = [call.args for call in run.call_args_list]
        self.assertEqual(commands, [
            ('/usr/bin/sudo', '-n', '/usr/sbin/chown', '-R', '-P', '0:0', scripts),
            ('/usr/bin/sudo', '-n', '/usr/bin/pkgbuild', '--nopayload', '--identifier', MODULE.REMOVAL_IDENTIFIER,
             '--version', '1.2.3', '--scripts', scripts, component),
            ('/usr/bin/sudo', '-n', '/usr/sbin/chown', '-R', '-P',
             f'{original.st_uid}:{original.st_gid}', scripts)])
        self.assertEqual(component, self.root / 'removal-component.pkg')
        self.assertEqual(before, {path.relative_to(scripts): MODULE.digest(path)
                                for path in scripts.rglob('*') if path.is_file()})

    def test_removal_component_restores_staging_after_pkgbuild_or_normalization_failure(self):
        scripts = self.removal_staging(self.root)
        for failed_call in (0, 1):
            failure = subprocess.CalledProcessError(1, 'synthetic packaging refusal')
            calls = []
            def run(*command):
                calls.append(command)
                if len(calls) == failed_call + 1:
                    raise failure
            with self.subTest(failed_call=failed_call), self.assertRaises(subprocess.CalledProcessError) as result:
                MODULE.removal_component(scripts, '1.2.3', run)
            self.assertIs(result.exception, failure)
            self.assertEqual(calls[-1], ('/usr/bin/sudo', '-n', '/usr/sbin/chown', '-R', '-P',
                                        f'{os.getuid()}:{scripts.stat().st_gid}', scripts))
            self.assertEqual(len(calls), failed_call + 2)

    def test_removal_component_restores_partial_output_and_never_hides_restoration_failure(self):
        scripts = self.removal_staging(self.root)
        component = self.root / 'removal-component.pkg'
        build_failure = subprocess.CalledProcessError(1, 'synthetic pkgbuild failure')
        restore_failure = subprocess.CalledProcessError(1, 'synthetic restoration refusal')
        for refuse_restore in (False, True):
            with self.subTest(refuse_restore=refuse_restore):
                calls = []
                def run(*command):
                    calls.append(command)
                    if '--nopayload' in command:
                        component.write_bytes(b'partial component')
                        raise build_failure
                    if len(calls) == 3 and refuse_restore:
                        raise restore_failure
                with self.assertRaises(subprocess.CalledProcessError) as result:
                    MODULE.removal_component(scripts, '1.2.3', run)
                if refuse_restore:
                    self.assertIs(result.exception, restore_failure)
                    self.assertIs(result.exception.__context__, build_failure)
                else:
                    self.assertIs(result.exception, build_failure)
                self.assertEqual(calls[-1], ('/usr/bin/sudo', '-n', '/usr/sbin/chown',
                                            f'{os.getuid()}:{scripts.stat().st_gid}', component))
                self.assertEqual(component.read_bytes(), b'partial component')
                component.unlink()

    def test_removal_component_never_chowns_linked_output(self):
        scripts = self.removal_staging(self.root)
        component = self.root / 'removal-component.pkg'
        untouched = self.root / 'unrelated'; untouched.write_bytes(b'unrelated file')
        for kind in ('symlink', 'hardlink'):
            with self.subTest(kind=kind):
                calls = []
                def run(*command):
                    calls.append(command)
                    if '--nopayload' in command:
                        if kind == 'symlink':
                            component.symlink_to(untouched)
                        else:
                            os.link(untouched, component)
                with self.assertRaisesRegex(ValueError, 'component output changed'):
                    MODULE.removal_component(scripts, '1.2.3', run)
                self.assertEqual(len(calls), 3)
                self.assertEqual(calls[-1][-1], scripts)
                self.assertEqual(untouched.read_bytes(), b'unrelated file')
                component.unlink()

    def test_removal_component_refuses_aliases_links_modes_and_foreign_ownership_before_privilege(self):
        for kind in ('alias', 'symlink', 'directory-link', 'hardlink', 'writable', 'private-parent',
                     'mixed-uid', 'mixed-gid', 'foreign-root'):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory(dir=self.root) as temporary:
                root = Path(temporary); scripts = self.removal_staging(root)
                selected = scripts
                file = scripts / 'postinstall'
                if kind == 'alias':
                    selected = root / 'alias/removal-scripts'; selected.parent.mkdir()
                    selected.symlink_to(scripts, target_is_directory=True)
                elif kind == 'symlink':
                    (scripts / 'other').symlink_to(self.bootstrap)
                elif kind == 'directory-link':
                    (scripts / MODULE.APP / 'linked').symlink_to(root / 'payload', target_is_directory=True)
                elif kind == 'hardlink':
                    os.link(file, root / 'outside-link')
                elif kind == 'writable':
                    file.chmod(0o777)
                elif kind == 'private-parent':
                    root.chmod(0o755)
                original_lstat = Path.lstat
                def metadata(path, *args, **kwargs):
                    value = original_lstat(path, *args, **kwargs)
                    if (kind in ('mixed-uid', 'mixed-gid') and path == file
                            or kind == 'foreign-root' and path == scripts):
                        values = {key: getattr(value, key) for key in
                                  ('st_uid', 'st_gid', 'st_mode', 'st_nlink', 'st_dev', 'st_ino')}
                        values['st_gid' if kind == 'mixed-gid' else 'st_uid'] += 1
                        return SimpleNamespace(**values)
                    return value
                with patch.object(Path, 'lstat', metadata), self.assertRaises(ValueError):
                    run = Mock()
                    MODULE.removal_component(selected, '1.2.3', run)
                run.assert_not_called()

    def test_removal_component_never_restores_ownership_through_replaced_staging(self):
        scripts = self.removal_staging(self.root)
        calls = []
        def run(*command):
            calls.append(command)
            if '--nopayload' in command:
                scripts.rename(self.root / 'retained-original')
                scripts.mkdir()
                raise subprocess.CalledProcessError(1, 'synthetic build failure')
        with self.assertRaisesRegex(ValueError, 'identity changed'):
            MODULE.removal_component(scripts, '1.2.3', run)
        self.assertEqual(len(calls), 2)

    def test_removal_component_preserves_prior_component_before_privilege(self):
        scripts = self.removal_staging(self.root)
        component = self.root / 'removal-component.pkg'; component.write_bytes(b'prior original')
        run = Mock()
        with self.assertRaisesRegex(ValueError, 'previous removal component'):
            MODULE.removal_component(scripts, '1.2.3', run)
        run.assert_not_called()
        self.assertEqual(component.read_bytes(), b'prior original')

    def test_rejected_or_missing_notary_identity_preserves_original_result_without_stapling(self):
        package = self.root / MODULE.REMOVAL_ASSET; package.write_bytes(b'synthetic package')
        for index, (status, result) in enumerate([(1, {'status': 'Accepted', 'id': 'id'}),
                                                (0, {'status': 'Invalid', 'id': 'id'}),
                                                (0, {'status': 'Accepted', 'id': ['not-a-string']}),
                                                (0, {'status': 'Accepted'})]):
            with self.subTest(status=status, result=result):
                notary = self.root / f'notary-{index}.json'
                def submit(command, **kwargs):
                    kwargs['stdout'].write(json.dumps(result))
                    return subprocess.CompletedProcess(command, status)
                with patch('subprocess.run', side_effect=submit), self.assertRaises(ValueError):
                    run = Mock()
                    MODULE.notarize(package, notary, 'synthetic-profile', run)
                run.assert_not_called()
                self.assertEqual(json.loads(notary.read_bytes()), result)

    def test_online_bundles_have_fixed_installer_and_app_locations(self):
        root = self.root / 'payload'
        bundles = [root / MODULE.LOCATION / MODULE.APP, root / 'Applications/Amplifier.app']
        components = plistlib.loads(MODULE.package_components(root, bundles))
        self.assertEqual([value['RootRelativeBundlePath'] for value in components],
                         [MODULE.LOCATION + '/' + MODULE.APP, 'Applications/Amplifier.app'])
        self.assertTrue(all(not value['BundleIsRelocatable'] and value['BundleHasStrictIdentifier']
                            and value['BundleOverwriteAction'] == 'upgrade' for value in components))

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

    def original_fixture(self, *, receipt_change=None, metadata_change=None, artifact=42):
        source = 'a' * 40
        metadata = {'source': source, 'version': '0.140.0', **(metadata_change or {})}
        receipt = {'file': '/producer/temporary/path/must-not-be-used.pyz',
                   'source': source, 'version': '0.140.0', 'sha256': self.checksum, **(receipt_change or {})}
        proof = {'repository': MODULE.BOOTSTRAP_REPOSITORY, 'source': source, 'runId': '123',
                 'attempt': 1, 'workflow': '.github/workflows/windows-private-shell.yml',
                 'artifact': 'online-bootstrap', 'artifactId': artifact, 'transportSha256': 'b' * 64}
        def download(repository, chosen, **options):
            folder = options['destination'] / 'online-bootstrap'
            folder.mkdir(parents=True)
            (folder / 'amplifier-unified-bootstrap.pyz').write_bytes(self.bootstrap.read_bytes())
            (folder / 'bootstrap-receipt.json').write_text(json.dumps(receipt))
            return proof
        github = SimpleNamespace(artifact=Mock(side_effect=download))
        canonical = SimpleNamespace(bootstrap=Mock(return_value=metadata))
        owners = {'consumer_release_handoff': SimpleNamespace(Github=lambda: github),
                  'package_consumer_bootstrap': canonical}
        return source, owners, github, canonical

    def test_original_acquisition_uses_canonical_reader_and_retained_basename(self):
        source, owners, github, canonical = self.original_fixture()
        destination = self.root / 'original'
        with patch.object(MODULE, 'shared_module', side_effect=lambda checkout, selected, name: owners[name]), \
                patch.object(MODULE, 'shared_inputs') as inputs:
            bootstrap, receipt = MODULE.select_original(checkout=self.root, source=source,
                checksum=self.checksum, run='123', attempt=1, artifact=42, output=destination)
        github.artifact.assert_called_once_with('microsoft/amplifier-unified',
            {'runId': '123', 'attempt': 1, 'source': source}, workflows=['windows-private-shell.yml'],
            name='online-bootstrap', destination=destination / 'artifact')
        self.assertEqual(bootstrap, destination / 'artifact/online-bootstrap/amplifier-unified-bootstrap.pyz')
        canonical.bootstrap.assert_called_once_with(bootstrap, self.checksum)
        inputs.assert_called_once_with(self.root, bootstrap, self.checksum, source)
        selected = MODULE.selected_original(receipt, source=source, checksum=self.checksum)
        self.assertEqual(selected['producer']['artifactId'], 42)
        self.assertEqual(selected['version'], '0.140.0')
        self.assertEqual(MODULE.digest(bootstrap), self.checksum)
        with patch.object(MODULE, 'shared_module', return_value=owners['consumer_release_handoff']), \
                self.assertRaises(FileExistsError):
            MODULE.select_original(checkout=self.root, source=source, checksum=self.checksum,
                run='123', attempt=1, artifact=42, output=destination)
        self.assertEqual(github.artifact.call_count, 1)

    def test_original_acquisition_refuses_different_artifact_receipt_or_inventory(self):
        cases = [{'artifact': 43}, {'receipt_change': {'sha256': 'f' * 64}},
                 {'receipt_change': {'source': 'f' * 40}}, {'receipt_change': {'version': 'latest'}},
                 {'metadata_change': {'source': 'f' * 40}}, {'metadata_change': {'version': '0.140.1'}}]
        for number, changes in enumerate(cases):
            with self.subTest(changes=changes):
                source, owners, _, _ = self.original_fixture(**changes)
                destination = self.root / f'refused-{number}'
                with patch.object(MODULE, 'shared_module', side_effect=lambda checkout, selected, name: owners[name]), \
                        patch.object(MODULE, 'shared_inputs') as inputs, self.assertRaises(ValueError):
                    MODULE.select_original(checkout=self.root, source=source, checksum=self.checksum,
                        run='123', attempt=1, artifact=42, output=destination)
                inputs.assert_not_called()
                self.assertFalse((destination / 'selection.json').exists())
                self.assertTrue((destination / 'artifact').exists())

    def test_package_cannot_claim_an_original_for_other_bytes_source_or_workflow(self):
        source, owners, _, _ = self.original_fixture()
        with patch.object(MODULE, 'shared_module', side_effect=lambda checkout, selected, name: owners[name]), \
                patch.object(MODULE, 'shared_inputs'):
            _, receipt = MODULE.select_original(checkout=self.root, source=source, checksum=self.checksum,
                run='123', attempt=1, artifact=42, output=self.root / 'original')
        original = json.loads(receipt.read_text())
        changes = [('bootstrapSHA256', 'c' * 64), ('source', 'b' * 40), ('bootstrapReceiptSHA256', 'invalid')]
        for field, value in changes:
            with self.subTest(field=field):
                receipt.write_text(json.dumps({**original, field: value}))
                with self.assertRaises(ValueError):
                    MODULE.selected_original(receipt, source=source, checksum=self.checksum)
        for field, value in [('workflow', '.github/workflows/release.yml'), ('repository', 'other/repository'),
                             ('artifact', 'some-other-bytes'), ('transportSha256', 'invalid')]:
            with self.subTest(producer_field=field):
                receipt.write_text(json.dumps({**original, 'producer': {**original['producer'], field: value}}))
                with self.assertRaises(ValueError):
                    MODULE.selected_original(receipt, source=source, checksum=self.checksum)

    def test_invalid_original_selection_fails_before_acquisition(self):
        valid = dict(checkout=self.root, source='a' * 40, checksum=self.checksum,
                     run='123', attempt=1, artifact=42, output=self.root / 'original')
        for change in [{'checksum': 'latest'}, {'run': '../wrong'}, {'attempt': 0}, {'artifact': 0}, {'attempt': True}]:
            with self.subTest(change=change), patch.object(MODULE, 'shared_module') as load, self.assertRaises(ValueError):
                MODULE.select_original(**{**valid, **change})
            load.assert_not_called()
        self.assertFalse(valid['output'].exists())

    def test_builder_copies_notices_and_finishes_receipt_with_or_without_original_selection(self):
        source, owners, _, _ = self.original_fixture()
        with patch.object(MODULE, 'shared_module', side_effect=lambda checkout, selected, name: owners[name]), \
                patch.object(MODULE, 'shared_inputs'):
            _, original = MODULE.select_original(checkout=self.root, source=source, checksum=self.checksum,
                run='123', attempt=1, artifact=42, output=self.root / 'original')
        selected = json.loads(original.read_text())
        binaries = self.root / 'bin'; binaries.mkdir()
        (binaries / 'AmplifierPackageInstaller').write_bytes(b'synthetic universal executable')
        notice = self.root / 'NOTICE'; notice.write_text('Original Python license notice')
        config = MODULE.configuration(self.bootstrap, self.checksum, self.pins)
        environment = {'AMPLIFIER_SIGNING_IDENTITY': 'Developer ID Application: Example (ABCDEFGHIJ)',
                       'AMPLIFIER_INSTALLER_SIGNING_IDENTITY': 'Developer ID Installer: Example (ABCDEFGHIJ)',
                       'AMPLIFIER_NOTARY_PROFILE': 'owned-profile',
                       'AMPLIFIER_UPDATE_FEED_URL': 'https://example.com/appcast.xml',
                       'AMPLIFIER_UPDATE_PUBLIC_KEY': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='}
        def output(command, **kwargs):
            if command[:3] == ['git', 'rev-parse', 'HEAD']:
                return 'b' * 40 + '\n'
            if command[:2] == ['git', 'status']:
                return b''
            if command[0] == 'swift' and command[-1] == '--show-bin-path':
                return str(binaries) + '\n'
            if command[:2] == ['lipo', '-archs']:
                return 'arm64 x86_64\n'
            self.fail(f'Unexpected native read command: {command}')
        for include_original in [False, True]:
            with self.subTest(include_original=include_original):
                destination = self.root / ('with-original' if include_original else 'without-original')
                commands = []
                def run(command, **kwargs):
                    commands.append(command)
                    if command[:2] == ['codesign', '--verify']:
                        app = Path(command[-1])
                        self.assertEqual((app / 'Contents/Resources/Python Notices/darwin-aarch64/NOTICE').read_text(),
                                         notice.read_text())
                        helper_info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
                        self.assertEqual(helper_info['AmplifierRemovalSource'], 'b' * 40)
                        self.assertEqual(helper_info['AmplifierSoftwareRemovalAdmission'], 'executable-flock-v1')
                        embedded = app / 'Contents/Resources' / MODULE.REMOVAL_ASSET
                        manifest = app / 'Contents/Resources/software-removal-package.json'
                        if helper_info.get('AmplifierRemovalPackageResource'):
                            self.assertEqual(app.parent.name, 'removal-scripts')
                            self.assertFalse(embedded.exists())
                            self.assertFalse(manifest.exists())
                        else:
                            self.assertEqual(embedded.read_bytes(), (destination / MODULE.REMOVAL_ASSET).read_bytes())
                            self.assertEqual(json.loads(manifest.read_bytes()), {
                                'schemaVersion': 1, 'asset': MODULE.REMOVAL_ASSET,
                                'sha256': MODULE.digest(embedded), 'size': embedded.stat().st_size,
                                'version': helper_info['CFBundleShortVersionString'],
                                'build': helper_info['CFBundleVersion'], 'nativeSource': 'b' * 40})
                    if command[0] == 'productbuild':
                        Path(command[-1]).write_bytes(('synthetic signed ' + Path(command[-1]).name).encode())
                    if command[:3] == ['xcrun', 'notarytool', 'submit']:
                        request = 'removal-notary-request' if Path(command[3]).name == MODULE.REMOVAL_ASSET else 'test-notary-request'
                        kwargs['stdout'].write(json.dumps({'status': 'Accepted', 'id': request}))
                    return subprocess.CompletedProcess(command, 0)
                arguments = ['package-online-installer.py', '--bootstrap', str(self.bootstrap),
                    '--bootstrap-sha256', self.checksum, '--bootstrap-source', source,
                    '--unified-checkout', str(self.root), '--output', str(destination)]
                if include_original:
                    arguments += ['--original-selection', str(original)]
                with patch('sys.argv', arguments), patch('sys.platform', 'darwin'), \
                        patch.dict('os.environ', environment, clear=True), \
                        patch.object(MODULE, 'shared_inputs', return_value=(config, {'darwin-aarch64/NOTICE': notice})), \
                        patch('subprocess.check_output', side_effect=output), patch('subprocess.run', side_effect=run):
                    # The canonical lock is a real input of the final receipt.
                    lock = self.root / 'packaging/consumer/python/lock.json'
                    lock.parent.mkdir(parents=True, exist_ok=True); lock.write_text('{}')
                    MODULE.main()
                receipt = json.loads((destination / 'ONLINE-INSTALLER.json').read_text())
                self.assertEqual(receipt['notaryRequest'], 'test-notary-request')
                self.assertEqual(receipt['asset']['sha256'], MODULE.digest(destination / 'Amplifier-Installer.pkg'))
                self.assertEqual(receipt['removalAsset'], {'name': MODULE.REMOVAL_ASSET,
                    'sha256': MODULE.digest(destination / MODULE.REMOVAL_ASSET),
                    'size': (destination / MODULE.REMOVAL_ASSET).stat().st_size})
                self.assertEqual(receipt['removalNotaryRequest'], 'removal-notary-request')
                self.assertEqual(json.loads((destination / 'NOTARY-UNINSTALLER.json').read_bytes())['id'],
                                 receipt['removalNotaryRequest'])
                self.assertFalse(receipt['nativeInstallerTested'])
                self.assertFalse(receipt['publicRelease'])
                self.assertEqual(receipt['workspaceApplication'], '/Applications/Amplifier.app')
                assembly = [c for c in commands if len(c) > 1 and str(c[1]).endswith('/stage-desktop-app.py')]
                self.assertEqual(len(assembly), 1)
                self.assertIn('--require-updates', assembly[0])
                self.assertTrue(str(assembly[0][assembly[0].index('--app') + 1]).endswith('/root/Applications/Amplifier.app'))
                sign = [c for c in commands if len(c) > 1 and str(c[1]).endswith('/sign-app.sh')]
                self.assertEqual(len(sign), 1)
                self.assertTrue(str(sign[0][-1]).endswith('/root/Applications/Amplifier.app'))
                pkgbuild = next(c for c in commands if c[0] == 'pkgbuild' and '--root' in c)
                self.assertIn('--component-plist', pkgbuild)
                no_payload = next(c for c in commands if '--nopayload' in c)
                self.assertNotIn('--root', no_payload)
                self.assertNotIn('--component', no_payload)
                self.assertEqual(no_payload[no_payload.index('--identifier') + 1], MODULE.REMOVAL_IDENTIFIER)
                icon_index = next(i for i, command in enumerate(commands)
                                  if len(command) > 1 and command[1] == str(MODULE.ROOT / 'scripts/package-app-icon.py'))
                signing_index = next(i for i, command in enumerate(commands) if command[0] == 'codesign')
                self.assertLess(icon_index, signing_index)
                submissions = [c for c in commands if c[:3] == ['xcrun', 'notarytool', 'submit']]
                self.assertEqual([Path(c[3]).name for c in submissions],
                                 [MODULE.REMOVAL_ASSET, 'Amplifier-Installer.pkg'])
                self.assertEqual(len([c for c in commands if c[:2] == ['swift', 'build']]), 1)
                installed_sign = next(i for i, c in enumerate(commands) if c[0] == 'codesign'
                                      and '--sign' in c and '/root/' in c[-1])
                removal_assessment = next(i for i, c in enumerate(commands)
                                          if c[0] == 'spctl' and Path(c[-1]).name == MODULE.REMOVAL_ASSET)
                self.assertLess(removal_assessment, installed_sign)
                if include_original:
                    self.assertEqual(receipt['bootstrapOriginal'], selected)
                    self.assertEqual(receipt['bootstrapOriginalSHA256'], MODULE.digest(original))
                else:
                    self.assertNotIn('bootstrapOriginal', receipt)
                    self.assertNotIn('bootstrapOriginalSHA256', receipt)


if __name__ == '__main__':
    unittest.main()
