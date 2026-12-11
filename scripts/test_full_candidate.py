import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
import zipfile
from unittest.mock import patch

from full_update_channels import REPO
import test_full_updates


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(file))
    result = importlib.util.module_from_spec(spec); spec.loader.exec_module(result)
    return result


candidate = module('full_candidate', 'package-full-candidate.py')
upgrade = module('full_upgrade', 'full-upgrade-qualification.py')
release = module('full_release_test', 'package-full-release.py')


class CandidateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name); (self.root / 'archive').mkdir()
        archive = self.root / 'archive/amplifier-unified-1.2.3-darwin-aarch64.zip'; archive.write_bytes(b'unchanged host zip')
        manifest = archive.with_suffix('.manifest.json'); manifest.write_bytes(b'host manifest')
        self.info = {'schema_version': 1, 'product': 'amplifier-unified', 'version': '1.2.3',
                     'source': 'a' * 40, 'target': 'darwin-aarch64',
                     'producer': {'repository': REPO, 'revision': 'b' * 40, 'run_id': '12'},
                     'original_inputs': {'source': 'a' * 40},
                     'archive': {'name': archive.name, 'sha256': candidate.digest(archive)},
                     'manifest': {'name': manifest.name, 'sha256': candidate.digest(manifest)},
                     'signing': {'kind': 'DeveloperID', 'nativeSignaturesVerified': True,
                                 'notarized': True, 'archiveUnchanged': True, 'notary_request_id': 'test'},
                     'qualification': {'firstChatNetworkBlocked': True, 'publicRelease': False}}
        (self.root / 'SIGNED-HOST-INFO.json').write_text(json.dumps(self.info))
        (self.root / 'NOTARY-HOST.json').write_text(json.dumps({'status': 'Accepted', 'archiveUnchanged': True,
                 'request_id': 'test', 'archive_sha256': candidate.digest(archive)}))
        self.run = {'id': 12, 'status': 'completed', 'conclusion': 'success', 'head_sha': 'b' * 40,
                    'repository': {'full_name': REPO}, 'path': '.github/workflows/signed-host-candidate.yml'}

    def test_requires_exact_successful_producer_run_and_target(self):
        self.assertEqual(candidate.selected_host(self.root, self.run, 'darwin-aarch64')['source'], 'a' * 40)
        for changes in ({'head_sha': 'c' * 40}, {'conclusion': 'failure'}, {'id': 13},
                        {'path': '.github/workflows/checks.yml'}, {'repository': {'full_name': 'example/other'}}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                candidate.selected_host(self.root, dict(self.run, **changes), 'darwin-aarch64')
        with self.assertRaises(ValueError):
            candidate.selected_host(self.root, self.run, 'darwin-x86_64')

    def test_rejects_replaced_archive_or_unknown_notary_result(self):
        notary = self.root / 'NOTARY-HOST.json'; value = json.loads(notary.read_bytes())
        value['status'] = 'In Progress'; notary.write_text(json.dumps(value))
        with self.assertRaisesRegex(ValueError, 'accepted notary'):
            candidate.selected_host(self.root, self.run, 'darwin-aarch64')
        (self.root / 'archive' / self.info['archive']['name']).write_bytes(b'replaced')
        with self.assertRaisesRegex(ValueError, 'bytes changed'):
            candidate.selected_host(self.root, self.run, 'darwin-aarch64')

    def test_complete_candidate_keeps_new_app_and_original_runtime_source_separate(self):
        original = self.root / 'inputs/original-manifest.json'; original.parent.mkdir()
        original.write_text(json.dumps({'source': 'd' * 40}))
        producer = {'repository': 'microsoft/amplifier-unified', 'revision': 'e' * 40,
                    'run_id': '56', 'run_attempt': '1'}
        reuse = {'manifestSha256': candidate.digest(original), 'producer': producer}
        qualified = {'manifestSha256': self.info['manifest']['sha256'], 'qualification': {'runtimeReuse': reuse}}
        (self.root / 'candidate.json').write_text(json.dumps(qualified))
        self.info.update(runtimeReuse=reuse, host_producer=producer, application={'revision': self.info['source']})
        self.info['original_inputs']['source'] = 'd' * 40
        (self.root / 'SIGNED-HOST-INFO.json').write_text(json.dumps(self.info))
        self.assertEqual(candidate.selected_host(self.root, self.run, 'darwin-aarch64')['source'], 'a' * 40)
        self.info['application']['revision'] = 'd' * 40
        (self.root / 'SIGNED-HOST-INFO.json').write_text(json.dumps(self.info))
        with self.assertRaisesRegex(ValueError, 'qualified signing provenance'):
            candidate.selected_host(self.root, self.run, 'darwin-aarch64')

    def test_composer_passes_a_canonical_parent_when_native_temp_is_an_alias(self):
        real = self.root / 'actual-temp'; real.mkdir()
        alias = self.root / 'temp-alias'; alias.symlink_to(real, target_is_directory=True)
        output = self.root / 'client'; output.mkdir()
        (output / 'BUILD-INFO.json').write_text(json.dumps({'notarizationRequired': True, 'diskImageNotarizationRequired': True}))
        row = candidate.selected_host(self.root, self.run, 'darwin-aarch64')
        class BeforeSigning(Exception):
            pass
        with patch.dict('os.environ', AMPLIFIER_REQUIRE_NOTARIZATION='1'), \
             patch.object(release.subprocess, 'check_output', return_value=row['source'] + '\n'), \
             patch.object(tempfile, 'tempdir', str(alias)), \
             patch.object(release, 'run', side_effect=BeforeSigning) as run:
            with self.assertRaises(BeforeSigning):
                release.compose(row, output, self.root, self.root / 'archive' / row['asset_name'])
        args = run.call_args.args
        destination = Path(args[args.index('--output') + 1])
        self.assertTrue(destination.is_relative_to(real.resolve()))
        self.assertNotIn('temp-alias', destination.parts)

    def test_full_upgrade_keeps_target_feed_and_original_host_then_requires_actual_replacement(self):
        fixture = test_full_updates.FullUpdateTests('test_composition_keeps_original_host_bytes_and_changes_only_full_copy_feed')
        fixture.setUp(); self.addCleanup(fixture.doCleanups)
        from full_update_channels import configure_composed
        metadata = configure_composed(fixture.app, fixture.base, fixture.selection, fixture.key)
        original_info = (fixture.app / 'Contents/Info.plist').read_bytes()
        upgrade.verify_installed(fixture.app, metadata)
        upgrade.baseline_metadata(fixture.app)
        info = plistlib.loads((fixture.app / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleVersion'], '0')
        self.assertEqual(info['SUFeedURL'], metadata['updateFeed'])
        self.assertEqual(candidate.digest(fixture.host / 'host.zip'), fixture.selection['archive_sha256'])
        with self.assertRaisesRegex(ValueError, 'did not install'):
            upgrade.verify_installed(fixture.app, metadata)
        (fixture.app / 'Contents/Info.plist').write_bytes(original_info)
        (fixture.resources / 'BUILD-INFO.json').write_text(json.dumps(metadata))
        upgrade.verify_installed(fixture.app, metadata)
        (fixture.host / 'host.zip').write_bytes(b'missing selected runtime')
        with self.assertRaisesRegex(ValueError, 'lost its exact'):
            upgrade.verify_installed(fixture.app, metadata)

    def test_full_release_stages_only_final_archives_and_keeps_the_informational_offer(self):
        from full_update_channels import names
        output = self.root / 'complete'; output.mkdir()
        app = output / 'Amplifier.app/Contents'; app.mkdir(parents=True)
        (app / 'Info.plist').write_bytes(plistlib.dumps({'LSMinimumSystemVersion': '26.0'}))
        (output / 'BUILD-INFO.json').write_text(json.dumps({
            'notarizationRequired': True, 'diskImageNotarizationRequired': True}))
        first = candidate.selected_host(self.root, self.run, 'darwin-aarch64')
        second = dict(first, target='darwin-x86_64', asset_name='amplifier-unified-1.2.3-darwin-x86_64.zip')
        def composed(row, output, checkout, archive):
            for kind in ('archive', 'diskImage'):
                (output / names(row['target'])[kind]).write_bytes((row['target'] + kind).encode())
        with patch.dict('os.environ', AMPLIFIER_REQUIRE_NOTARIZATION='1'), \
             patch.object(release.subprocess, 'check_output', return_value=first['source'] + '\n'), \
             patch.object(release, 'run') as run, patch.object(release, 'compose', side_effect=composed) as compose:
            release.build([first, second], output)
        self.assertEqual(compose.call_count, 2)
        info = json.loads((output / 'BUILD-INFO.json').read_bytes())
        self.assertEqual(info['fullPackages'], [first, second])
        self.assertEqual(info['distribution'], 'complete-installer-offer')
        self.assertEqual(info['minimumSystemVersion'], '26.0')
        sums = dict(row.split()[::-1] for row in (output / 'SHA256SUMS').read_text().splitlines())
        self.assertEqual(sums, {names(row['target'])[kind]: candidate.digest(output / names(row['target'])[kind])
                               for row in (first, second) for kind in ('archive', 'diskImage')})
        self.assertFalse((output / 'Amplifier-macOS.zip').exists())
        self.assertFalse((output / 'Amplifier-macOS.dmg').exists())
        self.assertEqual(run.call_args.args, ('bash', release.ROOT / 'scripts/generate-appcast.sh',
                                             '--complete-installer-offer', output.resolve()))

    def test_local_upgrade_baseline_needs_no_archive_or_notary_but_final_checks_remain_required(self):
        from full_update_channels import configure_composed, names
        fixture = test_full_updates.FullUpdateTests(); fixture.setUp(); self.addCleanup(fixture.doCleanups)
        metadata = configure_composed(fixture.app, fixture.base, fixture.selection, fixture.key)
        dist = fixture.root / 'dist'; dist.mkdir()
        files = names(fixture.selection['target'])
        archive = dist / files['archive']; fixture.archive(archive)
        (dist / files['metadata']).write_text(json.dumps(metadata))
        for fault in ('none', 'not-replaced', 'signature', 'gatekeeper'):
            with self.subTest(fault=fault):
                output = self.root / ('qualification-' + fault)
                commands = []
                def execute(command, **kwargs):
                    commands.append(command)
                    self.assertNotIn('notarize-app.sh', command)
                    self.assertNotIn('-c', command)
                    code = 0
                    if command[:3] == ['ditto', '-x', '-k']:
                        with zipfile.ZipFile(command[3]) as package:
                            package.extractall(command[4])
                    elif Path(command[0]).name == 'generate_appcast':
                        Path(command[command.index('-o') + 1]).write_text('signed loopback fixture feed')
                    elif command[0] == 'synthetic-sparkle-cli':
                        if fault != 'not-replaced':
                            with zipfile.ZipFile(archive) as package:
                                package.extractall(output / 'baseline')
                    elif command[0] == 'codesign' and fault == 'signature':
                        code = 1
                    elif command[0] == 'spctl' and fault == 'gatekeeper':
                        code = 1
                    return subprocess.CompletedProcess(command, code, stdout=b'', stderr=b'')
                with patch.dict('os.environ', GITHUB_ACTIONS='true', RUNNER_OS='macOS', RUNNER_TEMP=str(self.root),
                                AMPLIFIER_REQUIRE_NOTARIZATION='1', AMPLIFIER_SPARKLE_PRIVATE_KEY='synthetic'), \
                     patch.object(upgrade, 'ROOT', fixture.root), \
                     patch.object(upgrade, 'build_updater_cli', return_value=('synthetic-sparkle-cli', {})), \
                     patch.object(upgrade.subprocess, 'run', side_effect=execute), \
                     patch.object(upgrade.http.server, 'ThreadingHTTPServer') as server, \
                     patch.object(upgrade.threading, 'Thread'):
                    server.return_value.server_address = ('127.0.0.1', 12345)
                    server.return_value.fileno.return_value = -1
                    if fault == 'none':
                        upgrade.qualify(fixture.selection['target'], output)
                    else:
                        with self.assertRaises(ValueError):
                            upgrade.qualify(fixture.selection['target'], output)
                receipt = json.loads((output / 'QUALIFICATION.json').read_bytes())
                self.assertEqual(receipt['ok'], fault == 'none')
                self.assertEqual(receipt['baseline']['scope'], 'local-only-non-distribution')
                self.assertEqual(receipt['baseline']['sourceArchiveSha256'], candidate.digest(archive))
                self.assertEqual(set(receipt['baseline']['changedFiles']),
                                 {'Contents/Info.plist', 'Contents/Resources/BUILD-INFO.json'})
                self.assertEqual(receipt['baseline-sign'], {'exitCode': 0})
                self.assertIn('sparkle-install', receipt)
                self.assertNotIn('baselineArchiveSha256', receipt)
                self.assertFalse((output / 'Amplifier-full-upgrade-baseline.zip').exists())
                self.assertTrue(all(receipt['cleanup'].values()))
                if fault == 'none':
                    self.assertEqual(receipt['installed-signature'], {'exitCode': 0})
                    self.assertEqual(receipt['installed-assessment'], {'exitCode': 0})
                    self.assertTrue(any(command[:2] == ['bash', 'sign-app.sh'] for command in commands))

    def test_fixture_retry_reuses_exact_signed_candidate_after_later_failure(self):
        from full_update_channels import configure_composed, names
        fixture = test_full_updates.FullUpdateTests('test_composition_keeps_original_host_bytes_and_changes_only_full_copy_feed')
        fixture.setUp(); self.addCleanup(fixture.doCleanups)
        metadata = configure_composed(fixture.app, fixture.base, fixture.selection, fixture.key)
        prior = self.root / 'prior'; prior.mkdir()
        files = names(fixture.selection['target'])
        fixture.archive(prior / files['archive'])
        (prior / files['metadata']).write_text(json.dumps(metadata))
        (prior / files['diskImage']).write_bytes(b'selected disk image')
        (prior / files['feed']).write_bytes(b'selected signed feed')
        receipt = {'qualificationOnly': True, 'publicRelease': False, 'client': metadata,
                   'hostRun': '12', 'assets': {name: candidate.digest(prior / name) for name in files.values()}}
        (prior / 'FULL-CANDIDATE.json').write_text(json.dumps(receipt))
        run = {'id': 18, 'status': 'completed', 'conclusion': 'failure', 'repository': {'full_name': REPO},
               'path': '.github/workflows/full-candidate.yml', 'head_sha': metadata['sourceRevision']}
        step = {'name': 'Compose and sign the complete candidate using the original host ZIP', 'conclusion': 'success'}
        output = self.root / 'reused'
        candidate.reuse_candidate(prior, output, run, [{'steps': [step]}], host_run='12', selection=fixture.selection)
        self.assertEqual(candidate.digest(output / files['archive']), receipt['assets'][files['archive']])
        self.assertEqual(json.loads((output / 'REUSE-INFO.json').read_bytes())['originalCandidateRun'], 18)
        with self.assertRaisesRegex(ValueError, 'completed exact signed composition'):
            candidate.reuse_candidate(prior, self.root / 'refused', run,
                [{'steps': [dict(step, conclusion='failure')]}], host_run='12', selection=fixture.selection)
        (prior / files['archive']).write_bytes(b'replaced candidate')
        with self.assertRaisesRegex(ValueError, 'bytes changed'):
            candidate.reuse_candidate(prior, self.root / 'refused', run,
                [{'steps': [step]}], host_run='12', selection=fixture.selection)

    def test_upstream_cli_keeps_the_owners_direct_method_abi(self):
        path = self.root / 'ConfigCommon.xcconfig'
        original = ('GCC_PREPROCESSOR_DEFINITIONS_COMMON = '
                    'SPU_OBJC_DIRECT=__attribute__((objc_direct)) '
                    'SPU_OBJC_DIRECT_MEMBERS=__attribute__((objc_direct_members)) OTHER=1\n')
        path.write_text(original)
        self.assertEqual(upgrade.upstream_direct_definitions(path), [
            '-DSPU_OBJC_DIRECT=__attribute__((objc_direct))',
            '-DSPU_OBJC_DIRECT_MEMBERS=__attribute__((objc_direct_members))'])
        for changed in ('', original + original,
                        original.replace('SPU_OBJC_DIRECT=__attribute__((objc_direct))', 'SPU_OBJC_DIRECT=')):
            path.write_text(changed)
            with self.assertRaisesRegex(ValueError, 'build definitions need review'):
                upgrade.upstream_direct_definitions(path)

    def test_standalone_setup_preserves_both_host_bytes_and_separate_native_identity(self):
        archive = self.root / 'setup.zip'
        host = b'original canonical host archive'; manifest = b'original manifest'
        import hashlib
        metadata = {'native': {'version': '1.2.3', 'build': '7'}, 'host': {
            'archive_sha256': hashlib.sha256(host).hexdigest(),
            'manifest_sha256': hashlib.sha256(manifest).hexdigest()}}
        def write(identifier='com.microsoft.amplifier.host-setup', payload=host):
            with zipfile.ZipFile(archive, 'w') as package:
                prefix = 'Amplifier Host Setup.app/Contents/'
                package.writestr(prefix + 'Info.plist', plistlib.dumps({
                    'CFBundleIdentifier': identifier, 'CFBundleExecutable': 'AmplifierHostSetup',
                    'CFBundleShortVersionString': '1.2.3', 'CFBundleVersion': '7'}))
                package.writestr(prefix + 'Resources/Host/host.zip', payload)
                package.writestr(prefix + 'Resources/Host/host.manifest.json', manifest)
        write(); candidate.validate_setup_archive(archive, metadata)
        write(identifier='com.microsoft.amplifier.macos')
        with self.assertRaisesRegex(ValueError, 'identity changed'):
            candidate.validate_setup_archive(archive, metadata)
        write(payload=b'different host')
        with self.assertRaisesRegex(ValueError, 'selected host bytes'):
            candidate.validate_setup_archive(archive, metadata)

    def test_recovery_composer_binds_producer_separately_from_application(self):
        row = candidate.selected_host(self.root, self.run, 'darwin-aarch64')
        archive = self.root / 'archive' / row['asset_name']
        with zipfile.ZipFile(archive, 'w') as payload:
            payload.writestr('python/lib/python3.13/site-packages/amplifier_web/consumer_recovery.py', '# selected application command')
        output = self.root / 'native'
        template = output / 'HostSetup/Amplifier Host Setup.app/Contents'
        template.mkdir(parents=True)
        (template / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': '1.0.0',
            'CFBundleVersion': '1', 'CFBundleIdentifier': 'com.microsoft.amplifier.host-setup'}))
        (output / 'HostSetup/HOST-SETUP-INFO.json').write_text(json.dumps({'source': 'b' * 40}))
        class CompositionReached(Exception):
            pass
        with patch.dict('os.environ', AMPLIFIER_REQUIRE_NOTARIZATION='1'), \
             patch.object(candidate.subprocess, 'check_output', side_effect=['c' * 40 + '\n', 'b' * 40 + '\n']), \
             patch.object(candidate.subprocess, 'run', side_effect=CompositionReached) as run:
            with self.assertRaises(CompositionReached):
                candidate.compose_setup(row, output, self.root, archive,
                                        producer_source='c' * 40, recovery_only=True)
        args = run.call_args.args[0]
        self.assertEqual(args[1], str(self.root.resolve() / 'scripts/package_consumer_desktop.py'))
        self.assertEqual(args[args.index('--host-archive') + 1], str(archive.resolve()))
        self.assertEqual(row['source'], 'a' * 40)
        with patch.dict('os.environ', AMPLIFIER_REQUIRE_NOTARIZATION='1'), \
             patch.object(candidate.subprocess, 'check_output', return_value='d' * 40 + '\n'), \
             patch.object(candidate.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'composer source changed'):
                candidate.compose_setup(row, output, self.root, archive, producer_source='c' * 40, recovery_only=True)
            run.assert_not_called()

    def test_recovery_requires_public_command_in_selected_payload(self):
        row = candidate.selected_host(self.root, self.run, 'darwin-aarch64')
        archive = self.root / 'archive' / row['asset_name']
        with zipfile.ZipFile(archive, 'w') as payload:
            payload.writestr('unrelated.py', '# no recovery command')
        with patch.dict('os.environ', AMPLIFIER_REQUIRE_NOTARIZATION='1'), \
             patch.object(candidate.subprocess, 'check_output', return_value='c' * 40 + '\n'), \
             patch.object(candidate.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'public recovery command'):
                candidate.compose_setup(row, self.root, self.root, archive, producer_source='c' * 40, recovery_only=True)
            run.assert_not_called()

    def test_setup_rejects_a_host_that_cannot_install_and_migrate_before_composition(self):
        row = candidate.selected_host(self.root, self.run, 'darwin-aarch64')
        archive = self.root / 'archive' / row['asset_name']
        commands = ('consumer_setup', 'consumer_adoption', 'consumer_installation')
        for missing in commands:
            with self.subTest(missing=missing):
                with zipfile.ZipFile(archive, 'w') as payload:
                    for name in commands:
                        if name != missing:
                            payload.writestr(f'python/lib/python3.13/site-packages/amplifier_web/{name}.py', '# packaged command')
                with patch.dict('os.environ', AMPLIFIER_REQUIRE_NOTARIZATION='1'), \
                     patch.object(candidate.subprocess, 'check_output', return_value='c' * 40 + '\n'), \
                     patch.object(candidate.subprocess, 'run') as run:
                    with self.assertRaisesRegex(ValueError, 'public setup and migration commands: ' + missing):
                        candidate.compose_setup(row, self.root, self.root, archive, producer_source='c' * 40)
                    run.assert_not_called()

    def test_registered_entry_routes_recovery_without_full_app_or_upgrade(self):
        workflow = (candidate.ROOT / '.github/workflows/full-candidate.yml').read_text()
        standalone = workflow.split('  standalone-host-setup:', 1)[1].split('  full-candidate:', 1)[0]
        full = workflow.split('  full-candidate:', 1)[1]
        self.assertIn("inputs.package_kind == 'host-recovery'", standalone)
        self.assertIn('uses: ./.github/workflows/host-setup-candidate.yml', standalone)
        self.assertIn('producer_source: ${{ inputs.producer_source }}', standalone)
        self.assertIn("mode: ${{ inputs.package_kind == 'host-recovery' && 'recovery' || 'setup' }}", standalone)
        self.assertIn("inputs.package_kind == 'full'", full.split('    runs-on:', 1)[0])
        self.assertNotIn("inputs.package_kind != 'host-setup'", full)

    def test_recovery_archive_requires_repair_mode_and_original_host_bytes(self):
        import hashlib
        archive = self.root / 'recovery.zip'
        host, manifest = b'original host', b'original manifest'
        metadata = {'recoveryOnly': True, 'native': {'version': '1.0.0', 'build': '1'}, 'host': {
            'archive_sha256': hashlib.sha256(host).hexdigest(), 'manifest_sha256': hashlib.sha256(manifest).hexdigest()}}
        def write(mode=True, included_host=host):
            with zipfile.ZipFile(archive, 'w') as package:
                prefix = 'Amplifier Recovery.app/Contents/'
                package.writestr(prefix + 'Info.plist', plistlib.dumps({'CFBundleIdentifier': 'com.microsoft.amplifier.host-setup',
                    'CFBundleExecutable': 'AmplifierHostSetup', 'CFBundleShortVersionString': '1.0.0',
                    'CFBundleVersion': '1', 'AmplifierRecoveryOnly': mode}))
                package.writestr(prefix + 'Resources/Host/host.zip', included_host)
                package.writestr(prefix + 'Resources/Host/host.manifest.json', manifest)
        write(); candidate.validate_setup_archive(archive, metadata)
        write(mode=False)
        with self.assertRaisesRegex(ValueError, 'identity changed'):
            candidate.validate_setup_archive(archive, metadata)
        write(included_host=b'changed')
        with self.assertRaisesRegex(ValueError, 'selected host bytes'):
            candidate.validate_setup_archive(archive, metadata)


if __name__ == '__main__':
    unittest.main()
