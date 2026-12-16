#!/bin/bash
# Sign nested executable code inside-out; never use --deep to sign.
set -euo pipefail
script_dir=$(cd "$(dirname "$0")" && pwd)
tempo_app=$1
tempo_kind=${2:-desktop}
[[ "$tempo_kind" == desktop || "$tempo_kind" == host-setup ]] || { echo 'Choose desktop or host-setup.' >&2; exit 1; }
tempo_identity=${AMPLIFIER_SIGNING_IDENTITY:--}
tempo_options=(--timestamp=none)
if [[ "$tempo_identity" != - ]]; then
  [[ "$tempo_identity" == "Developer ID Application:"* ]] || { echo 'Distribution requires a Developer ID Application identity.' >&2; exit 1; }
  tempo_options=(--options runtime --timestamp)
fi
if [[ "${AMPLIFIER_REQUIRE_NOTARIZATION:-0}" == 1 ]]; then
  [[ "$tempo_identity" != - && -n "${AMPLIFIER_NOTARY_PROFILE:-}" ]] || { echo 'Signed release requires Developer ID and a notary profile.' >&2; exit 1; }
fi
tempo_framework="$tempo_app/Contents/Frameworks/Sparkle.framework"
if [[ "$tempo_kind" == host-setup ]]; then
  python3 - "$tempo_app" <<'PY'
import plistlib, sys
from pathlib import Path
app = Path(sys.argv[1])
info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
if info.get('CFBundleIdentifier') != 'com.microsoft.amplifier.host-setup' or info.get('CFBundleExecutable') != 'AmplifierHostSetup':
    raise SystemExit('Select the standalone host setup app.')
if (app / 'Contents/Frameworks').exists():
    raise SystemExit('Host setup must not silently skip signing nested frameworks.')
PY
  tempo_parts=("$tempo_app")
else
  tempo_parts=("$tempo_framework/Versions/B/XPCServices/Downloader.xpc" \
                  "$tempo_framework/Versions/B/XPCServices/Installer.xpc" \
                  "$tempo_framework/Versions/B/Updater.app" \
                  "$tempo_framework/Versions/B/Autoupdate" \
                  "$tempo_framework" \
                  "$tempo_app/Contents/Helpers/Amplifier Service.app" \
                  "$tempo_app")
fi
tempo_entitlements="$script_dir/Entitlements/Amplifier.entitlements"
for tempo_part in "${tempo_parts[@]}"; do
  [[ -e "$tempo_part" ]] || { echo "Missing required code: $tempo_part" >&2; exit 1; }
  tempo_part_options=("${tempo_options[@]}")
  if [[ "$tempo_kind" == desktop && "$tempo_identity" != - && "$tempo_part" == "$tempo_app" ]]; then
    [[ -f "$tempo_entitlements" ]] || { echo "Missing required entitlements: $tempo_entitlements" >&2; exit 1; }
    tempo_part_options+=(--entitlements "$tempo_entitlements")
  fi
  codesign --force "${tempo_part_options[@]}" --sign "$tempo_identity" "$tempo_part"
done
codesign --verify --deep --strict "$tempo_app"
