#!/usr/bin/env python3
"""Package, sign, and notarize a single universal thin Mac .app/.zip/.dmg.

Instead of embedding two ~600 MB frozen host archives, the thin universal app
carries only `Contents/Resources/Bootstrap/` (~36 KB: `amplifier-unified-bootstrap.pyz`,
`bootstrap.json`, and Python notices). On first launch it pulls the latest host
from `release-channels/channels.json`, while preserving signed per-architecture
Sparkle feeds (`appcast-full-darwin-{aarch64,x86_64}.xml`) so existing full-DMG
users keep their existing update path to the smaller universal shell.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit, urlunsplit

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from full_update_channels import TARGETS, feed_url

SHA256_RE = re.compile(r"^[a-f0-9]{64}$")
SOURCE_RE = re.compile(r"^[a-f0-9]{40}$")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")


def sha256_file(path: Path) -> str:
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ValueError(f"Could not load module {name} from {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stage_bootstrap(
    app: Path,
    *,
    unified_checkout: Path,
    unified_source: str,
    bootstrap_version: str,
) -> dict:
    """Build bootstrap.pyz and embed Contents/Resources/Bootstrap/ into app."""
    if not SOURCE_RE.fullmatch(unified_source) or not SEMVER_RE.fullmatch(bootstrap_version):
        raise ValueError("Select an exact 40-char unified source commit and X.Y.Z version.")
    unified_checkout = Path(unified_checkout).resolve()
    online = _load_module("mac_online_installer", SCRIPTS / "package-online-installer.py")
    shared_boot = online.shared_module(unified_checkout, unified_source, "package_consumer_bootstrap")

    dest = Path(app) / "Contents/Resources/Bootstrap"
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True, exist_ok=False)

    archive_path = dest / "amplifier-unified-bootstrap.pyz"
    built = shared_boot.build(archive_path, version=bootstrap_version, source=unified_source, root=unified_checkout)
    config, notices = online.shared_inputs(unified_checkout, archive_path, built["sha256"], unified_source)

    config_bytes = (json.dumps(config, indent=2, sort_keys=True) + "\n").encode("utf-8")
    config_path = dest / "bootstrap.json"
    config_path.write_bytes(config_bytes)

    notices_dir = dest / "notices"
    for relative, source_path in sorted(notices.items()):
        target_path = notices_dir / relative
        target_path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source_path, target_path)

    return {
        "bootstrapSha256": built["sha256"],
        "bootstrapConfigSha256": hashlib.sha256(config_bytes).hexdigest(),
        "bootstrapVersion": bootstrap_version,
        "unifiedSource": unified_source,
    }


def configure_thin(
    app: Path,
    base_info: dict,
    *,
    bootstrap_meta: dict,
    public_key: str,
    default_feed_url: str | None = None,
) -> dict:
    """Configure Info.plist and BUILD-INFO.json for a universal thin Mac app."""
    if len(base64.b64decode(public_key, validate=True)) != 32:
        raise ValueError("Thin Mac release requires a 32-byte Ed25519 Sparkle public key.")
    app = Path(app)
    if (app / "Contents/Resources/Host").exists():
        raise ValueError("Thin Mac app must not contain an embedded Contents/Resources/Host directory.")
    bootstrap_dir = app / "Contents/Resources/Bootstrap"
    if not (bootstrap_dir / "bootstrap.json").is_file() or not (bootstrap_dir / "amplifier-unified-bootstrap.pyz").is_file():
        raise ValueError("Thin Mac app is missing Contents/Resources/Bootstrap inputs.")

    info_path = app / "Contents/Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    if (info.get("CFBundleIdentifier") != "com.microsoft.amplifier.macos"
            or str(info.get("CFBundleVersion")) != str(base_info["build"])
            or info.get("CFBundleShortVersionString") != base_info["version"]):
        raise ValueError("Thin package Info.plist differs from BUILD-INFO.json.")

    configured_feed = default_feed_url or feed_url("darwin-aarch64")
    info.pop("AmplifierHostTarget", None)
    info.update(
        SUFeedURL=configured_feed,
        SUPublicEDKey=public_key,
        SURequireSignedFeed=True,
        SUVerifyUpdateBeforeExtraction=True,
        SUSendProfileInfo=False,
        SUAutomaticallyUpdate=False,
        AmplifierDistribution="thin",
    )
    info_path.write_bytes(plistlib.dumps(info))

    metadata = dict(
        base_info,
        distribution="thin",
        architectures=["arm64", "x86_64"],
        updateFeed=configured_feed,
        bootstrap=bootstrap_meta,
    )
    metadata.pop("fullPackages", None)
    metadata.pop("bundledHost", None)
    metadata_bytes = (json.dumps(metadata, indent=2, sort_keys=True) + "\n").encode("utf-8")
    (app / "Contents/Resources/BUILD-INFO.json").write_bytes(metadata_bytes)
    return metadata


def normalize_download_prefix(download_prefix: str, *, expected_version: str | None = None) -> str:
    """Validate and ensure a single trailing slash so Sparkle keeps the release tag segment.

    When ``expected_version`` (X.Y.Z) is provided, also require the final path segment of
    ``download_prefix`` to equal ``v<expected_version>`` so a mismatched release tag fails
    closed before building or signing.
    """
    raw = (download_prefix or "").strip()
    if not raw:
        raise ValueError("download_prefix is required when generating signed Sparkle appcasts.")
    parsed = urlsplit(raw)
    if (
        parsed.scheme != "https"
        or not parsed.hostname
        or parsed.username
        or parsed.password
        or parsed.query
        or parsed.fragment
        or any(ch.isspace() for ch in raw)
    ):
        raise ValueError("download_prefix must be a credential-free HTTPS URL.")
    if expected_version is not None:
        if not SEMVER_RE.fullmatch(expected_version):
            raise ValueError(f"Expected X.Y.Z version, got {expected_version!r}.")
        segments = [seg for seg in parsed.path.split("/") if seg]
        expected_tag = f"v{expected_version}"
        if not segments or segments[-1] != expected_tag:
            got = segments[-1] if segments else "<empty>"
            raise ValueError(
                f"download_prefix final path segment must match release tag {expected_tag!r} (got {got!r})."
            )
    path = parsed.path.rstrip("/") + "/"
    return urlunsplit((parsed.scheme, parsed.netloc, path, "", ""))


def generate_thin_appcasts(zip_path: Path, *, public_key: str, download_prefix: str, env: dict) -> list[str]:
    """Keep the legacy Latest feed and both architecture feeds signed and usable."""
    normalized_prefix = normalize_download_prefix(download_prefix)
    feeds = [
        ("appcast.xml", "https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast.xml"),
        *((f"appcast-full-{target}.xml", feed_url(target)) for target in TARGETS),
    ]
    for filename, url in feeds:
        feed_env = dict(env, AMPLIFIER_UPDATE_FEED_URL=url, AMPLIFIER_UPDATE_PUBLIC_KEY=public_key,
                        AMPLIFIER_UPDATE_DOWNLOAD_PREFIX=normalized_prefix)
        subprocess.run(
            ["bash", str(SCRIPTS / "generate-appcast.sh"), str(zip_path), str(zip_path.parent / filename)],
            check=True, cwd=ROOT, env=feed_env,
        )
    return [filename for filename, _ in feeds]


def thin_receipt(metadata: dict, zip_path: Path, dmg_path: Path, feeds: list[str], *, notarize: bool) -> dict:
    def asset(path: Path) -> dict:
        return {"filename": path.name, "sha256": sha256_file(path), "size": path.stat().st_size}
    return {
        "schemaVersion": 1,
        "kind": "thin-shell-build",
        "packageKind": "macos-universal-thin-dmg",
        "product": "amplifier-client-macos",
        "targets": list(TARGETS),
        "version": str(metadata["version"]),
        "build": str(metadata["build"]),
        "source": str(metadata["sourceRevision"]),
        "manifestSha256": metadata["bootstrap"]["bootstrapConfigSha256"],
        "bootstrap": metadata["bootstrap"],
        "notarized": notarize,
        "installer": asset(dmg_path),
        "sparkleArchive": asset(zip_path),
        "feeds": feeds,
    }


def package_thin(
    *,
    source_app: Path,
    base_info_path: Path,
    output_dir: Path,
    unified_checkout: Path,
    unified_source: str,
    public_key: str,
    download_prefix: str = "",
    sign: bool = True,
    notarize: bool = False,
    generate_appcasts: bool = False,
) -> dict:
    """Compose, sign, optionally notarize, and package the universal thin Mac .zip and .dmg."""
    source_app = Path(source_app).resolve()
    output_dir = Path(output_dir).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    base_info = json.loads(Path(base_info_path).read_bytes())
    version = str(base_info["version"])
    if generate_appcasts:
        download_prefix = normalize_download_prefix(download_prefix, expected_version=version)

    with tempfile.TemporaryDirectory(prefix="amplifier-thin-mac-") as temp_root:
        staged_app = Path(temp_root).resolve() / "Amplifier.app"
        shutil.copytree(source_app, staged_app, symlinks=True)
        host_dir = staged_app / "Contents/Resources/Host"
        if host_dir.exists():
            shutil.rmtree(host_dir)

        bootstrap_meta = stage_bootstrap(
            staged_app,
            unified_checkout=unified_checkout,
            unified_source=unified_source,
            bootstrap_version=version,
        )
        metadata = configure_thin(
            staged_app,
            base_info,
            bootstrap_meta=bootstrap_meta,
            public_key=public_key,
        )

        zip_path = output_dir / "Amplifier-macOS-thin.zip"
        dmg_path = output_dir / "Amplifier-macOS-thin.dmg"
        if zip_path.exists():
            zip_path.unlink()
        if dmg_path.exists():
            dmg_path.unlink()

        env = dict(os.environ, AMPLIFIER_REQUIRE_NOTARIZATION="1" if notarize else "0")
        if sign:
            subprocess.run(["bash", str(ROOT / "sign-app.sh"), str(staged_app)], check=True, cwd=ROOT, env=env)
        subprocess.run(["ditto", "-c", "-k", "--keepParent", str(staged_app), str(zip_path)], check=True, cwd=ROOT)
        if notarize:
            subprocess.run(
                ["bash", str(ROOT / "notarize-app.sh"), str(staged_app), str(zip_path)],
                check=True,
                cwd=ROOT,
                env=env,
            )
        subprocess.run(
            ["bash", str(SCRIPTS / "package-dmg.sh"), str(staged_app), str(dmg_path)],
            check=True,
            cwd=ROOT,
            env=env,
        )

        feeds = generate_thin_appcasts(zip_path, public_key=public_key, download_prefix=download_prefix,
                                       env=env) if generate_appcasts else []

    (output_dir / "BUILD-INFO-thin.json").write_text(
        json.dumps(metadata, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    assets = [zip_path.name, dmg_path.name, *feeds]
    sums = [f"{sha256_file(output_dir / name)}  {name}" for name in assets]
    (output_dir / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")

    receipt = thin_receipt(metadata, zip_path, dmg_path, feeds, notarize=notarize)
    (output_dir / "shell-build-receipt.json").write_text(
        json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    return receipt


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-app", type=Path, default=ROOT / "dist/Amplifier.app")
    parser.add_argument("--base-info", type=Path, default=ROOT / "dist/BUILD-INFO.json")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist/thin")
    parser.add_argument("--unified-checkout", type=Path)
    parser.add_argument("--unified-source")
    parser.add_argument("--public-key", default=os.environ.get("AMPLIFIER_UPDATE_PUBLIC_KEY", ""))
    parser.add_argument("--download-prefix", default=os.environ.get("AMPLIFIER_UPDATE_DOWNLOAD_PREFIX", ""))
    parser.add_argument("--check-download-prefix", action="store_true",
                        help="Validate --download-prefix against --info-plist CFBundleShortVersionString and exit.")
    parser.add_argument("--info-plist", type=Path, default=ROOT / "Info.plist")
    parser.add_argument("--no-sign", action="store_true")
    parser.add_argument("--notarize", action="store_true")
    parser.add_argument("--generate-appcasts", action="store_true")
    args = parser.parse_args(argv)
    if args.check_download_prefix:
        info = plistlib.loads(args.info_plist.read_bytes())
        version = str(info.get("CFBundleShortVersionString") or "")
        normalized = normalize_download_prefix(args.download_prefix, expected_version=version)
        print(normalized)
        return 0
    if not args.unified_checkout or not args.unified_source:
        parser.error("--unified-checkout and --unified-source are required unless --check-download-prefix is set.")
    result = package_thin(
        source_app=args.source_app,
        base_info_path=args.base_info,
        output_dir=args.output_dir,
        unified_checkout=args.unified_checkout,
        unified_source=args.unified_source,
        public_key=args.public_key,
        download_prefix=args.download_prefix,
        sign=not args.no_sign,
        notarize=args.notarize,
        generate_appcasts=args.generate_appcasts,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
