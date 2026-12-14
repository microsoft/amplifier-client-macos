"""Synthetic feed checks and real local Git pushes; no signing or live publication."""
import argparse
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('publish_channel_feeds', ROOT / 'scripts/publish-channel-feeds.py')
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)
TAG = 'v0.1.28'


def digest(data):
    return 'sha256:' + hashlib.sha256(data).hexdigest()


def signed(content):
    signature = base64.b64encode(bytes(range(64)))
    return content + b'<!-- sparkle-signatures:\nedSignature: ' + signature + b'\nlength: ' + str(len(content)).encode() + b'\n-->\n'


def feed(name, version='0.1.28', build='29'):
    target = publisher.TARGETS[publisher.FEEDS.index(name)]
    return signed(f'''<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
<channel><item><title>Amplifier — synthetic fixture</title>
<sparkle:shortVersionString>{version}</sparkle:shortVersionString>
<sparkle:version>{build}</sparkle:version>
<enclosure url="https://github.com/{publisher.REPO}/releases/download/v{version}/Amplifier-macOS-full-{target}.zip" />
</item></channel></rss>
'''.encode())


class FeedValidationTests(unittest.TestCase):
    def test_preserves_original_bytes_and_requires_sha256(self):
        for name in publisher.FEEDS:
            data = feed(name)
            self.assertEqual(publisher.verify_feed(data, digest(data), TAG, name), 29)
            for checksum in (None, '', 'sha256:' + '0' * 64, 'sha512:' + 'a' * 64):
                with self.subTest(checksum=checksum), self.assertRaisesRegex(ValueError, 'SHA-256'):
                    publisher.verify_feed(data, checksum, TAG, name)

    def test_rejects_wrong_version_missing_build_and_wrong_architecture(self):
        name = publisher.FEEDS[0]
        for data in (feed(name, version='0.1.27'), feed(name, build=''),
                     feed(name, build='0'), feed(name, build='not-a-build'),
                     feed(publisher.FEEDS[1])):
            with self.subTest(data=data), self.assertRaises(ValueError):
                publisher.verify_feed(data, digest(data), TAG, name)
        for tag in ('0.1.28', 'v0.1.28-beta', '../v0.1.28'):
            with self.assertRaises(ValueError):
                publisher.verify_feed(feed(name), digest(feed(name)), tag, name)

    def test_signature_block_is_present_complete_and_binds_exact_content_length(self):
        name = publisher.FEEDS[0]
        data = feed(name)
        content = data.split(b'<!-- sparkle-signatures:')[0]
        for damaged in (content, data.replace(b'length: ', b'length: 1'),
                        data.replace(base64.b64encode(bytes(range(64))), b'YWJj'),
                        data + b'<!-- trailing edit -->', data + data[data.index(b'<!-- sparkle-signatures:'):]):
            # Recompute only to isolate the structural check, not bypass it.
            with self.subTest(damaged=damaged), self.assertRaises(ValueError):
                publisher.verify_feed(damaged, digest(damaged), TAG, name)

    def test_remote_uses_exact_release_asset_metadata_and_bytes(self):
        assets = [dict(id=index + 1, name=name, digest=digest(feed(name)))
                  for index, name in enumerate(publisher.FEEDS)]
        release = dict(tag_name=TAG, draft=False, prerelease=False, assets=assets)
        with patch.object(publisher, 'gh', side_effect=[json.dumps(release).encode(), *(feed(n) for n in publisher.FEEDS)]) as gh:
            result = publisher.load_feeds(TAG)
        self.assertEqual(result, {name: feed(name) for name in publisher.FEEDS})
        self.assertEqual(gh.call_args_list[1].args,
                         ('api', f'repos/{publisher.REPO}/releases/assets/1', '-H', 'Accept: application/octet-stream'))
        assets[0]['digest'] = 'sha256:' + '0' * 64
        with patch.object(publisher, 'gh', side_effect=[json.dumps(release).encode(), feed(publisher.FEEDS[0])]):
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                publisher.load_feeds(TAG)

    def test_remote_refuses_unpublished_mismatched_or_incomplete_release(self):
        for changes in ({'draft': True}, {'prerelease': True}, {'tag_name': 'v0.1.27'}, {}):
            release = dict(tag_name=TAG, draft=False, prerelease=False, assets=[])
            release.update(changes)
            with patch.object(publisher, 'gh', return_value=json.dumps(release).encode()):
                with self.assertRaises(ValueError):
                    publisher.load_feeds(TAG)

    def test_local_manifest_required_and_verified_for_both_architectures(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            originals = {name: feed(name) for name in publisher.FEEDS}
            for name, data in originals.items():
                (directory / name).write_bytes(data)
            manifest = directory / 'SHA256SUMS'
            with self.assertRaises(FileNotFoundError):
                publisher.load_feeds(TAG, local_dir=directory)
            checksums = ''.join(digest(data)[7:] + '  ' + name + '\n' for name, data in originals.items())
            manifest.write_text(checksums)
            self.assertEqual(publisher.load_feeds(TAG, local_dir=directory), originals)
            self.assertEqual({n: (directory / n).read_bytes() for n in originals}, originals)
            manifest.write_text(checksums.splitlines()[0] + '\n')
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                publisher.load_feeds(TAG, local_dir=directory)
            manifest.write_text(checksums + checksums)
            with self.assertRaisesRegex(ValueError, 'Duplicate'):
                publisher.load_feeds(TAG, local_dir=directory)
            manifest.write_text(checksums)
            (directory / publisher.FEEDS[1]).write_bytes(b'changed')
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                publisher.load_feeds(TAG, local_dir=directory)

    def test_mismatched_architecture_builds_are_rejected(self):
        assets = [dict(id=index + 1, name=name, digest=digest(feed(name, build=str(29 + index))))
                  for index, name in enumerate(publisher.FEEDS)]
        release = dict(tag_name=TAG, draft=False, prerelease=False, assets=assets)
        with patch.object(publisher, 'gh', side_effect=[
                json.dumps(release).encode(), *(feed(n, build=str(29 + i)) for i, n in enumerate(publisher.FEEDS))]):
            with self.assertRaisesRegex(ValueError, 'same native build'):
                publisher.load_feeds(TAG)


class LocalPublicationTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.remote = root / 'remote.git'
        self.git('init', '--bare', str(self.remote))
        seed = root / 'seed'
        self.git('init', '-b', 'release-channels', str(seed))
        (seed / 'untouched.txt').write_text('Other platform/channel data\n')
        self.git('-C', str(seed), 'add', '.')
        self.git('-C', str(seed), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                 'commit', '-m', 'Seed')
        self.git('-C', str(seed), 'push', str(self.remote), 'HEAD:refs/heads/release-channels')
        self.target = self.remote.as_uri()  # file:// makes depth=1 effective.
        self.feeds = {name: feed(name) for name in publisher.FEEDS}

    def git(self, *args):
        return subprocess.check_output(['git', *args], text=True, stderr=subprocess.PIPE).strip()

    def remote_git(self, *args):
        return self.git('--git-dir=' + str(self.remote), *args)

    def test_multi_channel_push_identical_bytes_and_idempotent_noop(self):
        self.assertTrue(publisher.publish(self.feeds, TAG, self.target))
        head = self.remote_git('rev-parse', 'release-channels')
        self.assertEqual(self.remote_git('log', '-1', '--format=%s', head),
                         'Publish signed Mac 0.1.28 update feeds')
        self.assertEqual(self.remote_git('rev-list', '--count', head), '2')
        for channel in publisher.CHANNELS:
            for name, data in self.feeds.items():
                actual = subprocess.check_output(['git', '--git-dir=' + str(self.remote),
                                                  'show', f'{head}:macos/{channel}/{name}'])
                self.assertEqual(actual, data)
        self.assertEqual(self.remote_git('show', head + ':untouched.txt'), 'Other platform/channel data')
        with patch.object(publisher, 'git', wraps=publisher.git) as git:
            self.assertFalse(publisher.publish(self.feeds, TAG, self.target))
        self.assertFalse(any('push' in call.args or 'commit' in call.args for call in git.call_args_list))
        self.assertEqual(self.remote_git('rev-parse', 'release-channels'), head)

    def test_selected_channels_only_and_downgrade_or_same_build_mutation_refused(self):
        self.assertTrue(publisher.publish(self.feeds, TAG, self.target, selected_channels=['preview']))
        head = self.remote_git('rev-parse', 'release-channels')
        paths = self.remote_git('ls-tree', '-r', '--name-only', head)
        self.assertIn('macos/preview/', paths)
        self.assertNotIn('macos/experimental/', paths)
        self.assertNotIn('macos/recommended/', paths)
        for build in ('28', '29'):
            older = {name: feed(name, version='0.1.27', build=build) for name in publisher.FEEDS}
            with self.assertRaisesRegex(ValueError, 'backward or changed same-build'):
                publisher.publish(older, 'v0.1.27', self.target, selected_channels=['preview'])
            self.assertEqual(self.remote_git('rev-parse', 'release-channels'), head)

    def test_cli_dry_run_never_clones_or_pushes(self):
        with patch.object(publisher, 'load_feeds', return_value=self.feeds), patch.object(publisher, 'publish') as publish:
            with patch('sys.argv', ['publish-channel-feeds.py', '--tag', TAG, '--dry-run']):
                publisher.main()
        publish.assert_not_called()

    def test_git_line_ending_normalization_cannot_change_signed_bytes(self):
        checkout = Path(self.temporary.name) / 'attributes'
        self.git('clone', '--branch', 'release-channels', self.target, str(checkout))
        (checkout / '.gitattributes').write_text('*.xml text\n')
        self.git('-C', str(checkout), 'add', '.gitattributes')
        self.git('-C', str(checkout), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                 'commit', '-m', 'Normalize XML in fixture')
        self.git('-C', str(checkout), 'push', 'origin', 'release-channels')
        before = self.remote_git('rev-parse', 'release-channels')
        crlf = {name: signed(data.split(b'<!-- sparkle-signatures:')[0].replace(b'\n', b'\r\n'))
                for name, data in self.feeds.items()}
        for name, data in crlf.items():
            publisher.verify_feed(data, digest(data), TAG, name)
        with self.assertRaisesRegex(ValueError, 'Git filters changed signed feed bytes'):
            publisher.publish(crlf, TAG, self.target)
        self.assertEqual(self.remote_git('rev-parse', 'release-channels'), before)

    def test_invalid_channels_or_partial_pair_refused_before_clone(self):
        for selected in ('preview,preview', '../preview', '', 'unknown'):
            with self.assertRaises(argparse.ArgumentTypeError):
                publisher.channels(selected)
        with self.assertRaises(ValueError):
            publisher.publish({publisher.FEEDS[0]: self.feeds[publisher.FEEDS[0]]}, TAG, self.target)


class WorkflowTests(unittest.TestCase):
    def test_post_release_step_references_automatic_sync_without_pat_warning(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text()
        self.assertLess(workflow.index('run: python3 scripts/publish-public.py'),
                        workflow.index('- name: Note automatic Mac channel feed sync'))
        self.assertNotIn('RELEASE_CHANNELS_TOKEN', workflow)
        self.assertNotIn('::warning::', workflow)
        self.assertIn('Sync Mac channel feeds', workflow)
        self.assertIn('gh workflow run sync-mac-channel-feeds.yml --repo microsoft/amplifier-unified -f tag=%s', workflow)
        self.assertIn('`python3 scripts/publish-channel-feeds.py --tag %s`', workflow)
        self.assertIn('>> "$GITHUB_STEP_SUMMARY"', workflow)

    def test_post_release_summary_records_automatic_sync_and_manual_trigger(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text()
        step = workflow.split('- name: Note automatic Mac channel feed sync', 1)[1]
        script = textwrap.dedent(step.split('run: |\n', 1)[1])
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'release-assets').mkdir()
            (root / 'release-assets' / publisher.FEEDS[0]).write_bytes(b'artifact-presence-only')
            summary = root / 'summary'
            env = dict(os.environ, RELEASE_TAG=TAG, GITHUB_STEP_SUMMARY=str(summary))
            result = subprocess.run(['bash', '-e', '-c', script], cwd=root, env=env, text=True,
                                    capture_output=True, check=True)
            self.assertEqual(result.stdout, '')
            body = summary.read_text()
            self.assertIn('Sync Mac channel feeds', body)
            self.assertIn(f'`gh workflow run sync-mac-channel-feeds.yml --repo microsoft/amplifier-unified -f tag={TAG}`', body)
            self.assertIn(f'`python3 scripts/publish-channel-feeds.py --tag {TAG}`', body)


if __name__ == '__main__':
    unittest.main()