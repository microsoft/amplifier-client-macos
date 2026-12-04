#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo 'Build this app on macOS.' >&2; exit 1; }
swift test
# Test keyboard routing without reading or changing the system clipboard.
tempo_check_dir=$(mktemp -d)
trap 'rm -rf "$tempo_check_dir"' EXIT
swiftc Sources/PackageInstallerKit/PackagePolicy.swift Sources/PackageInstallerKit/RemovalPlan.swift Sources/PackageInstallerKit/SoftwareRemovalPlan.swift Sources/PackageInstallerKit/PackageApplication.swift Checks/PackageApplication/main.swift -o "$tempo_check_dir/package-application-check"
"$tempo_check_dir/package-application-check"
swiftc Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/LaunchIntent.swift Checks/Login/main.swift -o "$tempo_check_dir/login-check"
"$tempo_check_dir/login-check"
swiftc Sources/AmplifierApp/EditingWindow.swift Checks/main.swift -o "$tempo_check_dir/editing-check"
"$tempo_check_dir/editing-check"
swiftc -D NATIVE_CHECK Sources/ClientCore/Services.swift Sources/ClientCore/NoticePresentation.swift Sources/ClientCore/Models.swift Sources/ClientCore/AvatarAnimation.swift Sources/AmplifierApp/SpriteView.swift Sources/AmplifierApp/LoginItemController.swift Sources/AmplifierApp/AvatarAppearance.swift Sources/AmplifierApp/TempoInteraction.swift Sources/AmplifierApp/SettingsWindow.swift Sources/AmplifierApp/TempoSurface.swift Sources/AmplifierApp/TempoBubbles.swift Sources/AmplifierApp/TempoComposer.swift Sources/AmplifierApp/EditingWindow.swift Checks/Surface/main.swift -o "$tempo_check_dir/surface-check"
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
(cd dist && shasum -a 256 Amplifier-macOS.zip Amplifier-macOS.dmg > SHA256SUMS)
echo "Built: $companion_app"
echo 'Check BUILD-INFO.json and release notes for distribution qualification.'
