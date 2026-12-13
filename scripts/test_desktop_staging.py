import importlib.util
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import call, patch

SPEC = importlib.util.spec_from_file_location('desktop_staging', Path(__file__).with_name('stage-desktop-app.py'))
OWNER = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(OWNER)


class DesktopStagingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(); self.addCleanup(temporary.cleanup)
        self.settings = Path(temporary.name)
        (self.settings / 'assets').mkdir()
        (self.settings / 'native-settings.html').write_text('<script type="module" src="./assets/settings.js"></script>')
        (self.settings / 'assets/settings.js').write_text('window.settingsReady = true;')
        (self.settings / 'build.json').write_text(json.dumps({'version': '0.3.3', 'id': 'd' * 16}))
        self.environment = {'AMPLIFIER_SETTINGS_DIRECTORY': str(self.settings), 'AMPLIFIER_SETTINGS_SOURCE': 'c' * 40}

    def test_shared_settings_requires_complete_exact_input_and_canonical_receipt(self):
        with self.assertRaisesRegex(ValueError, 'Provide the prepared'):
            OWNER.settings_input(None)
        with self.assertRaisesRegex(ValueError, 'exact shared client source'):
            OWNER.settings_input(self.settings)
        files, metadata = OWNER.settings_input(self.settings, 'c' * 40)
        self.assertEqual(metadata['sourceRevision'], 'c' * 40)
        self.assertEqual({name for _, name in files}, {'native-settings.html', 'build.json', 'assets/settings.js'})
        receipt = {'source': {'repository': 'https://github.com/microsoft/amplifier-client-web', 'revision': 'c' * 40},
            'build': json.loads((self.settings / 'build.json').read_text()),
            'assets': {name: {'sha256': hashlib.sha256(path.read_bytes()).hexdigest(), 'bytes': path.stat().st_size}
                       for path, name in files}}
        (self.settings / 'client-component.json').write_text(json.dumps(receipt))
        self.assertEqual(OWNER.settings_input(self.settings)[1]['sourceRevision'], 'c' * 40)
        with self.assertRaisesRegex(ValueError, 'selected client source'):
            OWNER.settings_input(self.settings, 'e' * 40)
        (self.settings / 'assets/settings.js').write_text('different')
        with self.assertRaisesRegex(ValueError, 'differs from its canonical receipt'):
            OWNER.settings_input(self.settings)
        (self.settings / 'native-settings.html').unlink()
        with self.assertRaisesRegex(ValueError, 'native-settings.html'):
            OWNER.settings_input(self.settings, 'c' * 40)

    def test_signed_consumer_app_requires_the_existing_update_configuration(self):
        self.assertEqual(OWNER.validate_updates({}, required=False), {})
        with self.assertRaises(ValueError):
            OWNER.validate_updates({}, required=True)
        feed = {'AMPLIFIER_UPDATE_FEED_URL': 'https://example.com/appcast.xml'}
        with self.assertRaises(ValueError):
            OWNER.validate_updates(feed, required=True)
        config = OWNER.validate_updates({**feed,
            'AMPLIFIER_UPDATE_PUBLIC_KEY': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='}, required=True)
        self.assertEqual(config['SUFeedURL'], feed['AMPLIFIER_UPDATE_FEED_URL'])
        self.assertTrue(config['SURequireSignedFeed'])

    def test_archive_and_online_package_share_complete_native_app_layout(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            binaries = root / 'bin'; binaries.mkdir()
            (binaries / 'Amplifier').write_bytes(b'native executable')
            (binaries / 'Amplifier').chmod(0o755)
            (binaries / 'AmplifierService').write_bytes(b'service helper')
            (binaries / 'AmplifierService').chmod(0o755)
            resources = binaries / 'AmplifierMac_AmplifierApp.bundle'; resources.mkdir()
            (resources / 'artwork.png').write_bytes(b'artwork')
            framework = root / 'Sparkle.framework'; (framework / 'Versions/B').mkdir(parents=True)
            (framework / 'Versions/B/Sparkle').write_bytes(b'framework')
            (framework / 'Versions/Current').symlink_to('B', target_is_directory=True)
            for destination in [root / 'dist/Amplifier.app', root / 'pkg-root/Applications/Amplifier.app']:
                with patch.object(OWNER.subprocess, 'run') as run, \
                        patch.object(OWNER.subprocess, 'check_output', return_value='x86_64 arm64\n'):
                    metadata = OWNER.stage(destination, binaries=binaries, framework=framework,
                        source='a' * 40, environment=self.environment)
                contents = destination / 'Contents'
                self.assertEqual((contents / 'MacOS/Amplifier').read_bytes(), b'native executable')
                self.assertEqual((contents / 'MacOS/Amplifier').stat().st_mode & 0o777, 0o755)
                helper = contents / 'Helpers/Amplifier Service.app/Contents'
                self.assertEqual((helper / 'MacOS/AmplifierService').read_bytes(), b'service helper')
                self.assertEqual((helper / 'MacOS/AmplifierService').stat().st_mode & 0o777, 0o755)
                self.assertTrue((helper / 'Resources/Amplifier.icns').is_file())
                helper_info = plistlib.loads((helper / 'Info.plist').read_bytes())
                self.assertEqual(helper_info['CFBundleIdentifier'], 'com.microsoft.amplifier.service')
                self.assertEqual(helper_info['CFBundleDisplayName'], 'Amplifier')
                self.assertTrue(helper_info['LSUIElement'])
                self.assertEqual((contents / 'Resources/AmplifierMac_AmplifierApp.bundle/artwork.png').read_bytes(), b'artwork')
                self.assertTrue((contents / 'Frameworks/Sparkle.framework/Versions/Current').is_symlink())
                info = plistlib.loads((contents / 'Info.plist').read_bytes())
                self.assertEqual(info['CFBundleIdentifier'], 'com.microsoft.amplifier.macos')
                self.assertEqual(info['LSMinimumSystemVersion'], '26.0')
                self.assertEqual(json.loads((contents / 'Resources/BUILD-INFO.json').read_bytes()), metadata)
                self.assertEqual(metadata['sourceRevision'], 'a' * 40)
                self.assertEqual(metadata['architectures'], ['arm64', 'x86_64'])
                self.assertEqual(metadata['sharedSettings']['sourceRevision'], 'c' * 40)
                self.assertEqual((contents / 'Resources/Settings/native-settings.html').read_bytes(),
                                 (self.settings / 'native-settings.html').read_bytes())
                self.assertEqual(run.call_count, 2)
                self.assertTrue(str(run.call_args_list[0].args[0][1]).endswith('package-app-icon.py'))
                self.assertTrue(str(run.call_args_list[1].args[0][1]).endswith('configure-updates.py'))
                with self.assertRaises(ValueError):
                    OWNER.stage(destination, binaries=binaries, framework=framework, source='a' * 40)
            (binaries / 'Amplifier').unlink()
            with self.assertRaises(ValueError):
                OWNER.stage(root / 'incomplete.app', binaries=binaries, framework=framework, source='a' * 40)

    def test_development_architecture_matches_the_binary_before_staging(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            binaries = root / 'bin'; binaries.mkdir()
            (binaries / 'Amplifier').write_bytes(b'native executable')
            (binaries / 'AmplifierService').write_bytes(b'service helper')
            (binaries / 'AmplifierMac_AmplifierApp.bundle').mkdir()
            framework = root / 'Sparkle.framework'; framework.mkdir()
            for selected, actual, accepted in [
                    ('arm64', 'arm64', True), ('x86_64', 'x86_64', True),
                    ('arm64', 'x86_64', False), ('arm64', 'arm64 x86_64', False),
                    (None, 'arm64', False), ('arm64', '', False), ('other', 'other', False)]:
                with self.subTest(selected=selected, actual=actual):
                    destination = root / f'{selected}-{actual}.app'
                    with patch.object(OWNER.subprocess, 'run'), \
                            patch.object(OWNER.subprocess, 'check_output', return_value=actual) as inspect:
                        if accepted:
                            metadata = OWNER.stage(destination, binaries=binaries, framework=framework,
                                source='b' * 40, environment=self.environment, development_architecture=selected)
                            self.assertEqual(metadata['architectures'], [selected])
                            self.assertEqual(inspect.call_args_list, [
                                call(['lipo', '-archs', str(binaries / 'Amplifier')], text=True),
                                call(['lipo', '-archs', str(binaries / 'AmplifierService')], text=True),
                            ])
                        else:
                            with self.assertRaises(ValueError):
                                OWNER.stage(destination, binaries=binaries, framework=framework,
                                    source='b' * 40, environment=self.environment, development_architecture=selected)
                            self.assertFalse(destination.exists())
            with self.assertRaisesRegex(ValueError, 'universal'):
                OWNER.stage(root / 'release.app', binaries=binaries, framework=framework,
                    source='b' * 40, require_updates=True, development_architecture='arm64')
            with self.assertRaisesRegex(ValueError, 'exact native source'):
                OWNER.stage(root / 'short-source.app', binaries=binaries, framework=framework,
                    source='b' * 7, development_architecture='arm64')

    def test_archive_cli_uses_explicit_source_and_truthful_target_metadata(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            metadata = {'version': '1.0.0', 'sourceRevision': 'b' * 40, 'architectures': ['arm64']}
            arguments = ['stage-desktop-app.py', '--app', str(root / 'Amplifier.app'),
                '--binaries', str(root / 'bin'), '--framework', str(root / 'Sparkle.framework'),
                '--source', 'b' * 40, '--development-architecture', 'arm64',
                '--metadata-directory', str(root / 'metadata')]
            with patch('sys.argv', arguments), patch.object(OWNER, 'stage', return_value=metadata) as stage, \
                    patch.object(OWNER.subprocess, 'check_output') as git:
                OWNER.main()
            git.assert_not_called()
            self.assertEqual(stage.call_args.kwargs['source'], 'b' * 40)
            self.assertEqual(stage.call_args.kwargs['development_architecture'], 'arm64')
            receipt = json.loads((root / 'metadata/CLIENT-INFO.json').read_bytes())
            self.assertEqual(receipt['targets'], ['darwin-aarch64'])
            self.assertEqual(receipt['source'], 'b' * 40)


class DevelopmentBuildTests(unittest.TestCase):
    """Execute the public build modes with finite compiler/tool stand-ins.

    This establishes orchestration and side-effect boundaries, not native
    compilation, code-signature acceptance or macOS interaction.
    """
    def build(self, mode):
        temporary = tempfile.TemporaryDirectory(); self.addCleanup(temporary.cleanup)
        root = Path(temporary.name); (root / 'scripts').mkdir(); tools = root / 'tools'; tools.mkdir()
        shutil.copyfile(Path(__file__).resolve().parents[1] / 'build-app.sh', root / 'build-app.sh')
        trace = root / 'commands.jsonl'
        def tool(name, body):
            path = tools / name
            path.write_text('#!' + sys.executable + '\n' + textwrap.dedent(body))
            path.chmod(0o755)
        tool('uname', '''
            import sys
            print('Darwin' if sys.argv[1] == '-s' else 'arm64')
        ''')
        tool('swift', '''
            import json, os, pathlib, sys
            with open(os.environ['BUILD_TRACE'], 'a') as stream:
                stream.write(json.dumps(['swift', *sys.argv[1:]]) + '\\n')
            debug = pathlib.Path.cwd() / '.build/debug'
            for name in ('ClientCore', 'WorkspaceKit', 'HostProcess'):
                directory = debug / (name + '.build'); directory.mkdir(parents=True, exist_ok=True)
                (directory / 'module.o').touch()
            (debug / 'Modules').mkdir(exist_ok=True)
            for name in ('ClientCore', 'WorkspaceKit'):
                (debug / 'Modules' / (name + '.swiftmodule')).touch()
            (debug / 'HostProcess.build/module.modulemap').touch()
            product = debug / 'AmplifierMacPackageTests.product'; product.mkdir(exist_ok=True)
            import shlex
            (product / 'Objects.LinkFileList').write_text('\\n'.join(
                shlex.quote(str(debug / (name + '.build/module.o')))
                for name in ('ClientCore', 'WorkspaceKit', 'HostProcess')) + '\\n')
            if '--show-bin-path' in sys.argv:
                print(debug if 'debug' in sys.argv else pathlib.Path.cwd() / '.build/release')
        ''')
        tool('swiftc', '''
            import json, os, pathlib, sys
            with open(os.environ['BUILD_TRACE'], 'a') as stream:
                stream.write(json.dumps(['swiftc', *sys.argv[1:]]) + '\\n')
            output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])
            output.write_text('#!/bin/sh\\nexit 0\\n'); output.chmod(0o755)
        ''')
        tool('lipo', "print('arm64 x86_64')\n")
        stage = '''
            import json, os, pathlib, sys
            with open(os.environ['BUILD_TRACE'], 'a') as stream:
                stream.write(json.dumps(['stage', *sys.argv[1:]]) + '\\n')
            app = pathlib.Path(sys.argv[sys.argv.index('--app') + 1])
            (app / 'Contents/MacOS').mkdir(parents=True)
            (app / 'Contents/MacOS/Amplifier').touch()
            (app / 'Contents/Helpers/Amplifier Service.app/Contents/MacOS').mkdir(parents=True)
            (app / 'Contents/Helpers/Amplifier Service.app/Contents/MacOS/AmplifierService').touch()
        '''
        (root / 'scripts/stage-desktop-app.py').write_text(textwrap.dedent(stage))
        (root / 'sign-app.sh').write_text('''#!/bin/bash
python3 - <<'PY'
import json, os
with open(os.environ['BUILD_TRACE'], 'a') as stream:
    stream.write(json.dumps(['sign', {key: os.environ.get(key) for key in
        ('AMPLIFIER_SIGNING_IDENTITY', 'AMPLIFIER_REQUIRE_NOTARIZATION',
         'AMPLIFIER_UPDATE_FEED_URL', 'AMPLIFIER_UPDATE_PUBLIC_KEY')}]) + '\\n')
PY
''')
        environment = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ['PATH'],
            BUILD_TRACE=str(trace), AMPLIFIER_SIGNING_IDENTITY='Developer ID Application: Fixture',
            AMPLIFIER_REQUIRE_NOTARIZATION='1', AMPLIFIER_UPDATE_FEED_URL='https://example.invalid/feed.xml',
            AMPLIFIER_UPDATE_PUBLIC_KEY='fixture-key')
        result = subprocess.run(['bash', str(root / 'build-app.sh'), mode], env=environment,
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return root, [json.loads(line) for line in trace.read_text().splitlines()]

    def test_development_is_incremental_current_architecture_without_release_effects(self):
        root, calls = self.build('--development')
        self.assertEqual([call for call in calls if call[0] == 'swift'], [
            ['swift', 'build', '-c', 'debug', '--arch', 'arm64', '--product', 'Amplifier'],
            ['swift', 'build', '-c', 'debug', '--arch', 'arm64', '--product', 'AmplifierService'],
            ['swift', 'build', '-c', 'debug', '--arch', 'arm64', '--show-bin-path']])
        self.assertFalse(any(call[0] == 'swiftc' for call in calls))
        stage = next(call for call in calls if call[0] == 'stage')
        self.assertEqual(stage[stage.index('--development-architecture') + 1], 'arm64')
        self.assertEqual(calls[-1], ['sign', {
            'AMPLIFIER_SIGNING_IDENTITY': '-', 'AMPLIFIER_REQUIRE_NOTARIZATION': '0',
            'AMPLIFIER_UPDATE_FEED_URL': '', 'AMPLIFIER_UPDATE_PUBLIC_KEY': ''}])
        self.assertTrue((root / 'dist/development/Amplifier.app/Contents/MacOS/Amplifier').is_file())
        self.assertEqual(list((root / 'dist').glob('*.zip')), [])
        self.assertEqual(list((root / 'dist').glob('*.dmg')), [])

    def test_full_composition_stages_after_checks_without_intermediate_sign_or_packages(self):
        root, calls = self.build('--for-composition')
        self.assertEqual(calls[0], ['swift', 'test'])
        self.assertIn(['swift', 'build', '-c', 'release', '--arch', 'arm64', '--arch', 'x86_64'], calls)
        self.assertTrue(any(call[0] == 'swiftc' for call in calls))
        self.assertFalse(any(call[0] == 'sign' for call in calls))
        self.assertTrue((root / 'dist/Amplifier.app/Contents/MacOS/Amplifier').is_file())
        self.assertTrue((root / 'dist/package-application-check').is_file())
        self.assertEqual(list((root / 'dist').glob('*.zip')), [])
        self.assertEqual(list((root / 'dist').glob('*.dmg')), [])


if __name__ == '__main__':
    unittest.main()
