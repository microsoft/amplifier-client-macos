"""Unit tests for universal thin Mac shell packaging and Sparkle feed support."""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ThinMacReleaseTests(unittest.TestCase):
    def test_configure_thin_sets_thin_distribution_and_rejects_embedded_host(self) -> None:
        thin = _load("pkg_thin", "package-thin-release.py")
        public_key = base64.b64encode(b"k" * 32).decode("ascii")
        base_info = {
            "version": "0.1.30",
            "build": "31",
            "bundleIdentifier": "com.microsoft.amplifier.macos",
            "sourceRevision": "a" * 40,
        }
        bootstrap_meta = {
            "bootstrapSha256": "b" * 64,
            "bootstrapConfigSha256": "c" * 64,
            "bootstrapVersion": "0.1.30",
            "unifiedSource": "d" * 40,
        }
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Amplifier.app"
            contents = app / "Contents"
            (contents / "Resources/Bootstrap").mkdir(parents=True)
            (contents / "Resources/Bootstrap/bootstrap.json").write_text('{"schemaVersion":1}\n')
            (contents / "Resources/Bootstrap/amplifier-unified-bootstrap.pyz").write_bytes(b"PK")
            (contents / "Info.plist").write_bytes(
                plistlib.dumps(
                    {
                        "CFBundleIdentifier": "com.microsoft.amplifier.macos",
                        "CFBundleShortVersionString": "0.1.30",
                        "CFBundleVersion": "31",
                        "AmplifierHostTarget": "darwin-aarch64",
                    }
                )
            )
            metadata = thin.configure_thin(
                app, base_info, bootstrap_meta=bootstrap_meta, public_key=public_key
            )
            self.assertEqual(metadata["distribution"], "thin")
            self.assertEqual(metadata["architectures"], ["arm64", "x86_64"])
            info = plistlib.loads((contents / "Info.plist").read_bytes())
            self.assertEqual(info["AmplifierDistribution"], "thin")
            self.assertNotIn("AmplifierHostTarget", info)
            self.assertTrue(info["SURequireSignedFeed"])
            self.assertTrue(info["SUVerifyUpdateBeforeExtraction"])
            self.assertEqual(info["SUPublicEDKey"], public_key)

            # Embedded Host directory must be refused in thin mode.
            (contents / "Resources/Host").mkdir()
            with self.assertRaises(ValueError):
                thin.configure_thin(
                    app, base_info, bootstrap_meta=bootstrap_meta, public_key=public_key
                )

    def test_publish_channel_feeds_accepts_universal_thin_zip_enclosure(self) -> None:
        feeds = _load("pub_feeds", "publish-channel-feeds.py")
        body = (
            b'<?xml version="1.0" encoding="utf-8"?>\n'
            b'<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            b"<channel><item>\n"
            b"<sparkle:version>31</sparkle:version>\n"
            b"<sparkle:shortVersionString>0.1.30</sparkle:shortVersionString>\n"
            b'<enclosure url="https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.30/Amplifier-macOS-thin.zip" '
            b'length="12345" type="application/octet-stream" />\n'
            b"</item></channel></rss>\n"
        )
        sig = base64.b64encode(b"s" * 64).decode("ascii")
        signed = body + f"<!-- sparkle-signatures:\nedSignature: {sig}\nlength: {len(body)}\n-->\n".encode("ascii")
        digest = "sha256:" + hashlib.sha256(signed).hexdigest()
        for name in feeds.FEEDS:
            self.assertEqual(feeds.verify_feed(signed, digest, "v0.1.30", name), 31)

    def test_workflows_pin_actions_to_commit_shas_and_disable_credentials(self) -> None:
        for rel in (".github/workflows/thin-release.yml", ".github/workflows/checks.yml"):
            text = (ROOT / rel).read_text(encoding="utf-8")
            uses_refs = re.findall(r"uses:\s*([^\s#]+)", text)
            self.assertGreaterEqual(len(uses_refs), 3)
            for ref in uses_refs:
                self.assertRegex(ref, r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$")
            self.assertIn("persist-credentials: false", text)


if __name__ == "__main__":
    unittest.main()
