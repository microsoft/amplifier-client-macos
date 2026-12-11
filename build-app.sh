#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo 'Build this app on macOS.' >&2; exit 1; }
swift test
# Reuse only the debug modules/objects built by the successful native tests.
tempo_check_dir=$(mktemp -d)
trap 'rm -rf "$tempo_check_dir"' EXIT
tempo_debug_bin=$(swift build -c debug --show-bin-path)
python3 -B - "$tempo_debug_bin" "$tempo_check_dir/link-objects" <<'PY'
from pathlib import Path
import shlex
import sys

root = Path(sys.argv[1]).resolve(strict=True)
manifest = root / 'AmplifierMacPackageTests.product' / 'Objects.LinkFileList'
owners = {root / (name + '.build') for name in ('ClientCore', 'WorkspaceKit', 'HostProcess')}
objects = []
found = set()
# SwiftPM writes one shell-escaped absolute object path per line. Read that
# exact product manifest; never gather stale or unrelated objects with a glob.
for line in manifest.read_text().splitlines():
    fields = shlex.split(line)
    if len(fields) != 1 or not Path(fields[0]).is_absolute():
        raise SystemExit('Invalid native test linker input.')
    path = Path(fields[0]).resolve(strict=True)
    if path.parent not in owners:
        continue
    if path.suffix != '.o' or not path.is_file() or path in objects:
        raise SystemExit('Invalid or duplicate native check object.')
    objects.append(path)
    found.add(path.parent)
if found != owners:
    raise SystemExit('Native test linker inputs are missing a required owner.')
for name in ('ClientCore', 'WorkspaceKit'):
    if not (root / 'Modules' / (name + '.swiftmodule')).is_file():
        raise SystemExit('A required native debug module is missing.')
if not (root / 'HostProcess.build' / 'module.modulemap').is_file():
    raise SystemExit('The native process module map is missing.')
with Path(sys.argv[2]).open('xb') as output:
    for path in objects:
        output.write(str(path).encode() + b'\0')
PY
tempo_check_objects=()
while IFS= read -r -d '' tempo_object; do
    tempo_check_objects+=("$tempo_object")
done < "$tempo_check_dir/link-objects"
tempo_check_arch=$(uname -m)
case "$tempo_check_arch" in arm64|x86_64) ;; *) echo 'Unsupported native check architecture.' >&2; exit 1 ;; esac
swiftc -target "$tempo_check_arch-apple-macosx26.0" \
  -I "$tempo_debug_bin/Modules" \
  -Xcc "-fmodule-map-file=$tempo_debug_bin/HostProcess.build/module.modulemap" \
  -Xcc -I -Xcc "$PWD/Sources/HostProcess/include" \
  Sources/PackageInstallerKit/PackagePolicy.swift \
  Sources/PackageInstallerKit/RemovalPlan.swift \
  Sources/PackageInstallerKit/SoftwareRemovalPlan.swift \
  Sources/PackageInstallerKit/PackageApplication.swift \
  Sources/PackageInstallerKit/PackageAccount.swift \
  Sources/PackageInstallerKit/CertificateShape.swift \
  Sources/HostSetupKit/TransientHelper.swift \
  Checks/PackageApplication/main.swift "${tempo_check_objects[@]}" \
  -o "$tempo_check_dir/package-application-check"
"$tempo_check_dir/package-application-check"
# Exercise pre-document/loading/loaded WebKit results before any paired host
# restoration trial. This reuses the same native check and a nonpersistent page.
"$tempo_check_dir/package-application-check" --workspace-view-readiness-check
# One ordinary cold process must qualify the same product-owned enumeration
# path used by removal. Preserve its original failure and owned seed evidence.
tempo_check_user=$(id -un)
if /usr/bin/env -i HOME="$HOME" USER="$tempo_check_user" LOGNAME="$tempo_check_user" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    "$tempo_check_dir/package-application-check" --webkit-profile-removal-check; then
    :
else
    tempo_check_status=$?
    trap - EXIT
    echo 'Cold WebKit check failed; owned check files and original seed evidence retained.' >&2
    exit "$tempo_check_status"
fi
# Test keyboard routing without reading or changing the system clipboard.
swiftc Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/LaunchIntent.swift Checks/Login/main.swift -o "$tempo_check_dir/login-check"
"$tempo_check_dir/login-check"
swiftc Sources/AmplifierApp/EditingWindow.swift Checks/main.swift -o "$tempo_check_dir/editing-check"
"$tempo_check_dir/editing-check"
swiftc -D NATIVE_CHECK Sources/ClientCore/Workspace.swift Sources/ClientCore/Services.swift Sources/ClientCore/NoticePresentation.swift Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/SpriteView.swift Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/TempoInteraction.swift Sources/AmplifierApp/SettingsWindow.swift Sources/AmplifierApp/TempoSurface.swift Sources/AmplifierApp/TempoBubbles.swift Sources/AmplifierApp/TempoComposer.swift Sources/AmplifierApp/EditingWindow.swift Checks/Surface/main.swift -o "$tempo_check_dir/surface-check"
"$tempo_check_dir/surface-check"
swiftc -D NATIVE_CHECK Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/SpriteView.swift Checks/Avatar/main.swift -o "$tempo_check_dir/avatar-check"
"$tempo_check_dir/avatar-check"
swift build -c release --arch arm64 --arch x86_64
companion_bin_dir=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
companion_app="$PWD/dist/Amplifier.app"
rm -rf "$companion_app"
python3 scripts/stage-desktop-app.py --app "$companion_app" --binaries "$companion_bin_dir" \
  --framework .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework \
  --metadata-directory "$PWD/dist"
tempo_archs=$(lipo -archs "$companion_app/Contents/MacOS/Amplifier")
[[ " $tempo_archs " == *" arm64 "* && " $tempo_archs " == *" x86_64 "* ]] || { echo "Missing universal architecture." >&2; exit 1; }
bash sign-app.sh "$companion_app"
ditto -c -k --keepParent "$companion_app" "$PWD/dist/Amplifier-macOS.zip"
if [[ "${AMPLIFIER_REQUIRE_NOTARIZATION:-0}" == 1 ]]; then
    bash notarize-app.sh "$companion_app" "$PWD/dist/Amplifier-macOS.zip"
fi
bash scripts/package-dmg.sh
# Reuse this exact compiled check for paired installed-client restoration in
# disposable Macs. It is not included in the app or consumer installer.
cp "$tempo_check_dir/package-application-check" "$PWD/dist/package-application-check"
# The signed release uses this same list; the development-only check is bound
# by its retained Actions artifact, not a consumer download checksum.
(cd dist && shasum -a 256 Amplifier-macOS.zip Amplifier-macOS.dmg > SHA256SUMS)
echo "Built: $companion_app"
echo 'Check BUILD-INFO.json and release notes for distribution qualification.'
