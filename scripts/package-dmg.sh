#!/bin/bash
# Package a stapled app for Finder installation; Sparkle continues to use the ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
tempo_app=${1:-"$PWD/dist/Amplifier.app"}
tempo_dmg=${2:-"$PWD/dist/Amplifier-macOS.dmg"}
tempo_kind=${3:-desktop}
[[ "$tempo_kind" == desktop || "$tempo_kind" == host-setup || "$tempo_kind" == host-recovery ]] || { echo 'Choose desktop, host-setup or host-recovery.' >&2; exit 1; }
tempo_stage=$(mktemp -d)
trap 'rm -rf "$tempo_stage"' EXIT
ditto "$tempo_app" "$tempo_stage/$(basename "$tempo_app")"
tempo_volume='Amplifier for Mac'
if [[ "$tempo_kind" == host-recovery ]]; then
  cp Repair-Host.txt "$tempo_stage/Repair.txt"
  tempo_volume='Amplifier Recovery'
elif [[ "$tempo_kind" == host-setup ]]; then
  ln -s /Applications "$tempo_stage/Applications"
  cp Install-Host-Setup.txt "$tempo_stage/Install.txt"
  tempo_volume='Amplifier Host Setup'
else
  ln -s /Applications "$tempo_stage/Applications"
  tempo_distribution=$(/usr/libexec/PlistBuddy -c 'Print :AmplifierDistribution' "$tempo_app/Contents/Info.plist" 2>/dev/null || true)
  if [[ "$tempo_distribution" == thin ]]; then
    cp Install-Thin.txt "$tempo_stage/Install.txt"
  elif [[ -f "$tempo_app/Contents/Resources/Host/delivery.json" ]]; then
    cp Install-Complete.txt "$tempo_stage/Install.txt"
  else
    cp Install.txt "$tempo_stage/Install.txt"
  fi
fi
hdiutil create -volname "$tempo_volume" -srcfolder "$tempo_stage" -format UDZO -ov "$tempo_dmg"
if [[ "${AMPLIFIER_REQUIRE_NOTARIZATION:-0}" == 1 ]]; then
    [[ -n "${AMPLIFIER_SIGNING_IDENTITY:-}" && "$AMPLIFIER_SIGNING_IDENTITY" != '-' ]] || { echo 'Developer ID is required for a release disk image.' >&2; exit 1; }
    tempo_sign_options=(--sign "$AMPLIFIER_SIGNING_IDENTITY" --timestamp)
    if [[ -n "${AMPLIFIER_SIGNING_KEYCHAIN:-}" ]]; then tempo_sign_options+=(--keychain "$AMPLIFIER_SIGNING_KEYCHAIN"); fi
    codesign "${tempo_sign_options[@]}" "$tempo_dmg"
    tempo_notary_options=(--keychain-profile "${AMPLIFIER_NOTARY_PROFILE:?Notary profile required}")
    if [[ -n "${AMPLIFIER_SIGNING_KEYCHAIN:-}" ]]; then tempo_notary_options+=(--keychain "$AMPLIFIER_SIGNING_KEYCHAIN"); fi
    tempo_notary_status=0
    xcrun notarytool submit "$tempo_dmg" "${tempo_notary_options[@]}" --wait --timeout 20m --output-format json > "$tempo_stage/notary.json" || tempo_notary_status=$?
    python3 scripts/notary-receipt.py "$tempo_dmg" "$tempo_stage/notary.json" "$tempo_notary_status"
    [[ "$tempo_notary_status" == 0 ]] || exit "$tempo_notary_status"
    python3 - "$tempo_stage/notary.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
if result.get('status') != 'Accepted':
    raise SystemExit('Apple did not accept the disk image. Inspect its submission log; do not publish.')
print('Disk image notarization accepted: ' + result['id'])
PY
    xcrun stapler staple "$tempo_dmg"
    xcrun stapler validate "$tempo_dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$tempo_dmg"
fi
