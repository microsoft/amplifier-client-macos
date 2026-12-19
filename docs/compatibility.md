# Contract and host compatibility record

## Window restoration and Recent Windows candidate

Extends the existing `WorkspaceWindowState` / `WorkspaceViewState` retained-view
presentation format from app-only restart (`workspaceRestart.v1`) to explicit
relaunch, first workspace open after a passive login-item launch,
`File → Reopen Last Windows` (`⇧⌘T`), and `File → Recent Windows`
(`workspaceWindowHistory.v1`).

Native Preferences persist only opaque 32-hex retained-view IDs, exact
registration/profile bindings (carrying the existing `WorkspaceDestination.profileKey`
origin binding already persisted by `WorkspaceRestartState`), window frame
geometry, and `savedAt` timestamps. Private chat titles, workspace names, page
titles, drafts, cookies, and credentials are never written to Preferences;
optional page titles are held strictly in process memory for the current run
and cleared on registration removal, Clear Recent Windows, or exit.

Registrations that are removed or whose `hostIdentity` changes are pruned from
Preferences and never retargeted; paused registrations stay ineligible until
unpaused. Passive launches (login item, notification activation) never restore
windows or start a local service; the first deliberate workspace open restores
the last-open set. The paired web client's `view-storage.js` remains the sole
owner of view recovery and sign-in scoping, so a restored view ID after a new
sign-in safely opens a fresh view without leaking prior chat state.

Closed controllers retained for active downloads keep ownership of their view
IDs until downloads finish so two live documents never share a view ID. Restored
frames select the display with the greatest intersection area before clamping;
full-screen and minimized OS window states are not claimed.

## Native host ink bridge candidate

Based on native `c2541c3d` (PR 118), this additive transport reuses the selected
local companion connection's successfully attached native identity and exact
authentication headers, including paired-client namespacing (MR1/MR3). It does
not attach browser-only registrations, copy web credentials, enable global
hotkeys, alter web/voice event streams or start a host. Remote registrations
cannot present local ink.

The host peer must provide authenticated `GET /api/ink/events` and native-bound
`POST /api/ink/windows`. Window IDs register on connect/change and refresh every
60 seconds against the host's 120-second TTL. Only this trusted stream applies
host leases directly; normal wire events still cannot enter Edit Ink (MP1).
Transient stream/observation failure retains the click-through lease; explicit
connection retirement cancels the bridge and releases it. HTTP 204/401/403/404/405
stop SSE without alerts or retries, preserving older-host behavior.

Optional `ink.approval` events and `POST /api/ink/approval-respond` add loopback
native responses to ordinary tool approvals alongside these `/api/ink/*` routes.
Responses carry the request hash and optional approval scope supplied by the host.
Older hosts without approval events keep the existing overlay behavior; an
unsupported response route reports its HTTP refusal and leaves Open Amplifier
available, without automatic replay.

Synthetic URLSession/SSE checks pass all 28 InkOverlayKit tests, including real
AppKit panel click-through state, registration headers/bodies, reconnection,
refresh, deduplication and cancellation. Debug build and Swift 6 strict-concurrency
typechecking pass. The full suite passes 461/462 tests; its unchanged installer
test `testActualUnlinkedAppleProcessKeepsKernelIdentityAndBootstrapExclusion`
still fails to read its synthetic input on this host. These are native-candidate
checks, not qualification against an accepted host peer, installed adoption or
fresh screen-capture leakage evidence.

## Quiet desktop checks and cached menu status candidate

Against native baseline `b64d48a405a40173511e5e14c7d4ef6700e6e85c`,
the existing `amplifierSettings` v1 snapshot adds optional
`updates.canCheckSilently`. An opted-in shared web client may send
`update-check-silent` with only its current `revision`; this probes Sparkle
without service maintenance, installation or native no-update dialogs.
Absent/false capability grants no probe. Existing clients can ignore the additive
field. Ordinary desktop checks and the app-menu Check use the same information
path; explicit Update/Continue retains Sparkle's installation/relaunch owner.
Local channel admission, document identity and revision checks are unchanged.

Under MP2/MR4 and CX8, menu observation retains the last confirmed local state
and actions, coalesces successful reads for five seconds, and forces refresh on
wake/registration. Service mutations invalidate earlier reads and still use the
installed owner's fresh admission. Native AppUpdater and Settings checks cover
dispatch and retained installation; source checks cover menu wiring. These do
not establish signed-feed delivery, installed adoption or visual menu acceptance.

## Shared Settings surface candidate (2026-12-11)

The paired web client owns the online Settings surface and the reusable local
`native-settings.html` entry, from one source/build. Native packaging supplies
those exact built assets; it does not copy or author a second Settings UI.
`amplifierSettings` v1 has `read()` and `perform(action, args)`, both returning a
nonsecret snapshot. Explicit actions and argument types are defined in
`WorkspaceSettingsRequest`; a snapshot revision fences stale controls.
`amplifier-settings-changed` supplies updated observations, and offline native
menu navigation uses `amplifier-settings-navigate` with one six-group name.

The window presentation interface remains separate and presentation-only. Native
reads/actions require its exact active root document and registration, or the
packaged local file; subframes, other URLs and retired/inactive host documents
are refused. Local service mutations additionally require the exact managed
local context. Native sheets retain all credentials and consequential approval.
The reviewed web source is `40a75c310f72cd1697d432ffd994eec47d0ab3d0`
(the same tree as tested `e12647c971562dd2a284bc0bf268500873724b7d`).
Its offline entry loads the same Settings components as a classic bundle, because
an external module did not execute under WebKit's ordinary local-file loading.
No local server, private WebKit setting or duplicate presentation was added.
Native builds reuse the exact published assets named in
`shared-settings.source.json`; the staging owner verifies their source and hashes.

At native `6fdf396fd1d09c430203a502ab1323845253346f`, actual macOS compilation
and request tests passed. An offscreen, nonpersistent WebKit instance rendered
General, Updates and Computers with the production bridge and synthetic native
state, then completed a preference action. It made no network request or action
on opening. This qualifies local resource loading and the bridge, not window
focus, the user's installation, real service operations or installed adoption.

## Saved installation channel source candidate (2026-12-11)

Complete apps read the person's channel through the exact managed installation's
`channel --json`, including while its service is stopped. Accepted Unified
`3b602282e4fcf9fcc133753a98e84cbc3c4be2d1` (PR 2870; delivery planned in .24)
returns the local saved/default channel without starting the service or resolving
any remote catalog or recipe. Native code does not read private settings itself.

The three channels `recommended`, `preview` and `experimental`, and the targets
`darwin-aarch64` and `darwin-x86_64`, map directly to signed feeds at
`https://raw.githubusercontent.com/microsoft/amplifier-unified/release-channels/macos/<channel>/appcast-full-<target>.xml`.
The existing release-channels publisher owns these feed files alongside channel
promotion. Original signed feed bytes may carry forward when a release changes
only the app/service. Sparkle owns signature verification and native version/build
choice. An unavailable channel or feed never falls back to the global feed.
Client-only builds retain their existing independent feed behavior.

Manual checks read the saved channel asynchronously before invoking Sparkle.
Automatic checks use Sparkle's synchronous admission delegate, then continue the
same check kind once after its declined session and the local read both finish.
There is no remote prerequisite to admission, extra timer, persisted selection,
second updater or service action. A new Sparkle session with a cached update uses
this same local-only read; the adapter never inspects or reconstructs its cache.

An explicit pending-install callback is already admitted and continues directly,
without another preference or network read. Sparkle retains cached/deferred
updates and normal Cancel/Skip/Dismiss choices. Existing workspace/draft/relaunch
guards remain. No cache editing, reflection or new pending-update store is added.

Source tests cover channel/target mapping, local-only response decoding, admission
ordering and exact installed command reads while stopped. Native compilation,
actual manual/automatic and cached Sparkle sessions, signed feed publication and
installed adoption remain pending; source tests do not claim those outcomes.

## One local Update and app-only restart source candidate (2026-12-11)

The native presentation pairs with web revision
`18466d34d9b31cb1737ad343171f13c857c8c481` (reviewed `7d322f2`). Version 3
adds the native-owned `localMaintenance` boolean. Only the exact managed local
registration suppresses the web page's duplicate primary maintenance controls;
remote computers retain their own controls. Version 1/2 parsing is unchanged.

One local Update uses the installed launcher's existing `service status --json`
and `update --json --request-id` interfaces from Unified
`62552af0ca16a5b511c0999f60414845fa6f43f2`. It submits the service request once
and leaves Sparkle responsible for the desktop package. A stopped service stays
stopped; a component refusal does not prevent desktop replacement. Status reads
reconcile the saved request without replaying it, using current owner results.
The public command result is flat, as printed by `cli._maintenance`; the internal
status reader's nested command record is not another supported schema. A click
with an unanswered request observes only. Confirmed admission or refusal retires
that transport record; current success or the owner's explicit idle eligibility
also retires it after a check clears the old intent. The observing click sends
nothing; a later explicit Update can make a new request. Unavailable, working or
ineligible state grants no new request. There is no failure-dismissal workflow.

Sparkle relaunch uses the selected client's fixed `amplifierViewLifecycle`
interface. Native Preferences retain opaque view IDs, exact registration/profile
bindings and window frames; the web client owns drafts and reading state. A
changed registration is never retargeted. Current unsaved editors, connection
forms and local submissions can keep the app open; service-side work and past
failures cannot. Normal Quit keeps its existing Quit-and-Stop meaning. App-only
restart does not stop, start or repair the service.

The source adds existing-fixture WebKit, installed-command and Settings checks.
Native compilation, the actual paired two-process restart with service unchanged,
signed delivery and installed adoption remain separate pending results. Saved
window frames do not claim restoration of full-screen or minimized OS state.

## Complete-installation transition candidate (0.1.24)

Existing paired installations receive an informational Sparkle offer linking to
the complete download. That offer has no archive enclosure, so it cannot replace
only the app and leave its old helper behind. Publication requires complete
packages for both Mac architectures. After the one-time installation, each
complete app uses its existing architecture-specific Sparkle feed.

The signing producer can compose a new application with a compatible retained
runtime. It verifies the original archive and dependency graph, signs the native
files through the existing Developer ID owner, and records the changed signatures
separately. The original runtime materialization remains unchanged evidence;
new signing and package qualification are still required.

## Embedded Repair admission source candidate (2026-12-10)

Complete downloads delegate Repair admission to their bundled setup owner for the
selected consumer root; no working old launcher or browser trust is required.
There is no new wire field or fallback. Native-only downloads retain the independent
online helper's witness protocol. See the [assessment](contract-assessment.md#embedded-repair-admission-source-candidate-2026-12-10)
for evidence limits.

## Same-window Settings source candidate (2026-12-10)

This candidate pairs the native adapter with web PR211, accepted revision
`b235d478096b6da619841bafaf9232a6300a050d` (reviewed `522cf696`). The exact
[`native-window.md`](https://github.com/microsoft/amplifier-client-web/blob/b235d478096b6da619841bafaf9232a6300a050d/docs/native-window.md)
version-2 contract supplies only `settings: null | {group: null | groupName}`
in the closed layout message. Adapter and state versions match. Version 1
retains its original parser and fallback; version 2 is enabled only with the
same-window native content factory. No group chooses a host or grants an action.

The six presentation names map to the existing host page identifiers
`chat-input`, `ai-connections`, `computers`, `appearance`, `updates` and `privacy`.
Warm links share the existing URL-only LaunchQueue with chat links. Host sign-in,
editor guards and latest navigation remain shared-client decisions. Reset stays
separate. Native preferences keep the saved keys and login, Sparkle, Keychain,
connection and journal owners. A mounted group never writes the saved native pane.

The earlier separate native Settings window and Settings-only WebKit window are
removed together. The native-only fallback uses the same window; no host means
no synthetic browser origin/profile. Source checks, ordinary native CI, exact
paired installed execution and release/adoption remain separate. The earlier
native47 guest/media is retained unchanged and does not qualify this candidate.

The paired host launcher identity correction remains unchanged: native setup
accepts the returned root's exact `bin/amplifier` or retained
`bin/amplifier-unified`; later observation selects only the launcher recorded
for that installation, without aliases or replay.

## Recovery navigation and fresh computer choice candidate (2026-12-04)

The native Reset entry opens only the explicitly managed local installation's
`/?settings=reset` page through its normal workspace and sign-in. The common
client owns that closed navigation route; the host owns `maintenance.reset`,
its preview, operation identity, confirmation and outcome. The restricted Tempo
grant gains no maintenance authority. Native Keychain, registry, login items
and OS trust are not cleared by a page load, failed request or unknown result.
Existing workspace pages and unsent drafts stay open in their original windows.

The fresh completion alert is now checked through the existing native AppKit
check. Only an explicit Open or Done saves its computer-access checkbox; an
interrupted modal supplies no choice. Existing `InstalledAppHandoff` admission,
same-operation passive observation and the canonical Computers owner are
unchanged. Repair never offers a new access choice.

Reviewed shared direction: lifecycle LC7 at `40046a` and common design/source
`d067e3a221136e96a70fa194952fbc93b04ec9bf`. The new Reset page navigation must be
paired with its accepted canonical web selection. Source checks, native CI,
signed package delivery and actual OS consent remain separate results.

The per-user removal adapter selects the canonical `--remove --confirm-pipe`
bootstrap and closed `--remove-request` observation wire from Unified
`fd4f3eebadf2848ea1afb3c24c7ab73b369e2f3f`. It retains the original plan identity
in the existing private Installer handoff before sending confirmation. A lost
result, an unknown operation, or reopening after launcher deletion uses only
external observation; no service start or access request is inferred. A
deliberate reinstall may retire this marker only from its exact completed Setup
frame, saved result and process exit, including the operation and retained binding.
The existing `--operation-request` transport at shared source
`ea141b9bd4c3e3bec1d65d276bb85298047e5ae4` observes that handle and admits
Start only after explicit Open. Done leaves an unregistered service unstarted.
Start admission is durable before sending; a submitted or unknown request is
only observed on reopening. An older Computer Setup choice remains recorded
and inert for the replacement operation.

This wire removes **this account's host**, not the shared Mac application.
Native credentials/preferences, login items, certificate trust and the fixed
Application/Installer bundles remain. The separately approved shared-software
slice uses administrator-confirmed removal for all accounts through a signed
no-payload package. Other accounts' possible future use is not an exclusive-use
requirement; current native/helper activity still refuses removal and no host
or other user's process is stopped. The signed admission marker requires the
matching current app/helper pair. Optional same-user native settings cleanup
has a separate confirmation; shared/unproved trust is retained. See
[shared removal architecture](architecture.md#shared-software-removal).
Source, native CI, paired signing and actual installed removal remain distinct;
the earlier per-user host result does not qualify shared software deletion.

## Paired-installer update offer candidate

The `0.1.19` app and installed Installer helper must arrive together. A signed
informational item in the native feed offers the already-public complete PKG
without presenting the app-only ZIP as a complete update. It names native build
`20`, display version `0.1.19` and minimum macOS `26.0`; its `<link>` is the exact
version-specific HTTPS package URL and it has no enclosure. Existing full feeds
retain their independent continuity checks. Source acceptance, feed publication
and actual installed-offer acceptance remain separate.

Reviewed dependency: Sparkle `2.10.0`, exact
`eef1a539a373c1f1a320624b1130fc5de7b2e100`. Its
[feed reader](https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/Sparkle/SUAppcastDriver.m#L95)
verifies the complete feed content using the configured public key before item
parsing. Even its failed-signature recovery mode
[rejects informational items and their links](https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/Sparkle/SUAppcastItem.m#L720).
The existing
[`sign_update` XML path](https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/sign_update/main.swift#L237)
uses Sparkle's
[feed-content signature format](https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/common_cli/Signing.swift#L82);
there is no new signing mechanism or key.

An item with a link and no enclosure is informational. The standard
[Learn More action](https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/Sparkle/SUUpdateAlert.m#L141)
opens the URL and dismisses the notice; it cannot certify the downloaded PKG or
observe an installation outcome. The package keeps its Apple signature,
notarization/Gatekeeper, normal Installer closure, same-account and confirmation
boundaries. Sparkle's supported `package` mode instead invokes the command-line
installer as root; `interactive-package` was removed in `2.8.0` and is not a
supported route to Apple Installer in the pinned dependency.

Installed `0.1.17` Check/dismiss/link qualification is pending. Prior `0.1.19`
package results remain evidence of those exact Installer journeys only; neither
source inspection nor a valid feed signature proves an installed update offer,
successful package installation, app relaunch or helper replacement.

## Same-account native Repair source candidate (2026-12-03)

For native-only downloads, the existing installed Installer has an explicit same-account Repair role,
sharing the canonical confirmation flow and read-only effective trust check.
The app captures a freshly observed managed local identity and certificate
witness; the helper revalidates it after each confirmation and at completion.
For that same connection, Repair uses normal macOS SSL hostname evaluation with
default system anchors and matches the evaluated leaf and terminal CA to the
captured certificates. Existing hostname-scoped trust is sufficient; no trust
setting is imported or widened. Fresh setup and browser-wide readiness retain
their separate stricter checks. Native TLS success alone is not browser sign-in.
It consumes the shared bootstrap's restrictive `--existing-home` option with
`--repair --adopt-existing`, preserving canonical target/selection authority.
The matching common bootstrap is required; no older command fallback exists.

This role has no privileged parent or trust import. An unproved connection,
missing helper or required new trust stays on the ordinary signed-package path.
The retained helper must be delivered by the paired package; native-only Sparkle
delivery cannot update it. Native menu/local Settings are the entry points;
the presentation bridge grants no web Repair action. Source tests, native CI,
signing, paired Repair and kept-device adoption are distinct evidence.
The effective-trust correction's focused cases use synthetic certificates and
in-memory test anchors without changing OS trust. Native `0.1.22` source
`5afaba00266413dc913a010f501c9b14617813b3` passed native CI `48231316183`
and paired signing `48232307041`, including separate Installer/Uninstaller
notarization and Gatekeeper checks. Its package was held before publication or
installation because ordinary Apple Installer still used the browser-wide
completion path described below. Actual retained-connection Repair remains
separate from those source and signing results.

### Paired package over an existing installation (2026-12-09)

Ordinary Apple Installer launches `user-install` without the explicit menu
Repair witness. It must still send `UserInstallReport` to the privileged parent
and receive its `TrustReply`; giving it the menu role would break that protocol.
The package instead consumes the canonical completed `consumer` or `script`
result. Unified owns discovery, confirmation, the original operation and
preservation of the existing network during adoption or repair. Frame, saved
result and process exit must agree before native completion uses that result.

After binding the returned root, home, origin and CA path, completion privately
reads the exact CA and leaf, verifies the returned CA fingerprint and evaluates
that hostname with default macOS SSL trust. The evaluated leaf and terminal CA
must match those certificates. A successful retained connection returns no trust
request through the unchanged parent exchange. Failed evaluation does not claim
readiness; mismatched or unsafe material remains a refusal. The existing
explicitly governed browser-trust/import recovery path remains available.
Fresh setup keeps its stricter browser-wide checks, and stopped completion makes
no connection-readiness or Start claim. The explicit menu Repair continues to
verify its captured witness before effects and at completion.

This native-only correction reuses the original Unified `0.142.9` bootstrap at
`aacd46ec7de6ee3c1dbe0a4bde70e76569b7d920`; it changes no bootstrap wire or
host lifecycle owner. Affected source checks, native `0.1.23` CI, paired signing,
publication and actual installed adoption remain separate pending results.

## Native unsent-draft candidate (2026-12-03)

The private native journal has an optional `composerDraft` beside its existing
pending replies. Older journals without that field load unchanged. The draft
retains an exact service, address, host and optional chat, plus untrimmed text;
loading it creates no message, chat or command identity. A changed, forgotten,
paused or unavailable destination is never replaced by the preferred computer.
The existing native Send transaction removes the draft only when the new pending
reply has been saved successfully. Notification replies do not clear it.

This source slice covers native Tempo close/confirmed-quit/explicit-reopen
continuity. It adds no host wire interface, webpage checkpoint, workspace
restoration or unattended Sparkle behavior. Native source CI and actual signed
client adoption remain separate evidence.

## Installer decision presentation candidate (2026-12-03)

The package now consumes the common POSIX `--confirm-pipe` plan/decision/result
interface. Unified owns actual action, channel, candidate/installed version,
selection revalidation and operation identity. Native presentation retains one
background process while the person confirms, cancels or changes channel. A
nonconfirmable plan is drained without a decision. Each plan includes the closed
`requiresPrivateFolder` Boolean. Only the
explicit offered **Make private and continue** choice carries its matching
`privateFolderConsent: true`; ordinary confirmation cannot supply it. Strict
frame/result-file/exit agreement precedes the existing trust exchange. Canonical
cancellation exits 2
before the helper waits for `TrustReply`; it cannot claim readiness or a handoff.

Pure wire types live beside the existing package/channel policy; process and
preparation custody stay in `OnlineBootstrap`/`PackageProcess`. The existing
AppKit progress owner presents one plan at a time. Return/Escape defaults and
held-key guards are retained, including **Done** for a stopped completion.
Standalone embedded setup, remote connection, service and trust owners are
unchanged. Source checks, actual AppKit interaction, physical keyboard/foreground
admission, signing and paired public delivery remain separate.

The reviewed common source is Unified
`02ebf85e70a3b2dfd6f0700f2b9f57301ab49d82`, including the plan/confirmation base
`864bc1c261f8aa889b8d2579a43055b886390ca7` and explicit folder-consent extension.
The closed wire record's SHA256 is
`21b0072560ffb1cd6081576f2f60738bb8ff5ab90db6e2bf5b92b8e737acd180`.
This candidate must be assembled with that same-interface bootstrap and backend;
it does not fall back to an older `--yes` invocation. Source acceptance and exact
paired signed-package qualification remain separate.

## Standard online package candidate (2026-12-01)

The standard package consumes Unified's canonical bootstrap and public
Experimental/Preview/Recommended channels, preserving the saved choice when
omitted. Its current confirmation invocation is described above and in
[online installation](online-installation.md); successful results retain the
existing `network.caCertificate` and DER `caFingerprint` boundary. Exact shared
revision and bootstrap digest remain required build inputs; no paired release
is claimed here. Machine-wide trust is a deliberate MR4 extension under Installer
approval, with unchanged user-owned lifecycle, data and private-key boundaries.
Existing effective user/admin SSL trust is reused and retained origins are not
rewritten. Source and packaging tests do not establish native qualification or
signing credentials needed to distribute the package.

## Existing consumer repair candidate (2026-12-01)

The native repair action consumes Unified's canonical `canRepair` discovery
field and existing prepare/activate/observe/start operation protocol. The reviewed
shared source is the single-application-installation candidate based on
`f27a1357a85c87152769b2e2563283e3702e8a9b`; its exact accepted revision must be
recorded before paired release. Native setup preserves the opaque selection and
original requested destination, then binds results and operations to the owner's
actual installation root. A ready consumer keeps its normal connection action;
repair is a separate explicit choice. Missing repair permission keeps the current
behavior. Neither unknown operations nor failed discovery authorize preparation.
The backend alone validates the same/newer bundled version and owns replacement,
rollback, data and service state. This is a source integration record, not signed
installer or real-host repair qualification.

## Consumer migration candidate (2026-11-30)

Fresh local browser trust uses the verified host payload's
`consumer_setup` action `local-browser-trust`. The request binds the installed
root, external data home, selected HTTPS origin and root/leaf DER fingerprints;
the reply must retain those values and the saved installation identity and port.
The canonical owner validates authenticated installed readiness and constrained
certificates without changing trust. Native setup alone handles macOS consent,
SSL user trust and its recovery. Compatible existing trust is reused read-only;
an unavailable validator remains a visible connection failure, not an
"already running" result. This replaces the local dependency on the unshipped
remote-offer module; it does not qualify remote offers or claim fresh GUI success.

The opt-in hosted fresh-Setup fixture can provision an ephemeral password for
its disposable signed-in runner account and answer the actual macOS certificate
trust prompt. It keeps the password outside artifacts, never injects trust or
changes authorization policy, and removes the private password file even after
failure. Account disposal belongs to the hosted VM lifecycle; no existing login
keychain is reset or unlocked. These fixture checks are not a fresh-install pass:
the selected signed Setup still needs its actual UI, trust, and model result.

The retained local-HTTP addition consumes the explicit
`network.mode: retained-loopback-http` reply from Unified's setup owner, with a
numeric loopback origin and port and absent/null CA fields. It preserves an
existing script or adopted consumer connection without requesting certificate
trust. HTTPS replies keep their existing shape and checks; fresh setup remains
HTTPS. The hosted legacy journey now tests the untouched default HTTP script
installation. Source checks, signed native compilation and actual installer
interaction remain separate evidence.

Standalone Setup now uses Unified's structured discovery and durable operations
from `efac24a06` for recognized script installations and fresh installs. It keeps
the installation's data roots and identity, follows the backend's explicit
Continue/Start permissions, and treats an uncertain operation as observation-only.
An explicit Update can pause an unchanged idle installation through its normal
service owner; discovery never stops or starts it.

The native adapter at `f1668cc56b86c2c8b4cb824d48e8ce38fea318aa` passed 46 focused
Mac tests, including all 11 actual backend replies. Existing custom installation
locations and saved HTTPS addresses retain their certificate checks. These are
source interoperability results. Signed Setup, actual fresh installation,
install-over migration and real-model qualification remain separate requirements
before the corresponding platform download is advertised as ready.

## Complete-download candidate (2026-11-28)

The local setup adapter targets Unified's structured setup at
`2fdba567bf48adc8dced8f3c8e22d9342d0a0e0b` (draft Unified #2550), including
the stable installed launcher and authenticated readiness result. The full
package uses Unified's desktop composer with `CLIENT-INFO.json`; its original
host archive and manifest digests are embedded before final signing. The normal
client build still contains no host payload. Client update authority remains
Sparkle and host update authority remains Unified.

This is an integration record, not released compatibility. Exact candidate
signed-host and full-app update results are recorded in the
[assessment](contract-assessment.md#complete-download-update-channel-candidate-2026-11-29),
separately from source tests. Interactive browser trust, nearby-host selection
and real network transitions remain unqualified; the candidate results do not
establish a complete fresh consumer-machine journey.

The browser-trust repair targets Unified candidate
`b7f1483d4fe1c3332b07b738d805763917967134`: its canonical validator requires a
critical constrained CA, and its Mac importer writes SSL-only user trust without
the hostname policy string ignored by Chromium. The native adapter applies the
same compatible-rule check before reusing trust and uses that validator for
local setup too. Existing pending trust operations retain their recovery guard.
Source checks and a rebuilt package are distinct from real Edge acceptance;
no published compatibility is inferred from this candidate selection.

The nearby acquisition candidate uses Unified's existing `/setup/connection`
route as a public, credential-free offer; the authenticated API alias remains
protected. Older hosts which require sign-in on that route retain the explicit
file-import fallback. Discovery does not authorize trust: source validation,
exact selected identity and observed TLS leaf, and independent code comparison
remain mandatory before the existing OS approval flow. This source pairing is
separate from the retained signed `91ba8ab` host and `e8abfb1` native artifacts;
those bytes do not contain automatic nearby acquisition.

This is a reviewed-input and qualification record, not a compatibility claim
about every newer host. [MR6](../contracts/mac-connection-release.v1.md) and
Unified CD3/5/6 govern how it changes.

## Shared contract baseline

Reviewed Unified baseline: `b9e114244380295821a5faa29c9c9512c8dc3365`.
The coordinated documentation revision below adds desktop consumers/DC without
changing wire fields or runtime behavior:
`03d698ed5a86cd78213f90a725d95fb52ca5087d`.

| Promise / specification | Exact reviewed source |
| --- | --- |
| Shared-client destination | [Vision](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/docs/clients/VISION.md) |
| Common experience and interaction economy | [CX1–8](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/contracts/client-experience.v1.md) |
| State, authority and recovery | [CS1–8](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/contracts/client-state.v1.md) |
| Desktop behavior | [DC1–6](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/contracts/desktop-client.v1.md) |
| Ownership and change discipline | [CD1–6](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/contracts/client-development.v1.md) |
| Shared desktop journeys and planned Windows consumer | [DJ1–DJ7 / DSK1–5](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/docs/clients/desktop-clients.md) |
| Browser approval and credential scope | [Native pairing](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/docs/clients/native-pairing.md) |
| Bounded observation and attention | [Observations](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/docs/clients/observations.md) |
| Current commands and receipts | [Live sessions](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/docs/clients/live-sessions.md) |
| Exact-chat navigation | [Chat links](https://github.com/microsoft/amplifier-unified/blob/03d698ed5a86cd78213f90a725d95fb52ca5087d/docs/clients/chat-links.md) |

Review this record when shared contracts or public APIs change. A pin identifies
what was read; it does not freeze supported hosts, claim runtime acceptance of that
commit, or permit ignoring later security/behavior changes. Before merging a
consumer change, confirm the referenced shared documentation has been integrated.

## Released client and tested peer

| Item | Evidence / limit |
| --- | --- |
| Public client | 0.1.0, build 1, source `22acd60acf4c3a46ab55b00a6f0ffa5b5d01a394` |
| Native acceptance | macOS 27.0.1 / Apple silicon; signed distribution and synthetic integration described in [release readiness](release-readiness.md) |
| Host fixture lineage | Owned synthetic fixture with tracked pairing changes through `2e63792063c1a3cd6ae46d8d150b64584c14cd4b`; integrated upstream as `a360a5626c851a50187c14fc7ec849d453c0a76f` in [PR #813](https://github.com/microsoft/amplifier-unified/pull/813) |
| Host qualification limit | Fixture used an editable source overlay, not a pristine released artifact. A complete immutable fixture-tree digest was not retained; this lineage is not exact released-host certification. |
| Oldest compatible release | **Not yet qualified.** Do not infer it from the fixture version label or merge date. |
| Latest released host | No fresh 0.1.0/live-host matrix established by this documentation change. |
| Protocol | Current HTTP native attachment and companion adapter, `protocolVersion:1`; restricted credentials use `companion-v1` |
| Target AHP/ACP | Architectural destination; not implemented transport in 0.1.0 |
| Windows | Planned consumer of shared contracts; no implementation or qualification supplied by Mac results |

## Required behavior and fallback

| Surface | Client dependency | Unsupported / recovery behavior |
| --- | --- | --- |
| Browser approval | Pairing endpoints and restricted `companion-v1` token | Unsupported, denied or expired pairing leaves the saved connection intact. Manual token is explicit, disclosed full host authority; it is not automatic escalation. |
| Attachment and reads | Native attachment, protocol version 1, bounded companion/activity pagination | Reject mismatched protocol and invalid/repeated cursors; do not turn an incomplete traversal into a complete attention baseline. |
| Quick chat and replies | Managed creation, conversation send, durable command receipts and host identity | Preserve uncertain intent; explicit Retry uses the captured destination and original identity. No automatic downgrade to another operation. |
| Navigation | Exact host-local chat URL; supported installed-browser launch behavior | Other browsers retain ordinary URL navigation. A successful OS launch callback alone is not proof of target/window reuse. |
| Agent-created classification | Host observation metadata | Absent metadata is unknown, not permission to guess from titles. Existing pinned/followed policy remains explicit. |

The current adapter is documented as temporary by Unified. A future adapter
change needs its own capability/version and peer qualification; neither a Windows
implementation nor a new protocol should inherit Mac compatibility by assumption.

## Method sources reviewed

- Converge family: `c63f1e6bea6d93e5ffb86b0e3dbcc698391cbe9c`,
  [format rationale](https://github.com/microsoft/amplifier-converge/blob/c63f1e6bea6d93e5ffb86b0e3dbcc698391cbe9c/docs/FORMAT.md).
- Converge Method: `86b9a4a457df22c48b80a4c423b3e421dd309292`,
  [documents](https://github.com/microsoft/amplifier-converge-method/blob/86b9a4a457df22c48b80a4c423b3e421dd309292/contracts/documents.v1.md)
  and [settling](https://github.com/microsoft/amplifier-converge-method/blob/86b9a4a457df22c48b80a4c423b3e421dd309292/contracts/settling.v1.md).

We apply explicit direction/state, stable observable clauses, one home per rule,
and gap-derived work with evidence. As in Unified's adopted method, this does not
import Converge's formal ledger service, session topology or exact line budgets.
Future changes to the product promise require approval before implementation.
This packet records previously approved behavior; it does not certify compliance
with the whole Converge kit or ratify future device capabilities.

## Multiple-service review (2026-11-10)

Reviewed Unified source `c49ac18f065b9315ead1323d0fa0e33d3e36c0ff`:
shared-client vision, DC1/4/5/6 and CS1/2/4/5. Those rules already identify host,
conversation, authority and private view state; no shared contract or wire change
is required to register several services in one Mac client. The Mac implementation
extends MR1/3 and MP3. The reviewed source is not a claim of live-host or
released-package acceptance. Each service still needs the supported companion-v1
API and its own explicitly approved credential. Unsupported or offline services
remain independently unavailable. Browser execution enrollment is separate and
unchanged. Windows can follow the same shared destination/authority promises but
needs its own registration UI, secure storage and platform qualification.


## Generalized observation cutover candidate (2026-11-16)

Reviewed accepted Unified baseline `46f0fe683b6bf87914fcda170e0ef3f6bd26f67f`.
The coordinated service successor adds `observations.identity:true` and
`observations.dismissals:{version:1,action:"presentation.dismiss"}`, generic read
permission for existing restricted credentials and durable shared receipts.
This client requires those explicit capabilities. It does not use `/api/companion`
or retain a legacy feed fallback. The historical 0.1.0 compatibility table above
is release evidence, not the current candidate wire requirement. The oldest
released service supporting this successor is not yet qualified.

The retained `companion-v1` name describes a credential scope, not an adapter.
Existing Keychain credentials, host registrations, private layout preferences and
uncertain reply intents remain intact. Unsupported hosts independently show an
update requirement. Service and native candidates must be qualified and adopted
before the service removes its temporary old-client adapter. No actual live
adoption is claimed by this source change.

Candidate shared wire owner: [presentation contract](https://github.com/microsoft/amplifier-unified/blob/e7bc197dd/docs/clients/presentation.md) at `e7bc197dd`. This is a coordinated candidate, not an accepted service release.


## Native workspace candidate (2026-12-02)

The common product documents move to [Amplifier product](https://github.com/microsoft/amplifier/tree/main/docs/product).
The workspace uses the connected host's ordinary public web routes/sign-in and
existing companion observation only. The selected floor is macOS 26, covering 26 and 27 per the
[Apple version listing](https://support.apple.com/en-us/109033) checked December 2,
2026. Persistent isolated profiles use public WebKit APIs. Old OS installations
must not receive this new app through a compatible-looking Sparkle entry. No new host API or increased
companion grant is assumed. Existing client identity and private state remain.


## Native header presentation candidate

The workspace header consumes version 1 of the web client's
[native presentation seam](https://github.com/microsoft/amplifier-client-web/blob/main/docs/native-window.md).
Only current-document layout and native computer-menu presentation cross it;
older clients retain native title/menu fallback. This is independent of host
pairing, service control and restricted companion credentials. Paired shared-web
and signed installed qualification remain separate from native source checks.

## Native chat launch delivery

The workspace adapts the standard URL-only `launchQueue.setConsumer` interface
already consumed by the shared client. This is separate from the presentation
messages above. It preserves an engine's own queue and delegates its setter,
including the existing first-callback/initial-URL suppression; it supplies the
same consumer interface when absent. Only captured same-origin chat URLs enter
the current document. No host API, companion grant, file-launch handler or
web-to-native authority is added. Native source checks and actual paired
notification/window qualification have separate results.
