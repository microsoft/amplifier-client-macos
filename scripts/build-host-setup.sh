#!/bin/bash
# Build the native presentation reused by Unified's standalone host release.
# This template contains no payload and is never a consumer download by itself.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Darwin ]] || { echo 'Build this app on macOS.' >&2; exit 1; }
swift build -c release --arch arm64 --arch x86_64 --product AmplifierHostSetup
setup_bin=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
setup_app="$PWD/dist/HostSetup/Amplifier Host Setup.app"
[[ ! -e "$setup_app" ]] || { echo 'Host setup staging already exists; preserve or remove the previous owned build first.' >&2; exit 1; }
mkdir -p "$setup_app/Contents/MacOS" "$setup_app/Contents/Resources"
cp "$setup_bin/AmplifierHostSetup" "$setup_app/Contents/MacOS/"
python3 - <<'PY'
import json, plistlib, subprocess
from pathlib import Path
base = plistlib.loads(Path('Info.plist').read_bytes())
info = {key: base[key] for key in ('CFBundleShortVersionString', 'CFBundleVersion', 'LSMinimumSystemVersion', 'NSHighResolutionCapable', 'NSLocalNetworkUsageDescription', 'NSBonjourServices')}
info.update(CFBundleDisplayName='Amplifier Host Setup', CFBundleName='Amplifier Host Setup',
            CFBundleExecutable='AmplifierHostSetup', CFBundleIdentifier='com.microsoft.amplifier.host-setup',
            CFBundlePackageType='APPL', CFBundleIconFile='Amplifier.icns')
root = Path('dist/HostSetup')
(root / 'Amplifier Host Setup.app/Contents/Info.plist').write_bytes(plistlib.dumps(info))
(root / 'HOST-SETUP-INFO.json').write_text(json.dumps({
    'schema_version': 1, 'product': 'amplifier-host-setup-macos',
    'version': info['CFBundleShortVersionString'],
    'source': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
    'targets': ['darwin-aarch64', 'darwin-x86_64'],
    'entrypoint': 'Contents/MacOS/AmplifierHostSetup',
}, indent=2) + '\n')
PY
python3 scripts/package-app-icon.py "$setup_app" Assets/Amplifier.icns
setup_archs=$(lipo -archs "$setup_app/Contents/MacOS/AmplifierHostSetup")
[[ " $setup_archs " == *" arm64 "* && " $setup_archs " == *" x86_64 "* ]] || { echo 'Missing universal setup architecture.' >&2; exit 1; }
# The canonical host composer adds its sealed payload and signs the final app.
codesign --force --timestamp=none --sign - "$setup_app"
codesign --verify --deep --strict "$setup_app"
ditto -c -k --keepParent dist/HostSetup dist/Amplifier-Host-Setup-template.zip
