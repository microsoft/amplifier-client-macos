"""Exact-channel/full-payload publication checks, without real signing or network."""
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from full_update_channels import configure_composed, feed_url, names, preserve_channels, validate_archive
import test_public_release

spec = importlib.util.spec_from_file_location('select_full_hosts', Path(__file__).with_name('select-full-hosts.py'))
selector = importlib.util.module_from_spec(spec); spec.loader.exec_module(selector)


class FullUpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.app = self.root / 'Amplifier.app'
        self.resources = self.app / 'Contents/Resources'
        self.host = self.resources / 'Host'; self.host.mkdir(parents=True)
        self.base = {'product': 'Amplifier for Mac', 'bundleIdentifier': 'com.microsoft.amplifier.macos',
                     'version': '1.2.3', 'build': '24', 'sourceRevision': 'a' * 40,
                     'notarizationRequired': True, 'diskImageNotarizationRequired': True,
                     'updateFeed': test_public_release.publisher.FEED}
        self.manifest = {'product': 'amplifier-unified', 'target': 'darwin-aarch64', 'version': '1.2.0',
                         'source': 'b' * 40, 'build_inputs': {'signing': {
                         'kind': 'macos-codesign', 'adHoc': False, 'identity': 'Developer ID Application: Test'}}}
        self.selection = {'version': '1.2.0', 'source': 'b' * 40, 'target': 'darwin-aarch64',
                          'asset_name': 'amplifier-unified-1.2.0-darwin-aarch64.zip',
                          'archive_sha256': hashlib.sha256(b'original canonical host ZIP').hexdigest()}
        (self.host / 'host.zip').write_bytes(b'original canonical host ZIP')
        self.write_manifest()
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': self.base['bundleIdentifier'], 'CFBundleVersion': '24',
            'CFBundleShortVersionString': '1.2.3', 'SUFeedURL': self.base['updateFeed']}))
        self.key = base64.b64encode(bytes(32)).decode()

    def write_manifest(self):
        raw = json.dumps(self.manifest).encode()
        (self.host / 'host.manifest.json').write_bytes(raw)
        self.selection['manifest_sha256'] = hashlib.sha256(raw).hexdigest()
        (self.host / 'delivery.json').write_text(json.dumps(dict(self.selection, schema_version=1)))

    def archive(self, path):
        with zipfile.ZipFile(path, 'w') as package:
            for file in self.app.rglob('*'):
                if file.is_file():
                    package.write(file, file.relative_to(self.root))

    def test_composition_keeps_original_host_bytes_and_changes_only_full_copy_feed(self):
        metadata = configure_composed(self.app, self.base, self.selection, self.key)
        info = plistlib.loads((self.app / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['SUFeedURL'], feed_url('darwin-aarch64'))
        self.assertEqual(self.base['updateFeed'], test_public_release.publisher.FEED)
        self.assertEqual((self.host / 'host.zip').read_bytes(), b'original canonical host ZIP')
        archive = self.root / 'complete.zip'; self.archive(archive)
        validate_archive(archive, metadata)
        info['SUFeedURL'] = self.base['updateFeed']
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info)); self.archive(archive)
        with self.assertRaisesRegex(ValueError, 'preserve its update channel'):
            validate_archive(archive, metadata)

    def test_ad_hoc_host_never_becomes_public_by_signing_just_the_outer_app(self):
        self.manifest['build_inputs']['signing']['adHoc'] = True; self.write_manifest()
        with self.assertRaisesRegex(ValueError, 'Developer ID'):
            configure_composed(self.app, self.base, self.selection, self.key)

    def test_changed_or_wrong_target_host_is_rejected_before_outer_signing(self):
        (self.host / 'host.zip').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'archive changed'):
            configure_composed(self.app, self.base, self.selection, self.key)
        other = dict(self.selection, target='darwin-x86_64', asset_name='amplifier-unified-1.2.0-darwin-x86_64.zip')
        with self.assertRaisesRegex(ValueError, 'does not match'):
            configure_composed(self.app, self.base, other, self.key)

    def test_later_client_release_cannot_remove_full_channel_or_downgrade_host(self):
        with self.assertRaisesRegex(ValueError, 'remove an existing'):
            preserve_channels([self.selection], [])
        older = dict(self.selection, version='1.1.0', asset_name='amplifier-unified-1.1.0-darwin-aarch64.zip')
        with self.assertRaisesRegex(ValueError, 'downgrade'):
            preserve_channels([self.selection], [older])
        preserve_channels([self.selection], [self.selection])

    def test_ordinary_release_reselects_exact_prior_host_without_requiring_input(self):
        with patch.object(selector, 'published_host', return_value=self.selection) as selected:
            self.assertEqual(selector.select('', [self.selection]), [self.selection])
        selected.assert_called_once_with('v1.2.0', 'darwin-aarch64')
        with patch.object(selector, 'published_host', return_value=dict(self.selection, archive_sha256='f' * 64)):
            with self.assertRaisesRegex(ValueError, 'selection changed'):
                selector.select('', [self.selection])

    def published_host(self, changes=None, *, manifest=None, source=None):
        raw = (self.host / 'host.manifest.json').read_bytes() if manifest is None else manifest
        assets = []
        for name, sha in ((self.selection['asset_name'], self.selection['archive_sha256']),
                          (self.selection['asset_name'].replace('.zip', '.manifest.json'),
                           self.selection['manifest_sha256'])):
            row = {'name': name, 'url': 'https://api.github.com/synthetic/' + name,
                   'digest': 'sha256:' + sha}
            if changes and name in changes:
                row.update(changes[name])
            assets.append(row)
        with patch.object(selector, 'gh', side_effect=[
                json.dumps({'draft': False, 'prerelease': False, 'assets': assets}),
                json.dumps({'sha': source or self.selection['source']}), raw]):
            return selector.published_host('v1.2.0', self.selection['target'])

    def test_published_host_uses_asset_digests_without_replacing_release_checksums(self):
        self.assertEqual(self.published_host(), self.selection)

    def test_published_host_requires_each_exact_sha256_asset_digest(self):
        for name in (self.selection['asset_name'], self.selection['asset_name'].replace('.zip', '.manifest.json')):
            for value in (None, '', 'md5:' + 'a' * 32, 'sha256:' + 'A' * 64, 'sha256:' + 'a' * 63):
                with self.subTest(name=name, digest=value), self.assertRaisesRegex(ValueError, 'GitHub SHA256 digest'):
                    self.published_host({name: {'digest': value}})

    def test_published_host_rejects_manifest_bytes_or_tag_source_mismatch(self):
        with self.assertRaisesRegex(ValueError, 'published asset digest'):
            self.published_host(manifest=(self.host / 'host.manifest.json').read_bytes() + b'\n')
        with self.assertRaisesRegex(ValueError, 'exact released Developer ID'):
            self.published_host(source='c' * 40)
        self.manifest['build_inputs']['signing']['adHoc'] = True
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, 'exact released Developer ID'):
            self.published_host()

    def test_publisher_will_not_switch_latest_to_a_release_missing_an_existing_full_feed(self):
        original = test_public_release.PublicationTests('test_expected_artifact')
        original.setUp(); self.addCleanup(original.doCleanups)
        publisher = test_public_release.publisher
        with patch.dict(os.environ, GH_TOKEN='synthetic', RELEASE_TAG='v1.2.3', SOURCE_REVISION='revision'), \
             patch('sys.argv', ['publish', str(original.root), 'notes.md']), \
             patch.object(publisher, 'gh', side_effect=[json.dumps({'private': False}),
                 json.dumps({'sha': 'revision'}),
                 json.dumps([{'tag_name': 'v1.2.2', 'draft': False, 'prerelease': False}]),
                 json.dumps({'assets': [{'name': 'BUILD-INFO.json', 'url': 'https://api.github.com/synthetic'}]}),
                 json.dumps({'build': '23', 'fullPackages': [self.selection]})]) as gh:
            with self.assertRaisesRegex(ValueError, 'remove an existing'):
                publisher.main()
            self.assertTrue(all(call.args[0] == 'api' for call in gh.call_args_list))

    def test_publisher_accepts_full_channel_and_rejects_client_archive_substitution(self):
        original = test_public_release.PublicationTests('test_expected_artifact')
        original.setUp(); self.addCleanup(original.doCleanups)
        output = original.root
        # Preserve the base fixture's exact client source for this release.
        self.base['sourceRevision'] = original.metadata['sourceRevision']
        full = configure_composed(self.app, self.base, self.selection, self.key)
        files = names(self.selection['target'])
        self.archive(output / files['archive'])
        (output / files['diskImage']).write_bytes(b'full disk image')
        (output / files['metadata']).write_text(json.dumps(full))
        feed = original.feed.replace(test_public_release.publisher.ARCHIVE, files['archive']).replace(
            'length="' + str((output / test_public_release.publisher.ARCHIVE).stat().st_size) + '"',
            'length="' + str((output / files['archive']).stat().st_size) + '"')
        (output / files['feed']).write_text(feed)
        original.metadata['fullPackages'] = [self.selection]; original.write_info()
        with (output / 'SHA256SUMS').open('a') as stream:
            for key in ('archive', 'diskImage'):
                path = output / files[key]
                stream.write(hashlib.sha256(path.read_bytes()).hexdigest() + '  ' + path.name + '\n')
        self.assertEqual(test_public_release.publisher.validate(output, 'v1.2.3', 'revision'), 24)
        (output / files['feed']).write_text(original.feed)
        with self.assertRaisesRegex(ValueError, 'Full appcast'):
            test_public_release.publisher.validate(output, 'v1.2.3', 'revision')


if __name__ == '__main__':
    unittest.main()
