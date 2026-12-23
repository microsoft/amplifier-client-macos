"""Unit tests for universal thin Mac shell packaging and Sparkle feed support."""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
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

    def test_download_prefix_normalizes_trailing_slash_and_rejects_invalid_urls(self) -> None:
        thin = _load("pkg_thin_prefix", "package-thin-release.py")
        archive = Path("/fixtures/Amplifier-macOS-thin.zip")
        for raw in (
            "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37",
            "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37/",
            "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37///",
            "  https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37  ",
        ):
            self.assertEqual(
                thin.normalize_download_prefix(raw),
                "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37/",
            )
        with patch.object(thin.subprocess, "run") as run:
            thin.generate_thin_appcasts(
                archive,
                public_key="key",
                download_prefix="https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37",
                env={},
            )
        self.assertEqual(run.call_count, 3)
        for call in run.call_args_list:
            self.assertEqual(
                call.kwargs["env"]["AMPLIFIER_UPDATE_DOWNLOAD_PREFIX"],
                "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37/",
            )
        for bad in (
            "",
            "   ",
            "http://example.invalid/releases/download/v0.1.37/",
            "https://user:pass@example.invalid/releases/download/v0.1.37/",
            "https://example.invalid/releases/download/v0.1.37?foo=1",
            "https://example.invalid/releases/download/v0.1.37#frag",
            "https://example.invalid/releases/download/v0.1.37 extra",
        ):
            with self.assertRaises(ValueError, msg=f"Expected rejection for {bad!r}"):
                thin.normalize_download_prefix(bad)

        # Tag-vs-Info.plist version guard: matching tag succeeds; mismatched or missing tag fails closed.
        self.assertEqual(
            thin.normalize_download_prefix(
                "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37",
                expected_version="0.1.37",
            ),
            "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37/",
        )
        for bad_url in (
            "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.36/",
            "https://github.com/microsoft/amplifier-client-macos/releases/download/",
            "https://github.com/microsoft/amplifier-client-macos/",
        ):
            with self.assertRaisesRegex(ValueError, "release tag 'v0.1.37'"):
                thin.normalize_download_prefix(bad_url, expected_version="0.1.37")

        # CLI --check-download-prefix validates against Info.plist CFBundleShortVersionString.
        with tempfile.TemporaryDirectory() as tmp:
            plist_path = Path(tmp) / "Info.plist"
            plist_path.write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.1.37"}))
            ok = subprocess.run(
                [
                    "python3",
                    str(SCRIPTS / "package-thin-release.py"),
                    "--check-download-prefix",
                    "--download-prefix",
                    "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37",
                    "--info-plist",
                    str(plist_path),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(ok.returncode, 0, msg=ok.stderr)
            self.assertEqual(
                ok.stdout.strip(),
                "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37/",
            )
            mismatch = subprocess.run(
                [
                    "python3",
                    str(SCRIPTS / "package-thin-release.py"),
                    "--check-download-prefix",
                    "--download-prefix",
                    "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.36/",
                    "--info-plist",
                    str(plist_path),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(mismatch.returncode, 0)
            self.assertIn("v0.1.37", mismatch.stderr)

    def test_generate_appcast_script_normalizes_prefix_and_verifies_enclosure_url(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_root = Path(tmp)
            scripts_dir = fake_root / "scripts"
            sparkle_bin = fake_root / ".build/artifacts/sparkle/Sparkle/bin"
            scripts_dir.mkdir(parents=True)
            sparkle_bin.mkdir(parents=True)
            shutil.copy2(SCRIPTS / "generate-appcast.sh", scripts_dir / "generate-appcast.sh")
            (fake_root / "RELEASE_NOTES.md").write_text("# Amplifier 0.1.37\n", encoding="utf-8")
            (scripts_dir / "verify-update-key.swift").write_text("import Foundation\n", encoding="utf-8")

            # Fake swift binary on PATH so the test does not invoke the real Swift compiler.
            fake_bin = fake_root / "bin"
            fake_bin.mkdir()
            fake_swift = fake_bin / "swift"
            fake_swift.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_swift.chmod(fake_swift.stat().st_mode | stat.S_IXUSR)

            # Fake generate_appcast mimics Sparkle's RFC 3986 urljoin behavior.
            fake_gen = sparkle_bin / "generate_appcast"
            fake_gen.write_text(
                "#!/usr/bin/env python3\n"
                "import os, sys\n"
                "from pathlib import Path\n"
                "from urllib.parse import urljoin\n"
                "args = sys.argv[1:]\n"
                "prefix = args[args.index('--download-url-prefix') + 1]\n"
                "out = Path(args[args.index('-o') + 1])\n"
                "src = Path(args[-1])\n"
                "archive = next(p.name for p in src.iterdir() if p.suffix == '.zip')\n"
                "url = os.environ.get('FAKE_ENCLOSURE_URL') or urljoin(prefix, archive)\n"
                "out.write_text(\n"
                "    '<?xml version=\"1.0\" encoding=\"utf-8\"?>'\n"
                "    '<rss version=\"2.0\" xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\">'\n"
                "    '<channel><item>'\n"
                "    f'<enclosure url=\"{url}\" sparkle:edSignature=\"sig\" />'\n"
                "    '</item></channel></rss>\\n',\n"
                "    encoding='utf-8',\n"
                ")\n",
                encoding="utf-8",
            )
            fake_gen.chmod(fake_gen.stat().st_mode | stat.S_IXUSR)

            fake_sign = sparkle_bin / "sign_update"
            fake_sign.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_sign.chmod(fake_sign.stat().st_mode | stat.S_IXUSR)

            archive = fake_root / "Amplifier-macOS-thin.zip"
            archive.write_bytes(b"PK\x05\x06" + b"\x00" * 18)
            out_feed = fake_root / "appcast.xml"

            base_env = {
                "PATH": f"{fake_bin}:/usr/bin:/bin",
                "AMPLIFIER_UPDATE_FEED_URL": "https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast.xml",
                "AMPLIFIER_UPDATE_PUBLIC_KEY": "pub",
                "AMPLIFIER_SPARKLE_PRIVATE_KEY": "priv",
                "AMPLIFIER_UPDATE_DOWNLOAD_PREFIX": "https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37",
            }
            res = subprocess.run(
                ["bash", str(scripts_dir / "generate-appcast.sh"), str(archive), str(out_feed)],
                cwd=fake_root,
                env=base_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn(
                'url="https://github.com/microsoft/amplifier-client-macos/releases/download/v0.1.37/Amplifier-macOS-thin.zip"',
                out_feed.read_text(encoding="utf-8"),
            )

            # Fail closed if generate_appcast ever emits an enclosure URL missing the release tag segment.
            bad_feed = fake_root / "bad-appcast.xml"
            bad_res = subprocess.run(
                ["bash", str(scripts_dir / "generate-appcast.sh"), str(archive), str(bad_feed)],
                cwd=fake_root,
                env=dict(
                    base_env,
                    FAKE_ENCLOSURE_URL="https://github.com/microsoft/amplifier-client-macos/releases/download/Amplifier-macOS-thin.zip",
                ),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad_res.returncode, 0)
            self.assertIn("does not match expected", bad_res.stderr)
            self.assertFalse(bad_feed.exists())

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
                 patch.object(thin.subprocess, "run", side_effect=fake_run) as run_mock:
                with self.assertRaisesRegex(ValueError, "release tag 'v0.1.30'"):
                    thin.package_thin(source_app=app, base_info_path=info, output_dir=output,
                        unified_checkout=root, unified_source="d" * 40, public_key="key", sign=False,
                        download_prefix="https://example.invalid/releases/v0.1.29/", generate_appcasts=True)
                run_mock.assert_not_called()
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
                         "--check-download-prefix --download-prefix",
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
