# Contributing

Start with the [vision](docs/VISION.md), [architecture](docs/architecture.md) and
[interaction contract](docs/ux-contract.md). Keep current behavior and proposed
capabilities distinct in changes and release notes.

Use Xcode 26.3 or newer. For local iteration run `bash build-app.sh --development`
and open `dist/development/Amplifier.app`. SwiftPM reuses its ordinary incremental
build; only the current architecture's debug app is built and ad-hoc signed.
There is no Apple account, notarization, archive or disk-image step. Run the
affected `swift test --filter ...` cases separately, then use the existing native
checks for behavior that needs AppKit or WebKit. `bash build-app.sh` keeps the
complete core/native checks and universal distribution build. For release-tooling changes,
run `python3 -m unittest discover -s scripts -p 'test_*.py'`. The native checks run
without needing a live Amplifier account. Changes to transport or recovery need
meaningful failure-path coverage, not only a successful response.

Use synthetic state and an isolated host for integration work. Do not change a
shared or live host to validate a client patch. Native interaction changes need
real Mac acceptance; document the source, OS/hardware and limitations.

The development app retains the normal bundle identity. Use a disposable Mac or
separate development account; do not replace a person's installed app or reuse
their private state for a test. Ad-hoc signatures do not establish Developer ID,
Gatekeeper, notarization, login-item or retained Keychain/TCC grant behavior.
Use the existing Developer ID signing owner, without notarization during local
iteration, when a test actually depends on that stable identity. Final downloaded
installer and signed-update acceptance still use the normal notarized candidate.

For complete-package work, reuse the unchanged retained canonical host archive
with Unified's existing `scripts/package_consumer_desktop.py` composer and its
original hashes, then locally sign that composed app with `bash sign-app.sh`.
This needs no new runtime build or dependency download. The composer is a staging
operation; ad-hoc composed apps remain development inputs. A native-only change
does not require another installed service, provider configuration or model call.

Do not commit credentials, private configuration, chat history, build output or
personal screenshots. Keep third-party licenses and artwork attribution intact.
External contributions are not currently accepted, as explained in the canonical
Contributing section of the README. Maintainers use focused pull requests that
describe behavior, motivation and validation. Repository-owner policies and
templates also apply.
