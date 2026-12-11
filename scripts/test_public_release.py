"""Publication safety gates with synthetic artifacts; no network or real signing."""
import base64
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location('publisher', Path(__file__).with_name('publish-public.py'))
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.metadata = {'product': 'Amplifier for Mac', 'bundleIdentifier': 'com.microsoft.amplifier.macos',
                         'notarizationRequired': True, 'diskImageNotarizationRequired': True, 'updateFeed': publisher.FEED,
                         'version': '1.2.3', 'build': '24', 'sourceRevision': 'revision'}
        self.write_info()
        archive = b'synthetic artifact, not an actual signed app'
        (self.root / publisher.ARCHIVE).write_bytes(archive)
        (self.root / publisher.DISK_IMAGE).write_bytes(b'synthetic disk image')
        (self.root / 'SHA256SUMS').write_text(''.join(
            hashlib.sha256((self.root / name).read_bytes()).hexdigest() + '  ' + name + '\n'
            for name in (publisher.ARCHIVE, publisher.DISK_IMAGE)))
        self.feed = f'''<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
          <sparkle:version>24</sparkle:version>
          <enclosure url="{publisher.ROOT}/download/v1.2.3/{publisher.ARCHIVE}" length="{len(archive)}"
          sparkle:edSignature="{base64.b64encode(bytes(64)).decode()}" /></item></channel></rss>'''
        (self.root / 'appcast.xml').write_text(self.feed)

    def write_info(self):
        (self.root / 'BUILD-INFO.json').write_text(json.dumps(self.metadata))

    def test_expected_artifact(self):
        self.assertEqual(publisher.validate(self.root, 'v1.2.3', 'revision'), 24)

    def test_unsigned_or_wrong_source_or_feed_rejected(self):
        for key, value in [('product', 'Other app'), ('bundleIdentifier', 'com.example.other'),
                           ('notarizationRequired', False), ('diskImageNotarizationRequired', False),
                           ('updateFeed', 'https://example.invalid/feed'), ('sourceRevision', 'other'), ('build', '0')]:
            with self.subTest(key=key):
                old = self.metadata[key]
                self.metadata[key] = value
                self.write_info()
                with self.assertRaises(ValueError):
                    publisher.validate(self.root, 'v1.2.3', 'revision')
                self.metadata[key] = old

    def test_preview_tag_rejected(self):
        with self.assertRaises(ValueError):
            publisher.validate(self.root, 'v1.2.3-preview.1', 'revision')

    def test_tampered_archive_rejected(self):
        (self.root / publisher.ARCHIVE).write_bytes(b'tampered')
        with self.assertRaises(ValueError):
            publisher.validate(self.root, 'v1.2.3', 'revision')

    def test_tampered_disk_image_rejected(self):
        (self.root / publisher.DISK_IMAGE).write_bytes(b'tampered')
        with self.assertRaises(ValueError):
            publisher.validate(self.root, 'v1.2.3', 'revision')

    def test_missing_or_duplicate_checksums_rejected(self):
        checksums = self.root / 'SHA256SUMS'
        first = checksums.read_text().splitlines()[0] + '\n'
        for content in (first, first + first):
            checksums.write_text(content)
            with self.assertRaises(ValueError):
                publisher.validate(self.root, 'v1.2.3', 'revision')

    def test_foreign_archive_or_version_rejected(self):
        for before, after in [('/download/v1.2.3/', '/download/v0.1.0/'), ('>24<', '>23<')]:
            (self.root / 'appcast.xml').write_text(self.feed.replace(before, after))
            with self.assertRaises(ValueError):
                publisher.validate(self.root, 'v1.2.3', 'revision')

    def test_publication_stages_before_latest(self):
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(self.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'revision'}), '[]', '', '']) as gh:
            publisher.main()
        self.assertEqual(gh.call_args_list[3].args[:3], ('release', 'create', 'v1.2.3'))
        self.assertIn('--draft', gh.call_args_list[3].args)
        self.assertIn('--verify-tag', gh.call_args_list[3].args)
        self.assertNotIn('--target', gh.call_args_list[3].args)
        self.assertEqual(gh.call_args_list[4].args[:3], ('release', 'edit', 'v1.2.3'))
        self.assertIn('--latest', gh.call_args_list[4].args)

    def test_moved_source_tag_never_creates_release(self):
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(self.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'other'})]) as gh:
            with self.assertRaises(ValueError):
                publisher.main()
            self.assertTrue(all(call.args[0] == 'api' for call in gh.call_args_list))

    def test_existing_release_is_not_replaced(self):
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(self.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'revision'}), json.dumps([{'tag_name': 'v1.2.3'}])]) as gh:
            with self.assertRaises(ValueError):
                publisher.main()
            self.assertTrue(all(call.args[0] == 'api' for call in gh.call_args_list))

    def test_older_build_does_not_publish(self):
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(self.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'revision'}),
                 json.dumps([{'tag_name': 'v1.2.2', 'draft': False, 'prerelease': False}]),
                 json.dumps({'assets': [{'name': 'BUILD-INFO.json', 'url': 'https://api.github.com/synthetic'}]}),
                 json.dumps({'build': '25'})]) as gh:
            with self.assertRaises(ValueError):
                publisher.main()
            self.assertEqual(gh.call_count, 5)

    def test_app_only_update_cannot_replace_a_paired_installer_offer(self):
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(self.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'revision'}),
                 json.dumps([{'tag_name': 'v1.2.2', 'draft': False, 'prerelease': False}]),
                 json.dumps({'assets': [{'name': 'BUILD-INFO.json', 'url': 'https://api.github.com/synthetic'}]}),
                 json.dumps({'build': '23', 'distribution': publisher.PAIRED})]) as gh:
            with self.assertRaisesRegex(ValueError, 'app-only update cannot replace'):
                publisher.main()
            self.assertEqual(gh.call_count, 5)
            self.assertTrue(all(call.args[0] == 'api' for call in gh.call_args_list))

    def complete_offer(self):
        # Reuse the ordinary full-archive fixture: the transition must validate
        # real embedded host selection, not just a list saying assets exist.
        from test_full_updates import FullUpdateTests
        from full_update_channels import configure_composed, names
        selected = []
        (self.root / 'SHA256SUMS').write_text('')
        for target in publisher.TARGETS:
            fixture = FullUpdateTests(); fixture.setUp(); self.addCleanup(fixture.doCleanups)
            fixture.base['sourceRevision'] = self.metadata['sourceRevision']
            fixture.manifest['target'] = target
            fixture.selection.update(target=target, asset_name='amplifier-unified-1.2.0-' + target + '.zip')
            fixture.write_manifest()
            metadata = configure_composed(fixture.app, fixture.base, fixture.selection, fixture.key)
            files = names(target)
            fixture.archive(self.root / files['archive'])
            (self.root / files['metadata']).write_text(json.dumps(metadata))
            (self.root / files['diskImage']).write_bytes(b'complete image')
            feed = self.feed.replace(publisher.ARCHIVE, files['archive']).replace(
                'length="' + str((self.root / publisher.ARCHIVE).stat().st_size) + '"',
                'length="' + str((self.root / files['archive']).stat().st_size) + '"')
            (self.root / files['feed']).write_text(feed)
            with (self.root / 'SHA256SUMS').open('a') as stream:
                for name in ('archive', 'diskImage'):
                    path = self.root / files[name]
                    stream.write(publisher.digest(path) + '  ' + path.name + '\n')
            selected.append(fixture.selection)
        (self.root / publisher.ARCHIVE).unlink()
        (self.root / publisher.DISK_IMAGE).unlink()
        self.metadata.update(distribution=publisher.COMPLETE, minimumSystemVersion='26.0', fullPackages=selected)
        self.write_info()
        (self.root / 'appcast.xml').write_bytes(publisher.informational_feed(self.root))

    def test_paired_install_can_move_to_verified_complete_downloads_without_app_only_update(self):
        self.complete_offer()
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(self.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'revision'}),
                 json.dumps([{'tag_name': 'v1.2.2', 'draft': False, 'prerelease': False}]),
                 json.dumps({'assets': [{'name': 'BUILD-INFO.json', 'url': 'https://api.github.com/synthetic'}]}),
                 json.dumps({'build': '23', 'distribution': publisher.PAIRED}), '', '']) as gh:
            publisher.main()
        self.assertEqual(gh.call_args_list[-1].args[:3], ('release', 'edit', 'v1.2.3'))
        create = gh.call_args_list[-2].args
        self.assertNotIn(str(self.root / publisher.ARCHIVE), create)
        self.assertNotIn(str(self.root / publisher.DISK_IMAGE), create)
        for row in self.metadata['fullPackages']:
            for name in publisher.names(row['target']).values():
                self.assertIn(str(self.root / name), create)
        feed = ET.fromstring((self.root / 'appcast.xml').read_bytes())
        self.assertEqual(feed.findall('.//enclosure'), [])
        self.assertEqual(feed.findtext('./channel/item/link'), publisher.ROOT + '/tag/v1.2.3')

    def test_complete_offer_refuses_app_only_feed_missing_target_or_substituted_full_host(self):
        self.complete_offer()
        offer = (self.root / 'appcast.xml').read_bytes()
        (self.root / 'appcast.xml').write_text(self.feed)
        with self.assertRaisesRegex(ValueError, 'must not install an app-only'):
            publisher.validate(self.root, 'v1.2.3', 'revision')
        (self.root / 'appcast.xml').write_bytes(offer)
        selected = self.metadata['fullPackages']
        self.metadata['fullPackages'] = selected[:1]; self.write_info()
        with self.assertRaises(ValueError):
            publisher.validate(self.root, 'v1.2.3', 'revision')
        self.metadata['fullPackages'] = selected; self.write_info()
        name = publisher.names(selected[0]['target'])['archive']
        (self.root / name).write_bytes(b'substituted app-only archive')
        with self.assertRaises(ValueError):
            publisher.validate(self.root, 'v1.2.3', 'revision')


class PairedInstallerOfferTests(unittest.TestCase):
    """Synthetic provenance/offer checks; these do not verify Apple or EdDSA signatures."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.original = self.root / 'original'
        self.package_dir = self.original / 'online-installer'
        self.evidence_dir = self.original / 'online-installer-evidence'
        self.package_dir.mkdir(parents=True)
        self.evidence_dir.mkdir()
        self.revision, self.bootstrap_source = 'a' * 40, 'b' * 40
        self.tag = 'v0.1.19'
        self.native = {'CFBundleIdentifier': 'com.microsoft.amplifier.macos',
                       'CFBundleShortVersionString': '0.1.19', 'CFBundleVersion': '20',
                       'LSMinimumSystemVersion': '26.0'}
        self.package = b'synthetic complete app and helper; not a real signed package'
        self.package_hash = hashlib.sha256(self.package).hexdigest()
        self.bootstrap = {'schemaVersion': 1, 'kind': 'amplifier-online-bootstrap-original',
                          'source': self.bootstrap_source, 'version': '0.141.45',
                          'bootstrapSHA256': 'c' * 64, 'bootstrapReceiptSHA256': 'd' * 64,
                          'producer': {'repository': publisher.INSTALLER_REPO,
                                       'source': self.bootstrap_source,
                                       'workflow': '.github/workflows/windows-private-shell.yml',
                                       'artifact': 'online-bootstrap', 'runId': '101',
                                       'attempt': 1, 'artifactId': 201,
                                       'transportSha256': 'e' * 64}}
        self.receipt = {'schemaVersion': 1, 'kind': 'amplifier-online-installer-macos',
                        'nativeSource': self.revision, 'version': '0.1.19', 'build': '20',
                        'architectures': ['arm64', 'x86_64'],
                        'workspaceApplication': '/Applications/Amplifier.app',
                        'bootstrapSource': self.bootstrap_source, 'bootstrapSHA256': 'c' * 64,
                        'bootstrapOriginal': copy.deepcopy(self.bootstrap),
                        'bootstrapOriginalSHA256': hashlib.sha256(self.json_bytes(self.bootstrap)).hexdigest(),
                        'signed': True, 'notarized': True, 'notaryRequest': 'synthetic-notary-id',
                        'asset': {'name': publisher.INSTALLER_NAME, 'sha256': self.package_hash,
                                  'size': len(self.package)}}
        self.notary = {'status': 'Accepted', 'id': 'synthetic-notary-id'}
        self.run = {'id': 301, 'run_attempt': 1, 'head_sha': self.revision,
                    'status': 'completed', 'conclusion': 'success', 'event': 'workflow_dispatch',
                    'run_started_at': '2026-12-03T12:00:00Z', 'updated_at': '2026-12-03T12:05:00Z',
                    'path': '.github/workflows/online-installer-candidate.yml',
                    'repository': {'full_name': publisher.REPO}}
        self.artifact = {'id': 401, 'expired': False, 'name': 'amplifier-online-installer-macos',
                         'created_at': '2026-12-03T12:04:00Z',
                         'digest': 'sha256:' + 'f' * 64,
                         'workflow_run': {'id': 301, 'head_sha': self.revision}}
        self.producer = {'repository': publisher.REPO, 'source': self.revision,
                         'runId': '301', 'attempt': 1, 'artifactId': 401,
                         'workflow': self.run['path'], 'artifact': self.artifact['name'],
                         'transportSha256': 'f' * 64}
        self.url = ('https://github.com/microsoft/amplifier-unified/releases/download/'
                    'v0.141.45/Amplifier-Installer.pkg')
        self.public_release = {'tag_name': 'v0.141.45', 'draft': False, 'prerelease': False,
                               'assets': [{'id': 501, 'name': publisher.INSTALLER_NAME,
                                           'browser_download_url': self.url,
                                           'digest': 'sha256:' + self.package_hash,
                                           'size': len(self.package)}]}
        self.counter = 0
        self.write_original()

    @staticmethod
    def json_bytes(value):
        return (json.dumps(value, indent=2) + '\n').encode()

    def write_original(self):
        (self.package_dir / publisher.INSTALLER_NAME).write_bytes(self.package)
        (self.package_dir / 'ONLINE-INSTALLER.json').write_bytes(self.json_bytes(self.receipt))
        (self.package_dir / 'NOTARY.json').write_bytes(self.json_bytes(self.notary))
        (self.evidence_dir / 'selected-original.json').write_bytes(self.json_bytes(self.bootstrap))

    def add_removal(self):
        self.native['AmplifierSoftwareRemovalAdmission'] = 'executable-flock-v1'
        package = self.package_dir / publisher.REMOVAL_NAME
        package.write_bytes(b'synthetic original no-payload signed removal package')
        self.receipt['removalAsset'] = {'name': publisher.REMOVAL_NAME, 'sha256': publisher.digest(package),
                                        'size': package.stat().st_size}
        self.receipt['removalNotaryRequest'] = 'synthetic-removal-notary-id'
        (self.package_dir / publisher.REMOVAL_NOTARY).write_bytes(self.json_bytes(
            {'status': 'Accepted', 'id': self.receipt['removalNotaryRequest']}))
        self.write_original()

    def prepare(self):
        self.counter += 1
        output = self.root / f'offer-{self.counter}'
        with patch.object(publisher.subprocess, 'check_output', return_value=plistlib.dumps(self.native)) as git, \
             patch.object(publisher, 'gh', side_effect=[json.dumps(self.public_release),
                 json.dumps({'sha': self.bootstrap_source})]):
            publisher.prepare_paired(self.original, output, self.revision, self.tag, self.producer)
        git.assert_called_once_with(['git', 'show', self.revision + ':Info.plist'])
        return output

    def offer(self):
        output = self.prepare()
        (output / 'appcast.xml').write_bytes(publisher.informational_feed(output))
        return output

    def publication(self, output, responses):
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG=self.tag,
                        SOURCE_REVISION=self.revision), \
             patch('sys.argv', ['publish', str(output), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps(value) for value in responses]) as gh:
            publisher.main()
        return gh

    def test_original_run_and_artifact_are_bound_before_acquisition(self):
        with patch.object(publisher, 'gh', side_effect=[json.dumps(self.run), json.dumps(self.artifact)]) as gh:
            actual = publisher.installer_original('301', '1', '401', self.revision)
        self.assertEqual(actual, self.producer)
        self.assertEqual(gh.call_args_list[0].args,
                         ('api', f'repos/{publisher.REPO}/actions/runs/301/attempts/1'))
        self.assertEqual(gh.call_args_list[1].args,
                         ('api', f'repos/{publisher.REPO}/actions/artifacts/401'))

    def test_different_failed_or_unfinished_original_is_refused(self):
        cases = [('id', 302), ('run_attempt', 2), ('head_sha', 'b' * 40),
                 ('status', 'in_progress'), ('conclusion', 'failure'), ('event', 'push'),
                 ('path', '.github/workflows/release.yml'),
                 ('repository', {'full_name': 'example/other'})]
        for field, value in cases:
            with self.subTest(field=field), \
                 patch.object(publisher, 'gh', side_effect=[json.dumps(dict(self.run, **{field: value})),
                     json.dumps(self.artifact)]):
                with self.assertRaises(ValueError):
                    publisher.installer_original('301', '1', '401', self.revision)

    def test_different_expired_or_unbound_artifact_is_refused(self):
        cases = [('id', 402), ('expired', True), ('name', 'other'), ('digest', None),
                 ('workflow_run', {'id': 302, 'head_sha': self.revision}),
                 ('workflow_run', {'id': 301, 'head_sha': 'b' * 40})]
        for field, value in cases:
            with self.subTest(field=field, value=value), \
                 patch.object(publisher, 'gh', side_effect=[json.dumps(self.run),
                     json.dumps(dict(self.artifact, **{field: value}))]):
                with self.assertRaises(ValueError):
                    publisher.installer_original('301', '1', '401', self.revision)

    def test_nonexact_original_selection_is_refused_before_network(self):
        for args in [('latest', '1', '401', self.revision), ('301', '0', '401', self.revision),
                     ('301', '1', '0', self.revision), ('301', '1', '401', 'main')]:
            with self.subTest(args=args), patch.object(publisher, 'gh') as gh:
                with self.assertRaises(ValueError):
                    publisher.installer_original(*args)
                gh.assert_not_called()

    def test_artifact_must_have_been_created_during_the_exact_attempt(self):
        cases = [('artifact', 'created_at', '2026-12-03T11:59:59Z'),
                 ('artifact', 'created_at', '2026-12-03T12:05:01Z'),
                 ('run', 'updated_at', '2026-12-03T11:59:59Z')]
        for owner, field in [('run', 'run_started_at'), ('run', 'updated_at'), ('artifact', 'created_at')]:
            for value in (None, 'not-a-time', '2026-12-03T12:04:00', 0):
                cases.append((owner, field, value))
        for owner, field, value in cases:
            with self.subTest(owner=owner, field=field, value=value):
                run, artifact = copy.deepcopy(self.run), copy.deepcopy(self.artifact)
                selected = run if owner == 'run' else artifact
                if value is None:
                    del selected[field]
                else:
                    selected[field] = value
                with patch.object(publisher, 'gh', side_effect=[json.dumps(run), json.dumps(artifact)]):
                    with self.assertRaises(ValueError):
                        publisher.installer_original('301', '1', '401', self.revision)

    def test_original_attempt_timestamps_compare_instants_across_offsets(self):
        artifact = dict(self.artifact, created_at='2026-12-03T04:04:00-08:00')
        with patch.object(publisher, 'gh', side_effect=[json.dumps(self.run), json.dumps(artifact)]):
            self.assertEqual(publisher.installer_original('301', '1', '401', self.revision), self.producer)

    def test_complete_original_becomes_informational_offer_without_copying_or_building_apps(self):
        before = {path.relative_to(self.original): path.read_bytes()
                  for path in self.original.rglob('*') if path.is_file()}
        output = self.offer()
        self.assertEqual(publisher.validate(output, self.tag, self.revision), 20)
        self.assertEqual(before, {path.relative_to(self.original): path.read_bytes()
                                  for path in self.original.rglob('*') if path.is_file()})
        self.assertEqual({path.name for path in output.iterdir()},
                         {*publisher.PAIRED_RECEIPTS, 'BUILD-INFO.json', 'SHA256SUMS', 'appcast.xml'})
        info = json.loads((output / 'BUILD-INFO.json').read_bytes())
        self.assertEqual(info['originalProducer'], self.producer)
        self.assertNotIn('softwareRemoval', info)
        self.assertEqual(info['pairedInstaller'], {'url': self.url, 'releaseTag': 'v0.141.45',
                         'assetId': 501, 'sha256': self.package_hash, 'size': len(self.package)})
        item = ET.fromstring((output / 'appcast.xml').read_bytes()).find('./channel/item')
        self.assertEqual(item.findtext(publisher.SPARKLE + 'version'), '20')
        self.assertEqual(item.findtext(publisher.SPARKLE + 'shortVersionString'), '0.1.19')
        self.assertEqual(item.findtext(publisher.SPARKLE + 'minimumSystemVersion'), '26.0')
        self.assertEqual(item.findtext('link'), self.url)
        self.assertIsNotNone(item.find(publisher.SPARKLE + 'informationalUpdate'))
        self.assertEqual(item.findall('enclosure'), [])

    def test_same_original_removal_package_is_published_without_rebuilding_or_changing_installer_link(self):
        self.add_removal()
        before = {path.relative_to(self.original): path.read_bytes()
                  for path in self.original.rglob('*') if path.is_file()}
        output = self.offer()
        self.assertEqual(publisher.validate(output, self.tag, self.revision), 20)
        self.assertEqual(before, {path.relative_to(self.original): path.read_bytes()
                                  for path in self.original.rglob('*') if path.is_file()})
        info = json.loads((output / 'BUILD-INFO.json').read_bytes())
        self.assertEqual(info['softwareRemoval'], {'url': publisher.ROOT + '/download/' + self.tag + '/'
                                                   + publisher.REMOVAL_NAME, **self.receipt['removalAsset']})
        self.assertEqual((output / publisher.REMOVAL_NAME).read_bytes(),
                         (self.package_dir / publisher.REMOVAL_NAME).read_bytes())
        self.assertEqual(info['pairedInstaller']['url'], self.url)
        sums = {row.split()[1]: row.split()[0] for row in (output / 'SHA256SUMS').read_text().splitlines()}
        self.assertEqual(set(sums), {*publisher.PAIRED_RECEIPTS, publisher.REMOVAL_NAME, publisher.REMOVAL_NOTARY})
        self.assertEqual(sums[publisher.REMOVAL_NAME], self.receipt['removalAsset']['sha256'])
        gh = self.publication(output, [{'private': False}, {'sha': self.revision}, [],
                              self.public_release, {'sha': self.bootstrap_source}, '', ''])
        create = gh.call_args_list[-2].args
        self.assertIn(str(output / publisher.REMOVAL_NAME), create)
        self.assertIn(str(output / publisher.REMOVAL_NOTARY), create)
        self.assertNotIn(str(output / publisher.INSTALLER_NAME), create)

    def test_native_removal_marker_cannot_ship_without_complete_original_remover(self):
        self.native['AmplifierSoftwareRemovalAdmission'] = 'executable-flock-v1'
        with self.assertRaises(ValueError):
            self.prepare()
        self.add_removal()
        for marker in (None, 'unrecognized-protocol'):
            with self.subTest(marker=marker):
                if marker is None:
                    self.native.pop('AmplifierSoftwareRemovalAdmission')
                else:
                    self.native['AmplifierSoftwareRemovalAdmission'] = marker
                with self.assertRaises(ValueError):
                    self.prepare()

    def test_partial_removal_receipts_or_unrecognized_asset_fields_fail_closed(self):
        self.add_removal()
        original = copy.deepcopy(self.receipt)
        for field in ('removalAsset', 'removalNotaryRequest'):
            with self.subTest(missing=field):
                self.receipt = copy.deepcopy(original)
                del self.receipt[field]
                self.write_original()
                with self.assertRaises(ValueError):
                    self.prepare()
        changes = [('name', '../Other.pkg'), ('size', True), ('size', 0),
                   ('sha256', 'latest'), ('url', 'https://example.invalid/Other.pkg')]
        for field, value in changes:
            with self.subTest(field=field, value=value):
                self.receipt = copy.deepcopy(original)
                self.receipt['removalAsset'][field] = value
                self.write_original()
                with self.assertRaises(ValueError):
                    self.prepare()

    def test_removal_requires_its_own_accepted_notary_and_unmodified_original_bytes(self):
        self.add_removal()
        path = self.package_dir / publisher.REMOVAL_NOTARY
        notary = path.read_bytes()
        for value in ({'status': 'Invalid', 'id': self.receipt['removalNotaryRequest']},
                      {'status': 'Accepted', 'id': 'other-request'},
                      {'status': 'Accepted', 'id': ['not-a-string']}, {'status': 'Accepted'}):
            with self.subTest(notary=value):
                path.write_bytes(self.json_bytes(value))
                with self.assertRaises(ValueError):
                    self.prepare()
        self.receipt['removalNotaryRequest'] = self.receipt['notaryRequest']
        self.write_original()
        path.write_bytes(self.json_bytes(self.notary))
        with self.assertRaises(ValueError):
            self.prepare()
        self.receipt['removalNotaryRequest'] = 'synthetic-removal-notary-id'
        self.write_original(); path.write_bytes(notary)
        package = self.package_dir / publisher.REMOVAL_NAME
        original = package.read_bytes()
        package.write_bytes(b'x' * len(original))
        with self.assertRaises(ValueError):
            self.prepare()
        package.unlink()
        alias = self.root / 'elsewhere.pkg'; alias.write_bytes(original)
        package.symlink_to(alias)
        with self.assertRaises(ValueError):
            self.prepare()

    def test_retained_removal_package_notary_checksums_and_url_cannot_change_before_publication(self):
        self.add_removal()
        output = self.offer()
        for name in (publisher.REMOVAL_NAME, publisher.REMOVAL_NOTARY):
            with self.subTest(name=name):
                path = output / name
                original = path.read_bytes(); path.write_bytes(original + b' ')
                with self.assertRaises(ValueError):
                    publisher.validate(output, self.tag, self.revision)
                path.write_bytes(original)
        path = output / 'BUILD-INFO.json'; original = json.loads(path.read_bytes())
        for change in (None, {'url': 'https://example.invalid/Uninstaller.pkg'}, {'size': 1}):
            with self.subTest(change=change):
                info = copy.deepcopy(original)
                if change is None:
                    del info['softwareRemoval']
                else:
                    info['softwareRemoval'].update(change)
                path.write_bytes(self.json_bytes(info))
                with self.assertRaises(ValueError):
                    publisher.validate(output, self.tag, self.revision)

    def test_app_helper_source_build_and_universal_identity_must_match_tag(self):
        original = copy.deepcopy(self.receipt)
        cases = [('nativeSource', 'b' * 40), ('build', '19'), ('version', '0.1.18'),
                 ('architectures', ['arm64']), ('workspaceApplication', '/Applications/Other.app'),
                 ('signed', False), ('notarized', False)]
        for field, value in cases:
            with self.subTest(field=field):
                self.receipt = dict(original, **{field: value})
                self.write_original()
                with self.assertRaises(ValueError):
                    self.prepare()

    def test_tag_plist_and_producer_source_must_agree(self):
        original = self.native.copy()
        for field, value in [('CFBundleShortVersionString', '0.1.18'),
                             ('CFBundleVersion', '19'), ('CFBundleIdentifier', 'com.example.other')]:
            with self.subTest(field=field):
                self.native = dict(original, **{field: value})
                with self.assertRaises(ValueError):
                    self.prepare()
        self.native = original
        self.producer['source'] = 'b' * 40
        with self.assertRaises(ValueError):
            self.prepare()

    def test_acquired_package_tamper_or_alias_is_refused(self):
        package = self.package_dir / publisher.INSTALLER_NAME
        package.write_bytes(b'x' * len(self.package))
        with self.assertRaises(ValueError):
            self.prepare()
        package.unlink()
        target = self.root / 'elsewhere.pkg'
        target.write_bytes(self.package)
        package.symlink_to(target)
        with self.assertRaises(ValueError):
            self.prepare()

    def test_bootstrap_original_must_keep_exact_receipt_bytes_and_source_binding(self):
        original = copy.deepcopy(self.bootstrap)
        for field, value in [('source', 'e' * 40), ('bootstrapSHA256', 'e' * 64),
                             ('bootstrapReceiptSHA256', 'f' * 64), ('version', '0.141.44')]:
            with self.subTest(field=field):
                self.bootstrap = dict(original, **{field: value})
                self.write_original()
                with self.assertRaises(ValueError):
                    self.prepare()
        self.bootstrap = original
        self.write_original()
        selected = self.evidence_dir / 'selected-original.json'
        selected.write_bytes(selected.read_bytes() + b' ')
        with self.assertRaises(ValueError):
            self.prepare()

    def test_notary_status_and_request_must_match_the_package(self):
        for notary in ({'status': 'In Progress', 'id': 'synthetic-notary-id'},
                       {'status': 'Accepted', 'id': 'another-request'},
                       {'status': 'Accepted'}):
            with self.subTest(notary=notary):
                self.notary = notary
                self.write_original()
                with self.assertRaises(ValueError):
                    self.prepare()

    def test_public_asset_must_be_the_original_immutable_bytes_and_url(self):
        original = copy.deepcopy(self.public_release)
        for field, value in [('digest', 'sha256:' + '0' * 64), ('size', len(self.package) + 1),
                             ('browser_download_url', 'https://example.invalid/Amplifier-Installer.pkg'),
                             ('browser_download_url', self.url.replace('/download/v0.141.45/', '/latest/download/'))]:
            with self.subTest(field=field, value=value):
                self.public_release = copy.deepcopy(original)
                self.public_release['assets'][0][field] = value
                with self.assertRaises(ValueError):
                    self.prepare()

    def test_unpublished_duplicate_or_retargeted_public_package_is_refused(self):
        original = copy.deepcopy(self.public_release)
        for field, value in [('draft', True), ('prerelease', True), ('tag_name', 'v0.141.44'),
                             ('assets', []), ('assets', original['assets'] * 2)]:
            with self.subTest(field=field):
                self.public_release = dict(original, **{field: value})
                with self.assertRaises(ValueError):
                    self.prepare()
        with patch.object(publisher, 'gh', side_effect=[json.dumps(original), json.dumps({'sha': 'e' * 40})]):
            with self.assertRaises(ValueError):
                publisher.published_installer(self.receipt, self.bootstrap)

    def test_changed_retained_records_and_checksum_inventory_are_refused(self):
        output = self.offer()
        for name in publisher.PAIRED_RECEIPTS:
            with self.subTest(name=name):
                path = output / name
                original = path.read_bytes()
                path.write_bytes(original + b' ')
                with self.assertRaises(ValueError):
                    publisher.validate(output, self.tag, self.revision)
                path.write_bytes(original)
        sums = output / 'SHA256SUMS'
        original = sums.read_text().splitlines()
        for rows in (original[:-1], original + original[:1], original[:1] * len(original)):
            with self.subTest(rows=rows):
                sums.write_text('\n'.join(rows) + '\n')
                with self.assertRaises(ValueError):
                    publisher.validate(output, self.tag, self.revision)

    def test_paired_offer_requires_exact_positive_producer_ids(self):
        output = self.offer()
        path = output / 'BUILD-INFO.json'
        original = json.loads(path.read_bytes())
        for field in ('runId', 'attempt', 'artifactId'):
            for value in (0, -1, True, 'latest', '1.5', None):
                with self.subTest(field=field, value=value):
                    info = copy.deepcopy(original)
                    info['originalProducer'][field] = value
                    path.write_bytes(self.json_bytes(info))
                    with self.assertRaises(ValueError):
                        publisher.validate(output, self.tag, self.revision)

    def test_informational_offer_refuses_install_enclosure_delta_or_ambiguous_items(self):
        output = self.offer()
        original = (output / 'appcast.xml').read_bytes()
        for kind in ('package-enclosure', 'application-enclosure', 'delta', 'second-item', 'no-info', 'second-link'):
            with self.subTest(kind=kind):
                root = ET.fromstring(original)
                item = root.find('./channel/item')
                if kind.endswith('enclosure'):
                    ET.SubElement(item, 'enclosure', {'url': self.url,
                        publisher.SPARKLE + 'installationType': kind.split('-')[0]})
                elif kind == 'delta':
                    ET.SubElement(item, publisher.SPARKLE + 'deltas')
                elif kind == 'second-item':
                    root.find('channel').append(copy.deepcopy(item))
                elif kind == 'no-info':
                    item.remove(item.find(publisher.SPARKLE + 'informationalUpdate'))
                else:
                    ET.SubElement(item, 'link').text = self.url
                (output / 'appcast.xml').write_bytes(ET.tostring(root))
                with self.assertRaises(ValueError):
                    publisher.validate(output, self.tag, self.revision)

    def test_informational_offer_keeps_native_version_os_floor_and_exact_link(self):
        output = self.offer()
        original = (output / 'appcast.xml').read_bytes()
        for field, value in [(publisher.SPARKLE + 'version', '19'),
                             (publisher.SPARKLE + 'shortVersionString', '0.1.18'),
                             (publisher.SPARKLE + 'minimumSystemVersion', '12.0'),
                             ('link', 'https://example.invalid/package.pkg')]:
            with self.subTest(field=field):
                root = ET.fromstring(original)
                root.find('./channel/item/' + field).text = value
                (output / 'appcast.xml').write_bytes(ET.tostring(root))
                with self.assertRaises(ValueError):
                    publisher.validate(output, self.tag, self.revision)

    def test_paired_publication_rechecks_original_public_asset_before_latest(self):
        output = self.offer()
        gh = self.publication(output, [{'private': False}, {'sha': self.revision}, [],
                              self.public_release, {'sha': self.bootstrap_source}, '', ''])
        create, promote = gh.call_args_list[-2:]
        self.assertEqual(create.args[:3], ('release', 'create', self.tag))
        self.assertIn('--draft', create.args)
        self.assertIn('--verify-tag', create.args)
        self.assertNotIn(str(output / publisher.ARCHIVE), create.args)
        self.assertNotIn(str(output / publisher.INSTALLER_NAME), create.args)
        self.assertIn(str(output / 'appcast.xml'), create.args)
        self.assertEqual(promote.args[:3], ('release', 'edit', self.tag))
        self.assertIn('--latest', promote.args)
        changed = copy.deepcopy(self.public_release)
        changed['assets'][0]['digest'] = 'sha256:' + '0' * 64
        with self.assertRaises(ValueError):
            self.publication(output, [{'private': False}, {'sha': self.revision}, [],
                                     changed, {'sha': self.bootstrap_source}])

    def test_paired_offer_keeps_immutable_tag_and_backward_build_guards(self):
        output = self.offer()
        cases = [[{'private': False}, {'sha': 'b' * 40}],
                 [{'private': False}, {'sha': self.revision}, [{'tag_name': self.tag}]]]
        for build in ('20', '21'):
            cases.append([{'private': False}, {'sha': self.revision},
                          [{'tag_name': 'v0.1.18', 'draft': False, 'prerelease': False}],
                          {'assets': [{'name': 'BUILD-INFO.json', 'url': 'https://api.github.com/synthetic'}]},
                          {'build': build}])
        for responses in cases:
            with self.subTest(responses=responses), \
                 patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG=self.tag, SOURCE_REVISION=self.revision), \
                 patch('sys.argv', ['publish', str(output), 'notes.md']), \
                 patch.object(publisher, 'gh', side_effect=[json.dumps(row) for row in responses]) as gh:
                with self.assertRaises(ValueError):
                    publisher.main()
                self.assertTrue(all(call.args[0] == 'api' for call in gh.call_args_list))

    def test_paired_offer_cannot_drop_an_existing_full_channel(self):
        output = self.offer()
        selection = {'target': 'darwin-aarch64', 'version': '1.2.0', 'source': 'b' * 40,
                     'archive_sha256': 'c' * 64, 'manifest_sha256': 'd' * 64,
                     'asset_name': 'amplifier-unified-1.2.0-darwin-aarch64.zip'}
        with self.assertRaisesRegex(ValueError, 'remove an existing'):
            self.publication(output, [{'private': False}, {'sha': self.revision},
                [{'tag_name': 'v0.1.18', 'draft': False, 'prerelease': False}],
                {'assets': [{'name': 'BUILD-INFO.json', 'url': 'https://api.github.com/synthetic'}]},
                {'build': '19', 'fullPackages': [selection]}])

    def test_paired_workflow_uses_only_original_acquisition_and_feed_signing(self):
        workflow = (Path(__file__).parents[1] / '.github/workflows/release.yml').read_text()
        build = workflow.split('\n  build:\n', 1)[1].split('\n  paired-offer:\n', 1)[0]
        paired = workflow.split('\n  paired-offer:\n', 1)[1].split('\n  publish:\n', 1)[0]
        self.assertIn("if: inputs.paired_installer_run == ''", build)
        self.assertIn("if: inputs.paired_installer_run != ''", paired)
        self.assertIn('check-paired-original', paired)
        self.assertIn('prepare-paired', paired)
        self.assertIn('generate-appcast.sh --paired-installer-offer', paired)
        self.assertIn('spctl --assess --type install', paired)
        self.assertIn('spctl --assess --type install --verbose=2 dist/Amplifier-Uninstaller.pkg', paired)
        self.assertIn('dist/NOTARY-UNINSTALLER.json', paired)
        for command in ('build-app.sh', 'swift build', 'package-online-installer.py',
                        'package-full-release.py', 'sign-app.sh', 'notarize-app.sh'):
            with self.subTest(command=command):
                self.assertNotIn(command, paired)


if __name__ == '__main__':
    unittest.main()
