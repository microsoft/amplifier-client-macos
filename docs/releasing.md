# Releasing Amplifier for Mac

Public native source and signed native release assets live in
`microsoft/amplifier-client-macos`. End-user downloads are served through
[microsoft.github.io/amplifier](https://microsoft.github.io/amplifier/), which
reads the canonical manifest at
`microsoft/amplifier-unified/docs/downloads.json`. Do not hardcode versioned
download links into this repository's README or docs.

After promoting a new signed Mac `.dmg` release (`Amplifier-macOS-full-darwin-aarch64.dmg`
and `Amplifier-macOS-full-darwin-x86_64.dmg`), follow
[Update consumer download links](https://github.com/microsoft/amplifier-unified/blob/main/docs/RELEASING.md#2-update-consumer-download-links-installer-releases-only)
in `microsoft/amplifier-unified` to update `docs/downloads.json` and refresh
`https://microsoft.github.io/amplifier/`.

`Amplifier-macOS.dmg` and `Amplifier-macOS.zip` remain app-only release artifacts;
they do not replace the complete package when the installed helper must change.
The [paired-installer update offer](#paired-installer-update-offer) has separate
feed-publication and installed-offer qualification gates.

## Repository setup

Use the Microsoft Amplifier repo-audit recipe's canonical boilerplate and ruleset.
Issues are centralized by repository policy; Wiki and Projects are disabled.
Main requires PR review, stale-review dismissal, code-owner review, resolved
threads and linear history. Admin/Amplifier maintainer bypass is limited to PR
merges, never direct pushes. Keep the secret-scanning and push-protection features
provided by the organization enabled.

`checks.yml` builds ad-hoc development artifacts on PRs/main with read-only token
permissions and no release secrets. Every action is pinned to a commit. It runs
release-tool tests, core tests, native interaction checks and the universal build.

Set up the `signing` and `public-release` GitHub environments with the release
owner. Restrict deployments to main and configure required reviewers on
`public-release`. Leave repository variable `AMPLIFIER_PUBLIC_RELEASES` false
until real release acceptance and the review gate are ready. No release is
published merely by pushing source or a tag.

## Signing environment

Configure these secrets in the `signing` environment through approved secure
channels, never source files, issues, PRs or command transcripts:

| Secret | Value |
| --- | --- |
| `AMPLIFIER_CERTIFICATE_P12` | Base64 Developer ID Application identity export |
| `AMPLIFIER_CERTIFICATE_PASSWORD` | Export password |
| `AMPLIFIER_NOTARY_KEY_P8` | App Store Connect notarization API private key |
| `AMPLIFIER_SPARKLE_PRIVATE_KEY` | Base64 Ed25519 update signing seed |
| `AMPLIFIER_SIGNING_IDENTITY` | Approved Developer ID Application identity |
| `AMPLIFIER_NOTARY_KEY_ID` | Notarization API key identifier |
| `AMPLIFIER_NOTARY_ISSUER_ID` | Notarization API issuer identifier |

Configure environment variable `AMPLIFIER_UPDATE_PUBLIC_KEY`; it is embedded in
the app. Keep account identifiers in secrets so workflow logs mask them. The
release owner must approve signing ownership before the first public installer.

The owner has approved using the existing maintainer Developer ID for the first
release. The certificate's publisher identity is visible in the signed download.
Keep its private material in the protected signing environment. The new app uses
its own update-signing key.

The signing helper imports credentials into a disposable CI keychain, removes
transfer files, and restores the previous keychain list on cleanup. Signing
walks nested Sparkle code inside-out, uses hardened runtime and timestamps, and
verifies the complete bundle. App and DMG notarization, stapling and Gatekeeper
checks fail closed. A timed-out or rejected submission requires inspection;
never silently publish an unsigned fallback or blindly resubmit a rejection.

## Candidate and publication

Local development uses `bash build-app.sh --development`, not this publication
sequence. It builds the current architecture incrementally and ad-hoc signs the
app without tests, archives, Apple submissions or update feeds. Run affected tests
as work changes; keep the ordinary required native checks on the source PR.

The full-candidate workflow and a **Signed release** with complete-download
selections use `bash build-app.sh --for-composition`: it keeps the core/native
checks and universal build, but stages the native app without signing or
packaging that temporary container. The existing complete-package owner then
embeds the retained host and signs/notarizes the final complete app and DMG.
Only the final target archives, disk images, metadata and feeds are published,
with checksums and the informational legacy `appcast.xml`. This removes a
discarded native-only ZIP/DMG and their Apple submissions; it does not skip any
final-package signature, notary or updater check. Independent client-only and
paired-installer releases keep their existing paths.

Stable Developer ID identity can be used without notarization for development
checks that exercise Keychain, login-item or protected helper boundaries. This
is separate from the ordinary ad-hoc UI loop and requires the existing approved
signing environment. Do not add a self-signed root, disable Gatekeeper, change
system policy or promise retained OS grants from an ad-hoc build. Public downloads
continue through the final Developer ID, notarization and Gatekeeper path.

1. Complete the applicable [release-readiness checks](release-readiness.md).
2. Update `Info.plist` version/build and `RELEASE_NOTES.md` through a PR. Builds
   increase monotonically after the first public release. Merge to main.
3. Create the matching version tag, such as `v0.1.0`, on the intended main commit.
4. Run **Signed release** from main with that existing tag. `publish=false`
   produces a signed candidate artifact without a GitHub release. For an intended
   publication run, use `publish=true`; it will wait at the protected
   `public-release` environment after the build.
5. Acquire that run's original `Amplifier-macOS-signed` artifact once, recording
   its run, attempt, source, successful build job, artifact ID and transport
   digest. The build can succeed while publication waits at `public-release`;
   record those states separately rather than calling the whole workflow
   successful. Validate the retained assets with the canonical
   `validate(directory, tag, revision)` function in `scripts/publish-public.py`,
   then qualify the exact app/DMG and signed feed. A rebuilt candidate is a new
   artifact requiring its own verification.
6. Approve the protected publication job only after qualification. It uses the
   repository-scoped `GITHUB_TOKEN` for native release assets. Complete Mac feeds
   also use the optional cross-repository credential described below.
7. Verify anonymous download, checksums and the installed update configuration.

Run **Signed online Mac installer candidate** and **Signed release** in parallel
from the same accepted native source. Reuse the unchanged qualified canonical
bootstrap, pinned by its original source, run, attempt, artifact and digest, for
the online PKG. Assign one artifact custodian and one physical-test owner. Share
the verified originals, approve the same signed release run after affected native
acceptance, and retain the artifacts until both acceptance and publication owners
release them.

Record the first **Open** outcome separately from any later recovery or reopen;
a successful reopen does not change the original result. For automation, use
Amplifier Reach's existing human-activity and input guards. Do not add a generic
all-events idle clock that also counts automation-generated events. OS credential
approval remains the person's action. Reuse prior source-bound evidence when its
relevant inputs are unchanged, and qualify the affected journey without adding a
blanket per-release platform matrix.

For the initial `0.1.0` build `1`, enable `qualify_initial_upgrade` to create the
separate **Amplifier-macOS-upgrade-qualification** artifact. This contains a
signed/notarized `0.0.0` build `0` fixture and a signed loopback feed whose update
is byte-identical to the release ZIP. Install the fixture in an isolated test
folder, serve its `feed` directory on `127.0.0.1:49340` only after checking port
ownership, and launch the fixture with argument-only
`-SUFeedURL http://127.0.0.1:49340/appcast.xml -SUEnableAutomaticChecks NO`.
Exercise the real updater. Quit and relaunch the installed candidate without
those arguments and verify it resolves the production feed. The signed bundles
retain the production HTTPS feed throughout. Preserve checksums and results, then stop the owned
listener and remove the fixture. Never publish that artifact as an installer.

The workflow validates the tag/version and that its commit belongs to main,
then builds that exact revision. The publisher rechecks the public tag against
build metadata, product/bundle identity, version/build, checksums and appcast.
It refuses an existing release or a backward build. It uploads the explicit
client and selected complete-package asset allowlist to a draft and only then makes the release latest. Never replace assets
in a published release; make a new version. A failed draft needs deliberate
inspection/cleanup before retrying publication.

The public feed is:
`https://github.com/microsoft/amplifier-client-macos/releases/latest/download/appcast.xml`.
Archive URLs are version-specific under `/releases/download/vX.Y.Z/`.
For archive updates, Sparkle verifies signed feeds and archives before extraction;
users choose when to install. The paired-installer offer below authenticates the
feed but leaves the package download and installation to the ordinary browser
and Apple Installer. The public key is checked against the signing seed before
generation. Unconfigured development builds never claim an automatic update
channel exists.

### Paired-installer update offer

When a native change requires both `Amplifier.app` and its installed Installer
helper, an app-only ZIP is not a complete update. The existing **Signed release**
workflow accepts the optional `paired_installer_run`, `paired_installer_attempt`
and `paired_installer_artifact` inputs together. They identify one original
signed online-package artifact from the same native source and version/build.
Verify its producer, receipts, package digest and exact already-public,
version-specific HTTPS package URL before generating the offer. Reuse the
original app and helper; this path neither rebuilds them nor prepares another
Unified runtime. Native tags and published package assets remain immutable.

For native `0.1.19`, the offer names build `20` and minimum macOS `26.0`. Its
`appcast.xml` item has a `<link>` to that exact public complete PKG URL and no
`<enclosure>`. Sign the entire XML with the existing pinned Sparkle `sign_update`
tool and existing update key, then verify it with the same tool. Keep
`SURequireSignedFeed` enabled. Sparkle verifies the feed content before parsing
its items and rejects informational items when feed verification fails; this
does not depend on an enclosure signature.

The installed app's ordinary **Check for Updates…** presents **Learn More…**.
Choosing it opens the package URL through the normal URL handler and dismisses
the update notice. It does not start installation, terminate or relaunch the app,
or report that installation succeeded. The person opens the downloaded package;
Apple Installer and Gatekeeper, the package's existing `must-close` declaration,
same-account checks and explicit plan/trust confirmations govern that separate
journey. Do not describe the linked PKG as downloaded or verified by Sparkle.

The pinned Sparkle `2.10.0` source
[`eef1a539`](https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/Sparkle/SPUInstallationType.h#L12)
supports `application` and `package`, but not the removed `interactive-package`.
Its `package` mode runs `/usr/sbin/installer`, not Apple Installer's application;
do not substitute it for this explicit handoff. The
[compatibility record](compatibility.md#paired-installer-update-offer-candidate)
links the exact signature and informational-action implementation.

Retain and revalidate any existing complete-download channels under the rules
below. The paired offer must not drop a full feed, downgrade its selected host,
or relabel a client-only archive as a complete package. Keep source/publication
checks, anonymous signed-feed readback, installed `0.1.17` Check/dismiss/link
acceptance, and the original `0.1.19` Installer evidence separate. Installed-offer
acceptance is currently pending; earlier package success does not establish it.

## Complete downloads and update continuity

The manual **Signed full Mac candidate** workflow qualifies the full package
before public host assets exist. It accepts a successful **Signed standalone
host candidate** run and rechecks that producer's exact source, archive,
manifest, accepted notarization request and offline Work evidence. The full
package calls the same canonical composer and outer signing/notary owners as
the public release; it never reseals or changes the selected host ZIP.

For published inputs, **Signed release** selects each immutable host ZIP and
manifest using GitHub's per-asset SHA-256 digest, verifies the downloaded
manifest and binds the archive digest into the canonical composition. It does
not change or extend an already-published `SHA256SUMS`. Missing digests or a
manifest/source mismatch stop selection.

`qualify_upgrade` defaults to true. An explicitly selected composition-only
candidate can disable that check while preparing a fresh review container after
a native change unrelated to Sparkle. `UPGRADE-CHECK.json` records the choice;
absence of a successful `QUALIFICATION.json` never becomes update acceptance.
Earlier source-bound results stay separate. A complete public release runs the
existing real Sparkle qualifier for each final target before credential cleanup
and retains its finite result/logs in the original signed artifact, including on
failure.

The existing upgrade-qualification entry point accepts `--full-target` for this
workflow. It creates a Developer ID signed build-zero fixture in an owned runner
folder, serves a signed feed on an allocated loopback port, and invokes the
pinned [Sparkle CLI](https://sparkle-project.org/documentation/sparkle-cli/)
to perform the actual update. The local fixture is never launched, downloaded
or distributed, so it has no ZIP or Apple submission. Its receipt binds the
original candidate archive and changed `Info.plist`/`BUILD-INFO.json` hashes;
the existing signing owner verifies its signature. The qualifier checks the
installed client version, full
channel, host archive/manifest bytes, code signature and Gatekeeper assessment,
then removes the fixture app and closes the listener. The original full update
archive is served unchanged. Results and bounded logs are retained even on a
failure. This proves Sparkle's installer path, not menu-click interaction,
real-user preferences, host service adoption or public release availability.
The normal public selector still accepts only already-published stable Unified
host assets; this candidate path does not bypass that boundary.

After a fixture-only failure, `candidate_run` reuses the already-signed full
package from its original completed run. It requires that run's composition
step to have passed and verifies its source, selected host and every retained
asset digest. The later fixture receipt stays separate from the original
package evidence; it does not relabel the earlier failed run or rebuild and
resubmit unchanged product code.

The same manual entry accepts `package_kind=host-setup`. Its reusable
`host-setup-candidate.yml` job runs in this repository's signing environment,
builds the existing standalone setup template, and invokes Unified's exact
composer with `--kind host-setup`. The existing `sign-app.sh host-setup`,
`notarize-app.sh` and `package-dmg.sh host-setup` owners sign and notarize the
container. The original host ZIP is never resealed. Outputs are
`amplifier-unified-setup-VERSION-TARGET.zip` and `.dmg`, plus a
`HOST-SETUP-CANDIDATE.json` binding native source, original host run/receipt,
selected host bytes and final container hashes. Apple submission receipts stay
separate. No companion or second updater is installed by this container.
Signing/notarization does not establish interactive installer acceptance.

Setup composition rejects a selected host missing its public setup, adoption or
installation command. Recovery independently requires its public recovery
command. These checks prevent packaging an incapable host; they do not replace
fresh-install and existing-install qualification of the resulting signed app.

Unified can download and verify this exact producer artifact for its release
assembly. Signing credentials remain in the Mac repository's protected
environment; a cross-repository handoff carries source/receipt-bound artifacts,
not copied signing secrets. Candidate production does not publish a release.

The same signed workflow accepts `full_host_tag` to add the two complete Mac
downloads. It selects only existing stable Unified release assets whose exact
manifest, source tag and checksums agree and whose native runtime already has
Developer ID signatures. Development host artifacts cannot be made public by
signing only the outer app. Until Unified publishes those standalone assets,
this input fails clearly; it does not turn candidate artifacts into releases.

The builder runs Unified's composer from that exact released source and embeds
the original host ZIP unchanged. It then uses the existing Mac signing,
notarization, disk-image and Sparkle signing tools. Each complete download has
its own architecture-specific ZIP, DMG, metadata and signed feed named
`appcast-full-darwin-aarch64.xml` or `appcast-full-darwin-x86_64.xml`.
The ordinary universal client retains `appcast.xml` and its existing filenames.
All use the same Sparkle owner, bundle identity and increasing client build.

### Publishing the installed Mac channel feeds

Full apps follow the installation's saved channel at
`https://raw.githubusercontent.com/microsoft/amplifier-unified/release-channels/macos/{experimental,preview,recommended}/appcast-full-darwin-{aarch64,x86_64}.xml`.
Uploading XML to the native GitHub Release alone does **not** update those URLs.
Under MR4/MR6, the release publisher must copy the original signed XML bytes;
editing or regenerating them invalidates the Sparkle feed signature.

`microsoft/amplifier-unified` publishes those feeds automatically via its
`Sync Mac channel feeds` workflow (`.github/workflows/sync-mac-channel-feeds.yml`),
which runs every 15 minutes using its built-in `GITHUB_TOKEN` (no cross-repo PAT
or secret rotation required). It discovers the latest published stable full-Mac
release on `microsoft/amplifier-client-macos`, fetches both full feeds, compares
each SHA-256 with GitHub Release asset metadata, and checks their version/build,
architecture-specific archive URL, signature-block format and signed-content byte
length. It then uploads the exact bytes as base64 Git blobs to `release-channels`,
commits `Publish signed Mac X.Y.Z update feeds` without force, and defers cleanly
if `Deliver application release` is currently active. Unchanged feeds are a
successful no-op; backward or changed same-build feeds are refused. Sparkle's
signing owner and installed verifier retain cryptographic verification; these
structural/digest checks do not replace signing or native qualification.

To publish immediately instead of waiting for the 15-minute schedule:

```sh
gh workflow run sync-mac-channel-feeds.yml --repo microsoft/amplifier-unified -f tag=vX.Y.Z
```

For offline/local recovery (or from a local checkout with `gh` authenticated to a
credential that can push `release-channels`), `scripts/publish-channel-feeds.py`
remains available:

```sh
python3 scripts/publish-channel-feeds.py --tag vX.Y.Z
```

This is also recovery after a channel-step failure: inspect the release and target
branch first, then run only this idempotent script, **not** the native publisher
(which must not replace an existing release). A rejected concurrent push is not
retried automatically. The script reads back the remote branch commit after push;
anonymous raw-URL/CDN readback and installed update discovery remain separate checks.
The default channels are `experimental,preview,recommended`; `--channels` can
explicitly narrow the copy. `--repo`, `--target-repo` and `--target-branch` select
alternate release/branch owners without changing feed bytes.

`--dry-run` validates without cloning, committing or pushing. For offline tests or
retained artifact input, use `--local-dir DIRECTORY`; it requires both XML files
and `SHA256SUMS` entries for **both XML files** (the normal package-only checksum
manifest is insufficient). Acquire those expected XML hashes independently from
the original release metadata/verified artifact; do not hash untrusted XML to
manufacture its own verification evidence. For example:

```sh
python3 scripts/publish-channel-feeds.py --tag vX.Y.Z --local-dir verified-feeds --dry-run
```

Leaving `full_host_tag` blank preserves and revalidates the previous public
release's exact host selections automatically. Once a complete channel exists,
publication refuses to remove it or downgrade its bundled host. The latest
redirect changes only after all selected feeds and downloads exist. A complete
app also refuses an accidentally inherited client-only feed. These rules keep
the next client update from silently removing its first-install experience.

Replacing Amplifier.app does not replace an installed Unified service. That
service continues to own its data, independent host updates and rollback; the
bundled payload is an input to explicit setup on a computer needing a host.
Real signed Sparkle upgrades for both complete channels still require native
qualification before their first publication. Source tests and a successful
standalone host update are not that evidence.

## Evidence and privacy

Record source revision, version/build, architectures and checksums in public
release metadata. Do not include workstation paths/names, local usernames,
host addresses, chat content, signing credentials or private diagnostic logs.
Native screenshots and signing investigations stay in private acceptance storage.
Apple signing necessarily identifies the approved publisher; review that identity
before release. The initial identity's signed-upgrade gate concerns future public
updates and does not require migration from development apps.

Run `python3 -m unittest discover -s scripts -p 'test_*.py'` for synthetic
publication checks. They do not prove signing, notarization, installation or
update acceptance. Real-device evidence must name the tested limitations.

## Canonical standalone host signing candidate

`Signed standalone host candidate` runs in this repository's existing signing
and notary environment. Select an exact Unified source, completed original
native build run and target. It requires that run's target, source collection
and original wheel preparation to have passed, then downloads those exact
wheel, host-resolution and frozen-source artifacts. The canonical Unified
builder signs native files before generating its inventory and canonical ZIP.
It never edits a previously selected sealed ZIP.

The same signed private runtime must pass the maintained Work first-chat fixture
with external networking denied and synthetic loopback inference. The workflow
then submits the canonical ZIP to the existing Apple notary owner without
altering the ZIP. It preserves the notary request/status, verifies unchanged
archive bytes and produces `SIGNED-HOST-INFO.json`. An uncertain submission is
retained for inspection; the workflow does not automatically resubmit it.

Artifact `amplifier-unified-signed-host-<target>` contains the canonical archive,
manifest, checksums, producer/input receipts and bounded qualification evidence.
Unified's release owner must bind those exact bytes to its standalone release;
the complete app consumes the identical archive. This candidate workflow never
publishes. Accepted notarization and offline synthetic inference are recorded
separately from real Finder/Gatekeeper, certificate confirmation and complete
Sparkle-update acceptance.
