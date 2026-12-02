import importlib.util
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('desktop_staging', Path(__file__).with_name('stage-desktop-app.py'))
OWNER = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(OWNER)


class DesktopStagingTests(unittest.TestCase):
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
            resources = binaries / 'AmplifierMac_AmplifierApp.bundle'; resources.mkdir()
            (resources / 'artwork.png').write_bytes(b'artwork')
            framework = root / 'Sparkle.framework'; (framework / 'Versions/B').mkdir(parents=True)
            (framework / 'Versions/B/Sparkle').write_bytes(b'framework')
            (framework / 'Versions/Current').symlink_to('B', target_is_directory=True)
            for destination in [root / 'dist/Amplifier.app', root / 'pkg-root/Applications/Amplifier.app']:
                with patch.object(OWNER.subprocess, 'run') as run:
                    metadata = OWNER.stage(destination, binaries=binaries, framework=framework,
                        source='a' * 40, environment={})
                contents = destination / 'Contents'
                self.assertEqual((contents / 'MacOS/Amplifier').read_bytes(), b'native executable')
                self.assertEqual((contents / 'MacOS/Amplifier').stat().st_mode & 0o777, 0o755)
                self.assertEqual((contents / 'Resources/AmplifierMac_AmplifierApp.bundle/artwork.png').read_bytes(), b'artwork')
                self.assertTrue((contents / 'Frameworks/Sparkle.framework/Versions/Current').is_symlink())
                info = plistlib.loads((contents / 'Info.plist').read_bytes())
                self.assertEqual(info['CFBundleIdentifier'], 'com.microsoft.amplifier.macos')
                self.assertEqual(info['LSMinimumSystemVersion'], '26.0')
                self.assertEqual(json.loads((contents / 'Resources/BUILD-INFO.json').read_bytes()), metadata)
                self.assertEqual(metadata['sourceRevision'], 'a' * 40)
                self.assertEqual(run.call_count, 2)
                self.assertTrue(str(run.call_args_list[0].args[0][1]).endswith('package-app-icon.py'))
                self.assertTrue(str(run.call_args_list[1].args[0][1]).endswith('configure-updates.py'))
                with self.assertRaises(ValueError):
                    OWNER.stage(destination, binaries=binaries, framework=framework, source='a' * 40)
            (binaries / 'Amplifier').unlink()
            with self.assertRaises(ValueError):
                OWNER.stage(root / 'incomplete.app', binaries=binaries, framework=framework, source='a' * 40)


if __name__ == '__main__':
    unittest.main()
