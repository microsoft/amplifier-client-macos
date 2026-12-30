#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tempo_mode=${1:-distribution}
case "$tempo_mode" in
  --development|--for-composition|distribution) ;;
  --help|-h)
    echo 'Usage: bash build-app.sh [--development|--for-composition]'
    echo '  --development     Incremental debug app for this Mac; no tests or release artifacts.'
    echo '  --for-composition Tests and universal app staging; sign only the final complete app.'
    echo '  no option         Tests and universal app, ZIP and DMG distribution artifacts.'
    exit 0 ;;
  *) echo 'Unknown build option. Use --help.' >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo 'Choose one build mode.' >&2; exit 2; }
[[ "$(uname -s)" == Darwin ]] || { echo 'Build this app on macOS.' >&2; exit 1; }
if [[ "$tempo_mode" == --development ]]; then
    # SwiftPM keeps this checkout's incremental native build and pinned Sparkle
    # dependency. Local iteration does not need a release or signing account.
    tempo_arch=$(uname -m)
    case "$tempo_arch" in arm64|x86_64) ;; *) echo 'Unsupported development architecture.' >&2; exit 1 ;; esac
    swift build -c debug --arch "$tempo_arch" --product Amplifier
    swift build -c debug --arch "$tempo_arch" --product AmplifierService
    tempo_bin=$(swift build -c debug --arch "$tempo_arch" --show-bin-path)
    tempo_output="$PWD/dist/development"
    tempo_app="$tempo_output/Amplifier.app"
    mkdir -p "$tempo_output"
    rm -rf "$tempo_app"
    # A developer's inherited release environment cannot turn this fast build
    # into a signed/public update or an Apple notarization submission.
    export AMPLIFIER_SIGNING_IDENTITY=- AMPLIFIER_REQUIRE_NOTARIZATION=0
    export AMPLIFIER_UPDATE_FEED_URL= AMPLIFIER_UPDATE_PUBLIC_KEY=
    python3 scripts/stage-desktop-app.py --app "$tempo_app" --binaries "$tempo_bin" \
      --framework .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework \
      --development-architecture "$tempo_arch" --metadata-directory "$tempo_output"
    bash sign-app.sh "$tempo_app"
    echo "Development app: $tempo_app"
    echo 'Run affected tests separately. This local app is not a qualified distribution.'
    exit 0
fi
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
# Run independent native checks in parallel to keep local and CI build loops tight.
tempo_sparkle_framework="$PWD/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
tempo_check_pids=()
(
    swiftc Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/LaunchIntent.swift Checks/Login/main.swift -o "$tempo_check_dir/login-check"
    "$tempo_check_dir/login-check"
) & tempo_check_pids+=($!)
(
    swiftc -target "$tempo_check_arch-apple-macosx26.0" \
      -I "$tempo_debug_bin/Modules" \
      -Xcc "-fmodule-map-file=$tempo_debug_bin/HostProcess.build/module.modulemap" \
      -Xcc -I -Xcc "$PWD/Sources/HostProcess/include" \
      -F "$tempo_sparkle_framework" -framework Sparkle \
      -Xlinker -rpath -Xlinker "$tempo_sparkle_framework" \
      Sources/AmplifierApp/AppUpdater.swift Checks/AppUpdater/main.swift \
      "${tempo_check_objects[@]}" -o "$tempo_check_dir/app-updater-check"
    "$tempo_check_dir/app-updater-check"
) & tempo_check_pids+=($!)
(
    swiftc Sources/AmplifierApp/EditingWindow.swift Checks/main.swift -o "$tempo_check_dir/editing-check"
    "$tempo_check_dir/editing-check"
) & tempo_check_pids+=($!)
(
    swiftc -D NATIVE_CHECK Sources/ClientCore/Workspace.swift Sources/ClientCore/Services.swift Sources/ClientCore/ConnectionCredentials.swift Sources/ClientCore/NoticePresentation.swift Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/SpriteView.swift Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/TempoInteraction.swift Sources/WorkspaceKit/WorkspaceSettings.swift Sources/AmplifierApp/SettingsWindow.swift Sources/AmplifierApp/TempoSurface.swift Sources/AmplifierApp/TempoBubbles.swift Sources/AmplifierApp/TempoComposer.swift Sources/AmplifierApp/EditingWindow.swift Checks/Surface/main.swift -o "$tempo_check_dir/surface-check"
    "$tempo_check_dir/surface-check"
) & tempo_check_pids+=($!)
(
    swiftc -D NATIVE_CHECK Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/SpriteView.swift Checks/Avatar/main.swift -o "$tempo_check_dir/avatar-check"
    "$tempo_check_dir/avatar-check"
) & tempo_check_pids+=($!)
for tempo_pid in "${tempo_check_pids[@]}"; do
    wait "$tempo_pid"
done
swift build -c release --arch arm64 --arch x86_64
companion_bin_dir=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
companion_app="$PWD/dist/Amplifier.app"
rm -rf "$companion_app"
python3 scripts/stage-desktop-app.py --app "$companion_app" --binaries "$companion_bin_dir" \
  --framework .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework \
  --metadata-directory "$PWD/dist"
tempo_archs=$(lipo -archs "$companion_app/Contents/MacOS/Amplifier")
[[ " $tempo_archs " == *" arm64 "* && " $tempo_archs " == *" x86_64 "* ]] || { echo "Missing universal architecture." >&2; exit 1; }
tempo_helper_archs=$(lipo -archs "$companion_app/Contents/Helpers/Amplifier Service.app/Contents/MacOS/AmplifierService")
[[ " $tempo_helper_archs " == *" arm64 "* && " $tempo_helper_archs " == *" x86_64 "* ]] || { echo "Missing universal architecture for AmplifierService." >&2; exit 1; }
# Reuse this exact compiled check for paired installed-client restoration in
# disposable Macs. It is not included in the app or consumer installer.
cp "$tempo_check_dir/package-application-check" "$PWD/dist/package-application-check"
if [[ "$tempo_mode" == --for-composition ]]; then
    # Composition changes this container. Signing/notarizing it first would
    # qualify discarded bytes; the full-package owner signs the final app once.
    echo "Staged for complete-package composition: $companion_app"
    exit 0
fi
bash sign-app.sh "$companion_app"
ditto -c -k --keepParent "$companion_app" "$PWD/dist/Amplifier-macOS.zip"
if [[ "${AMPLIFIER_REQUIRE_NOTARIZATION:-0}" == 1 ]]; then
    bash notarize-app.sh "$companion_app" "$PWD/dist/Amplifier-macOS.zip"
fi
bash scripts/package-dmg.sh
# The signed release uses this same list; the development-only check is bound
# by its retained Actions artifact, not a consumer download checksum.
(cd dist && shasum -a 256 Amplifier-macOS.zip Amplifier-macOS.dmg > SHA256SUMS)
echo "Built: $companion_app"
echo 'Check BUILD-INFO.json and release notes for distribution qualification.'
