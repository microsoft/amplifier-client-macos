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
from unittest.mock import patch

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

    def test_all_three_feeds_use_the_same_thin_archive_and_signing_key(self) -> None:
        thin = _load("pkg_thin_feeds", "package-thin-release.py")
        archive = Path("/fixtures/Amplifier-macOS-thin.zip")
        with patch.object(thin.subprocess, "run") as run:
            feeds = thin.generate_thin_appcasts(archive, public_key="key",
                download_prefix="https://example.invalid/releases/v0.1.30/", env={"kept": "yes"})
        self.assertEqual(feeds, ["appcast.xml", "appcast-full-darwin-aarch64.xml", "appcast-full-darwin-x86_64.xml"])
        self.assertEqual(run.call_count, 3)
        for call, name in zip(run.call_args_list, feeds):
            self.assertEqual(call.args[0][-2:], [str(archive), str(archive.parent / name)])
            self.assertEqual(call.kwargs["env"]["AMPLIFIER_UPDATE_PUBLIC_KEY"], "key")
            self.assertEqual(call.kwargs["env"]["AMPLIFIER_UPDATE_DOWNLOAD_PREFIX"],
                             "https://example.invalid/releases/v0.1.30/")
            self.assertTrue(call.kwargs["check"])
        with patch.object(thin.subprocess, "run") as run:
            with self.assertRaisesRegex(ValueError, "download_prefix"):
                thin.generate_thin_appcasts(archive, public_key="key", download_prefix="", env={})
            run.assert_not_called()

    def test_packaging_receipt_and_checksums_include_all_three_feeds(self) -> None:
        thin = _load("pkg_thin_receipt", "package-thin-release.py")
        base = {"version": "0.1.30", "build": "31", "sourceRevision": "a" * 40}
        bootstrap = {"bootstrapConfigSha256": "b" * 64, "bootstrapSha256": "c" * 64}
        feeds = ["appcast.xml", "appcast-full-darwin-aarch64.xml", "appcast-full-darwin-x86_64.xml"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "Amplifier.app"
            (app / "Contents/Resources").mkdir(parents=True)
            info = root / "BUILD-INFO.json"; info.write_text(json.dumps(base))
            output = root / "out"

            def fake_run(args, **kwargs):
                if args[0] == "ditto":
                    Path(args[-1]).write_bytes(b"synthetic thin archive")
                elif str(args[1]).endswith("package-dmg.sh"):
                    Path(args[-1]).write_bytes(b"synthetic thin disk image")
                elif str(args[1]).endswith("generate-appcast.sh"):
                    Path(args[-1]).write_text("synthetic signed " + Path(args[-1]).name)
                else:
                    self.fail(f"Unexpected command {args}")

            with patch.object(thin, "stage_bootstrap", return_value=bootstrap), \
                 patch.object(thin, "configure_thin", return_value=dict(base, bootstrap=bootstrap)), \
                 patch.object(thin.subprocess, "run", side_effect=fake_run):
                receipt = thin.package_thin(source_app=app, base_info_path=info, output_dir=output,
                    unified_checkout=root, unified_source="d" * 40, public_key="key", sign=False,
                    download_prefix="https://example.invalid/releases/v0.1.30/", generate_appcasts=True)
            self.assertEqual(receipt["version"], "0.1.30")
            self.assertEqual(receipt["build"], "31")
            self.assertEqual(receipt["source"], "a" * 40)
            self.assertEqual(receipt["manifestSha256"], bootstrap["bootstrapConfigSha256"])
            self.assertEqual(receipt["feeds"], feeds)
            self.assertEqual(receipt["targets"], ["darwin-aarch64", "darwin-x86_64"])
            self.assertEqual(json.loads((output / "shell-build-receipt.json").read_text()), receipt)
            for key in ("installer", "sparkleArchive"):
                asset = receipt[key]; path = output / asset["filename"]
                self.assertEqual(asset["sha256"], thin.sha256_file(path))
                self.assertEqual(asset["size"], path.stat().st_size)
            sums = dict(line.split("  ", 1)[::-1] for line in (output / "SHA256SUMS").read_text().splitlines())
            self.assertEqual(set(sums), {*feeds, "Amplifier-macOS-thin.zip", "Amplifier-macOS-thin.dmg"})
            for filename, digest in sums.items():
                self.assertEqual(digest, thin.sha256_file(output / filename))

    def test_thin_dmg_instructions_and_workflow_qualification(self) -> None:
        text = (ROOT / "Install-Thin.txt").read_text()
        for required in ("Applications", "internet connection", "secure local connection", "chats and settings stay"):
            self.assertIn(required, text)
        self.assertNotIn("complete download", text.lower())
        packager = (SCRIPTS / "package-dmg.sh").read_text()
        self.assertIn('if [[ "$tempo_distribution" == thin ]]', packager)
        self.assertIn('cp Install-Thin.txt "$tempo_stage/Install.txt"', packager)
        self.assertIn('cp Install-Complete.txt "$tempo_stage/Install.txt"', packager)
        self.assertIn('cp Install.txt "$tempo_stage/Install.txt"', packager)
        workflow = (ROOT / ".github/workflows/thin-release.yml").read_text()
        for required in ('[[ "$UNIFIED_REF" =~ ^[0-9a-f]{40}$ ]]',
                         "hdiutil attach", "codesign --verify --deep --strict", "spctl --assess",
                         'lipo "$app/Contents/MacOS/Amplifier" -verify_arch x86_64 arm64', "CFBundleShortVersionString CFBundleVersion",
                         "for feed in appcast.xml appcast-full-darwin-aarch64.xml appcast-full-darwin-x86_64.xml",
                         "--verify --ed-key-file"):
            self.assertIn(required, workflow)

    def test_legacy_fat_composition_retired_from_release_workflow(self) -> None:
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        for retired in ("full_host_tag", "select-full-hosts.py", "package-full-release.py", "Amplifier-macOS-full-"):
            self.assertNotIn(retired, workflow)


if __name__ == "__main__":
    unittest.main()
