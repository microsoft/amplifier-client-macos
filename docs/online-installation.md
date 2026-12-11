# Online Mac package

This implements the approved [MR4](../contracts/mac-connection-release.v1.md)
and [integrated product](https://github.com/microsoft/amplifier/tree/main/docs/product)
direction. It is a source candidate until the exact signed package passes
native Installer, trust and browser checks. Existing complete-download and
Sparkle distribution remain separate.

The package uses Apple's ordinary Installer with administrator approval. The
existing setup owner prepares its verified input and discovers the installation
before native confirmation. One screen then names the signed-in account, actual
**Install Amplifier**, **Update Amplifier** or **Repair Amplifier** action,
candidate and installed versions, and selected channel. **Change…** offers
Recommended, Preview or Experimental and asks the same setup process for a new
plan. Native code does not infer the installed version or saved channel.
Setup and repair preserve update preferences, chats, private keys and the
sign-in service. The package also installs the native workspace as
`/Applications/Amplifier.app`; its ordinary Open action enters that app rather
than a separate browser shortcut.

## Ownership and recovery

Complete downloads use their included setup owner for **Repair Amplifier**.
The native registration selects the local installation root; bundled discovery
must confirm that same consumer root before the person can approve repair.
Its opaque selection and durable operation remain authoritative through
preparation, replacement and completion. This route does not execute the old
launcher or evaluate browser trust as admission requirements. The canonical owner
preserves the existing home, connection, saved work and stopped-service choice.
Repair does not import trust or reconnect the app; connection readiness remains
a separate check when the person opens that connection.

For native-only downloads, the independently installed online helper keeps its
existing protocol:

The native **Repair This Mac…** menu and the selected local computer's
**Repair Amplifier…** control enter the same confirmation flow through the fixed
installed Installer app. This same-account route is limited to a freshly observed
local installation with already-verified HTTPS trust. The saved connection is a
target, not proof: native checks its exact root, data home, origin, private CA and
leaf before launch, after each Confirm choice, and at completion. The common
bootstrap's restrictive `--existing-home` option is used with `--repair` and
`--adopt-existing`; its existing target/selection checks reject a different or
fresh installation before effects.

This route sends no privileged-parent report and waits for no `TrustReply`.
It neither adds trust nor changes the native app, saved connections or startup
preferences. A missing/older helper, unreadable installation, unproved trust or
changed certificate identity directs the person to the signed package in Apple
Installer; it does not download, elevate or retry automatically. An uncertain
canonical result remains uncertain. A stopped completion still defaults to
**Done**. Root-owned helper/native-app replacement and new machine-wide trust
remain the standard package's responsibility. A Sparkle-only client update
cannot install this root-owned helper.

There is no web-settings Repair command in the current native presentation
bridge. Its layout/computer-menu messages retain presentation-only authority;
the supported entry described here is in the native menu and local Settings.
Source and normal native checks are separate from paired signed-package Repair
acceptance.

`PackageInstaller` treats the active GUI account as a candidate until the user
confirms it. Root retains the exact UID/name/home and invalidates an attempt on
any observed console-session change. The signed user process runs in that
account's GUI bootstrap context with a cleared environment. Downloads, Python,
Unified setup and browser entry run as that user. No launch daemon, root Python,
copied chats, private-key transport, second updater or preference write is added.

`PackageApplication` keeps native progress responsive during acquisition,
preparation and the existing setup/trust exchange. One background invocation
retains the prepared input while AppKit presents a plan. The progress modal ends
before each confirmation alert; the same worker waits for its one response and
then resumes. A different channel invalidates the old plan token and returns to
progress until the canonical owner offers the new plan. Modal interruptions do
not repeat setup. Final **Open Amplifier** stays on the UI thread; progress adds
no setup or trust authority.

Return chooses the stated action; Escape cancels before setup or chooses Done
at completion. A stopped installation defaults to **Done**, preserving its
stopped state unless the person explicitly chooses **Open Amplifier**. Held
Return/keypad Enter/Escape repeats cannot confirm a subsequent app-owned alert.
This event handling does not approve or alter macOS consent in another process.

Cancelling the offered plan sends only its exact token and **Cancel** choice.
The canonical owner confirms `ok: true`, `status: cancelled`, no operation and
exit 2. Native maps that result to the existing account-bound cancellation report
with no readiness, trust or app handoff. The user helper ends before waiting for
a trust reply; the privileged parent intentionally sends none for cancellation.
Neither process shows **Setup needs attention** for this choice. Apple package
scripts cannot express a separate cancelled outcome: the outer package receives
a distinct non-success exit and the fixed **Setup wasn’t completed** explanation,
not a false successful host installation. Apple may already have installed the
outer package files, and verified downloads may already have completed; the
cancelled canonical installation has not changed chats or settings.

`OnlineBootstrap` runs the exact canonical `amplifier-unified-bootstrap.pyz` with
`--confirm-pipe --repair --no-open --json --result-file` in an owned private attempt
directory. Stdin/stdout are actual pipes; stderr stays in the private setup log.
The fresh exclusive result file is never reused. Versioned newline frames have
closed plan/result wrappers and bounded sizes. A decision contains only the
current plan token and confirm/cancel/channel choice, never native-written
backend selections or installation witnesses. When the canonical plan explicitly
requires its existing private-folder recovery, the primary action is **Make
private and continue** and only that action sends `privateFolderConsent: true`.
Ordinary confirmation, cancellation and channel changes cannot grant this
permission; native code never inspects or changes folder permissions. Replanning
reuses the same process;
Unified owns saved-channel/default selection, recipe reuse, discovery, adoption,
repair and readiness. There is no old `--yes` fallback.

A plan that cannot be confirmed is immediately followed by its canonical result;
native drains it without presenting an effect choice or writing a decision.
Before reporting readiness or requesting trust, the final frame, original process
exit and private result file must agree. Unexpected/duplicate frames, stale tokens,
changed accounts, lost writes, missing results and uncertain exits retain the
operation and never repeat setup. Waiting/unknown results retain attempt material.
Successful results still use the existing `HostSetupResult` decoder and trust
boundary. The standalone embedded-payload setup keeps its separate
`discover/prepare/activate/observe` lifecycle; it is not routed through this
complete online exchange.

After setup and the trust result settle, the user process leaves one private,
nonsecret `installed-computer.json` in the native app's existing support folder.
This transient handoff contains the exact root, home and origin, never a token.
The app consumes it on ordinary launch or reopen, verifies the installed owner
through `--consumer-setup-observe`, and alone updates its existing connection
registry. An unreadable or different pending input is preserved, not overwritten.
It removes the handoff only after the registry is persisted; interruption can
repeat registration but never setup, trust or service effects. Existing names,
preferred computer, pause choices, web profiles and companion credentials remain.
Opening a stopped managed connection uses the normal installed Start command;
saving the handoff alone does not start it. No launch URL grants local ownership.

The result's `caCertificate` and DER `caFingerprint` bind public certificate
bytes in the user process. Existing effective user/admin SSL trust is reused
read-only, including old HTTPS identities which cannot satisfy new-import
constraints. Retained origins are not rewritten, and explicit loopback HTTP
causes no trust action. An untrusted unconstrained legacy CA is left unchanged
for recovery through the existing connection owner; the installer never rotates
its keys to make the trust step pass.

An authenticated ready result marked `script` or `consumer` can retain an older
connection without `consumer-network.json`. If browser trust cannot be confirmed,
Installer reports that Amplifier is installed and directs the person to their
existing app or browser shortcut. It does not claim browser readiness or request
new trust. A fresh or unclassified result still requires that identity record;
unsafe, unreadable or malformed records remain failures.

Only public material crosses to root. The privileged importer independently
validates the CA's critical constraints, exact four local names, path-length
zero, key usage, self-signature, dates and actual server chain. It writes a
root-owned intent receipt before adding SSL-only admin trust in the System
keychain. No hostname policy string or broad CA is accepted. The user's actual
effective leaf/hostname check must pass before browser entry. It does not prove
that a particular installed browser accepts the connection.

Receipts use a descriptor lock, no-follow opens, owner/mode/link checks and
durable replacement below the package's root-owned directory. Recovery checks
actual trust first. Missing trust after an uncertain attempt is attention-only;
it is never an automatic retry. Explicit administrative `remove-trust
INSTALLATION_ID` removes only the receipt's exact unchanged admin rule and only
deletes the keychain entry if this installer added it. It never searches by
certificate name or removes user trust, private keys or an installation. Removal
evidence remains. The installed bootstrap stays for repair, but no privileged
process remains after Installer exits.

Security's trust-setting readback includes the policy name that it derives from
the SSL policy. The exact-rule reader accepts that `sslServer` name, still
requiring only SSL-server trust-root with no extra restrictions or permissions.
The existing receipt retains the native setter's status for diagnosis; that
number never authorizes another trust request. The opt-in `machine_trust_roundtrip`
case in `checks.yml` exercises the actual importer/readback/remover on a disposable
hosted Intel Mac, preserving bounded native statuses and rule shape. It uses no
model, password or signed-package rebuild and does not prove Installer interaction.

## Build and qualification

`scripts/package-online-installer.py` requires a clean exact Unified checkout,
its canonical pyz and digest, and exact native source. It imports the canonical
`scripts/package_consumer_bootstrap.py` to validate the pyz inventory and select
both Mac entries from `packaging/consumer/python/lock.json`. All original notices
are hash-checked and included. It owns no dependency lock or application version.

Both archive and online-package builds use `stage-desktop-app.py` for the same
native executable, resources, icon, Sparkle framework and source metadata. The
package builds both universal executables once, signs the Installer and workspace
inside-out with the existing signing owner, and prevents bundle relocation.
The embedded workspace uses the existing signed Sparkle feed/public key from the
normal app release; host and channel updates remain with the installed service.
The builder signs with Developer ID Application, creates a
standard package with `pkgbuild`/`productbuild` and a matching-team Developer ID
Installer identity, notarizes, staples and assesses the package.
`ONLINE-INSTALLER.json` binds source, original input/asset hashes and Apple
submission identity. Its interaction and public-release fields remain false;
building is not qualification or publication.

The pyz is embedded in the signed installer resource. Its original prepared
asset is a build input; installation does not download another bootstrap. The
shared bootstrap reads the public channel/recipe and obtains the selected common
application and native runtime. Swift owns native presentation and the scoped
trust step, not another channel selector or setup lifecycle.

`signed-host-candidate.py` retains the canonical builder's runtime split. After
the unchanged full host ZIP is accepted by Apple, it uses Unified's
`verify_application` and read-only `verify_runtime` to bind the original common
archive/wheel to the final signed host and every archived runtime member. A
changed host, stale split or differing producer receipt refuses the handoff;
there is no second split or unsigned fallback. `SIGNED-HOST-INFO.json` retains
the original application run/attempt and the exact `composition` object from
`candidate.json` and `composition/inputs.json`, including the complete manifest
digest. The existing runtime and receipt are uploaded together. Public URLs,
release sequences and channel promotion remain with Unified's publisher.
This path requires the selected Unified producer to provide those verifiers;
historical applications without composition retain their explicit older scope.

The disposable signing-keychain owner accepts the optional complete set
`AMPLIFIER_INSTALLER_CERTIFICATE_P12`, `AMPLIFIER_INSTALLER_CERTIFICATE_PASSWORD`
and `AMPLIFIER_INSTALLER_SIGNING_IDENTITY`. These supplement the existing
Application identity. Missing credentials fail without an unsigned fallback.
Private certificate/notary inputs are removed in `finally`; the existing
always-cleanup step removes the temporary keychain. Never print secret values.

### Signed online candidate workflow

`.github/workflows/online-installer-candidate.yml` is the manual signing entry
for this package. Select the exact native dispatch revision and supply the
canonical bootstrap's Unified source, SHA256, original successful run and
attempt, and artifact ID. The existing canonical artifact reader acquires and
verifies that original before signing credentials are opened. The workflow runs
the focused online packaging tests with Python 3.13 and selects Xcode 26.3 before
the existing disposable-keychain owner imports credentials from the protected
`signing` environment. The package builder owns the single universal compilation
and signing invocation.

One macOS runner compiles and signs the universal `Amplifier-Installer.pkg`,
including the native workspace and Installer.
This does not build a full Unified host, select an application version, publish
assets or promote a channel. The separate entry is necessary because
`host-setup-candidate.yml` composes the older standalone Setup from an already
signed full host archive. It cannot produce this small online package.

The candidate artifact contains only the package, `ONLINE-INSTALLER.json`,
`NOTARY.json` and the public `selected-original.json` input receipt. Raw
bootstrap transport, signing inputs and temporary keychain files are not
uploaded. Signing cleanup runs on both success and failure. Reuse the same exact
universal package for subsequent ARM64 and Intel Installer/UI qualification;
the signing workflow performs no installation or trust changes and does not
set the receipt's interaction or public-release fields to true.

For interactive acceptance, reuse the exact signed package in an isolated Tart
guest with its own signed-in account. Exercise ordinary Apple Installer and
certificate approval, native sign-in, and one real chat. Upgrade that same guest
with the app running: verify Apple's close-app prompt, the installed version,
and a new reply in the preserved conversation. Keep unsuccessful attempts in the
record; source tests and signing do not replace this journey. Reuse one verified
host transfer for guest and physical-device tests. Remove temporary AI connections
and credentials, then stop or remove the owned guest when its consumers finish.
A guest result covers its actual architecture, not Intel or the host's desktop.

Source tests validate synthetic certificate chains, account/command boundaries,
packaging and signing inputs without importing trust. Disposable native
qualification must still cover fresh setup and browser/model entry, repair with
unchanged chats/keys/channel/manual update preference, HTTPS/HTTP retention,
account switching/cancellation, interrupted-operation observation, and exact
trust cleanup. ARM64 and Intel execution, actual Installer interaction,
Developer ID Installer signing, notarization and browser trust are separate
results. A universal compile or an unsigned package-tool smoke proves none of
those consumer journeys. No kept Mac is modified to prepare this candidate.

### Hosted Intel online-package qualification

`online-installer-native.yml` consumes one successful original signed online
package, without rebuilding it. Its disposable Intel runner uses the ordinary
Installer engine with the runner's preauthorized `sudo`, then presses the actual
PackageInstaller account confirmation and completion controls. This proves
neither a physical Intel Mac nor Apple's administrator-password interface.
It performs no account-password reset or authorization-policy change.

The fixture checks the exact completed application, generated service and
installation-owned machine-trust receipt. A new profile in the runner's existing
Chrome must render the normal HTTPS sign-in page with ordinary certificate
verification. It does not inject a cookie, submit an invented account password,
or claim authenticated browser access. The maintained Unified installed-state
helper separately completes one real OpenAI response, then archives its owned
chat and removes its temporary connection. Only that step receives the scoped
API secret; its value never enters command arguments, logs or public evidence.

Normal service removal and the inode-bound private connection cleanup finish the
hosted trial. Machine-trust removal can require a separate administrator
confirmation; this trial has no interactive consent credential and does not start
that operation. It reports trust removal as unverified and assigns the exact
rule and remaining files to the disposable hosted-guest lifecycle, whose disposal
the fixture does not observe. A successful result covers installed UI, effective
trust, browser sign-in and real-model behavior, not complete trust cleanup or
physical-Mac approval. An uncertain Installer remains observation-only. Only
finite results and the credential-free sign-in screenshot are uploaded; system
installation logs, profile contents and private helper files are excluded.
