import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

SPEC = importlib.util.spec_from_file_location('settings_input', Path(__file__).with_name('prepare-settings-input.py'))
OWNER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(OWNER)


class SettingsInputTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.pin = {'applicationVersion': '1.2.3', 'applicationSource': 'a' * 40,
                    'clientRevision': 'b' * 40, 'wheel': {
                        'url': 'https://github.com/microsoft/amplifier-unified/releases/download/v1.2.3/amplifier_unified-1.2.3-py3-none-any.whl',
                        'sha256': 'c' * 64}}

    def wheel(self, *, client=None, corrupt=False, extra=None):
        files = {'native-settings.html': b'<script src="./assets/settings.js" type="module"></script>',
                 'assets/settings.js': b'window.ready = true;',
                 'build.json': json.dumps({'id': 'd' * 16}).encode()}
        receipt = {'source': {'repository': 'https://github.com/microsoft/amplifier-client-web',
                              'revision': client or self.pin['clientRevision']},
                   'build': {'id': 'd' * 16},
                   'assets': {name: {'sha256': hashlib.sha256(data).hexdigest(), 'bytes': len(data)}
                              for name, data in files.items()}}
        files['client-component.json'] = json.dumps(receipt).encode()
        if corrupt: files['assets/settings.js'] = b'changed'
        if extra: files.update(extra)
        wheel = self.root / 'input.whl'
        with zipfile.ZipFile(wheel, 'w') as archive:
            for name, data in files.items(): archive.writestr('amplifier_web/static/' + name, data)
            archive.writestr('amplifier_web/service.py', b'not imported or extracted')
        self.pin['wheel']['sha256'] = hashlib.sha256(wheel.read_bytes()).hexdigest()
        return wheel

    def test_reuses_exact_wheel_without_install_or_browser_rebuild(self):
        wheel = self.wheel()
        output = self.root / 'settings'
        result = OWNER.prepare(self.pin, output, wheel=wheel)
        self.assertEqual(result['sourceRevision'], self.pin['clientRevision'])
        self.assertTrue((output / 'native-settings.html').is_file())
        self.assertFalse((output / 'service.py').exists())
        with self.assertRaisesRegex(ValueError, 'already exists'):
            OWNER.prepare(self.pin, output, wheel=wheel)

    def test_changed_wheel_is_refused_before_output(self):
        wheel = self.wheel()
        wheel.write_bytes(wheel.read_bytes() + b'changed')
        with self.assertRaisesRegex(ValueError, 'digest differs'):
            OWNER.prepare(self.pin, self.root / 'settings', wheel=wheel)
        self.assertFalse((self.root / 'settings').exists())

    def test_wrong_client_and_changed_assets_are_refused(self):
        for options, error in [({'client': 'e' * 40}, 'selected client source'),
                               ({'corrupt': True}, 'canonical receipt'),
                               ({'extra': {'../escape': b'bad'}}, 'Invalid or duplicate')]:
            with self.subTest(options=options):
                with self.assertRaisesRegex(ValueError, error):
                    OWNER.prepare(self.pin, self.root / 'settings', wheel=self.wheel(**options))
                self.assertFalse((self.root / 'settings').exists())
                self.assertFalse((self.root / 'escape').exists())

    def test_selection_is_a_pinned_public_wheel(self):
        path = self.root / 'selection.json'
        path.write_text(json.dumps(self.pin))
        self.assertEqual(OWNER.selection(path), self.pin)
        self.pin['wheel']['url'] = 'https://example.com/other.whl'
        path.write_text(json.dumps(self.pin))
        with self.assertRaisesRegex(ValueError, 'immutable public'):
            OWNER.selection(path)


if __name__ == '__main__':
    unittest.main()
