# Architecture

Shared promises and reviewed API references are indexed in
[compatibility](compatibility.md); platform obligations are in
[MP/MR](../contracts/README.md). This document describes implementation choices,
not a separate authority for attention, permissions or recovery.

## Integrated Settings and menu presentation

`WorkspaceWindows` owns one Settings experience in the current workspace
window. Menu and keyboard commands offer an exact `?settings=` URL through the
existing LaunchQueue consumer; they never reload that document, change its
computer or create a second Settings web view. The shared client owns its
navigation guards and unfinished editors. Reset keeps its separate document.

The shared client renders the entire Settings surface. The former fixed-width
native accessory and duplicate native group forms are removed. Online Settings
uses the current host document and its existing six-group navigation. Offline or
without a host, the same client build's `native-settings.html` and assets render
in a local, nonpersistent WebKit view in that window; the host page and its drafts
stay hidden and intact. Reconnecting restores that original page.

The presentation-only `amplifierWindow` interface still reports the actual mounted
group. A separate closed `amplifierSettings` v1 interface exposes the existing Mac
settings/actions. It accepts only the current registered host's root main frame,
or the exact packaged local Settings file. Reads return nonsecret preferences,
connection metadata and observed local state. Actions name a fixed operation and
the current snapshot revision; no command, arbitrary path, URL, token or
installation argument is accepted. Inactive, retired and hidden host pages cannot
act. Online actions require a mounted Settings group.

`SettingsContent` retains Preferences, registry, Keychain, login, Tempo,
notifications, installed service and Sparkle callbacks. Native sheets handle
connection entry, credentials and confirmation. The current registered local
installation determines service/Repair targets; a remote page cannot stop or
update this Mac's service. Offline selection requires one exact managed local
registration. Existing native owners recheck consequential operations. Settings
presentation never grants an action or writes a preference. App-only automatic
checks remain Sparkle's policy; the service's automatic-install choice remains
with the host and is not silently replaced by that native checkbox.

Local status is a bounded `HostSetupRunner.observeInstalled` read on deliberate
menu/Settings entry, successful local registration completion and wake, never a
new timer or a read on every chat update. Registration releases its operation
guard before that one observation so already-open native Settings content refreshes;
cancelled or failed registration does not trigger it or claim service readiness.
Only the unchanged, explicitly managed installation can offer Start or
Stop/Restart. The installed owner rechecks the registration and health around
its existing command. Native admission retains the current operation/handoff
and saved-draft guards; unknown results are reported without replay. Existing
Sparkle, Installer Repair and Quit/stop owners are unchanged.

The old PWA app-shim/profile override adapter has no production consumer in the
native workspace path and is removed with its private helpers and tests.
Default-browser handoff and isolated WebKit profiles remain. Unaccepted native
reply recovery moves intact to View → Saved messages.

## Workspace windows

`WorkspaceKit` presents the host-served UI in public `WKWebView` windows.
`ServiceRegistry` stays the only connection catalog. A profile identifier derives
from its saved registration, origin and approval generation;
public WebKit persistent profiles isolate cookies even for different ports on
the same hostname. Several windows of that identity share the profile. Browser-only registrations need no companion token. Adding Tempo retains the
workspace session; observing a different authenticated host rotates the
profile. No native API token or browser cookie is copied into it; the host handles
normal sign-in.
The workspace cannot execute native commands. Top-level navigation stays on its
connection. Deliberate external links and Open in Browser use the default browser;
an external redirect offers that handoff instead of launching it silently.

`WorkspaceChrome` supplies the bounded version-1 or paired version-2
[native presentation capability](https://github.com/microsoft/amplifier-client-web/blob/main/docs/native-window.md).
The web header fills the native title area after a valid layout handshake;
AppKit keeps its standard window buttons. An isolated top-frame WebKit content
world binds messages to the current committed document, origin and revision.
Only bounded title geometry, opaque background color and opening the native
saved-computer menu cross this seam. It grants no commands, files, cookies,
registrations or service authority. Navigation, changed registrations, failed
renderers and invalid geometry clear the presentation state and restore the
normal titlebar. A newly committed document (including ordinary Reload) binds
and performs its own handshake. Older/sign-in pages
retain ordinary native menus without another navigation toolbar. Resize and zoom
clear obsolete drag regions before publishing new geometry. A well-formed prior
viewport can arrive once during that transition; discard its drag geometry while
keeping the same document able to report its new size. Malformed input still
invalidates the presentation. Unchanged layouts never advance the revision. Fullscreen retains the computer menu without drag
regions. Native title metadata remains available to window menus/accessibility.
Computer-menu anchors use the active WebKit view's orientation and page zoom;
AppKit converts those local points to the window and screen.

Switching computers changes the current window, caching each computer's page
with its draft, navigation and zoom intact. New Window creates an independent
page. Removed, disconnected-by-choice or changed identities retire their old
pages without affecting the other computers in that window. Inactive pages
cannot present dialogs, popups or external-browser requests.
Notifications capture their original host and chat. Chat activation reuses the
frontmost work window currently displaying that exact connection/profile. An
inactive cached computer and a Reset document do not count.
The existing window owner restores a minimized match. A cold window still loads
the ordinary `?chat=` URL; explicit New Window remains independent.

Warm chat and Settings URLs enter the shared client's existing `launchQueue.setConsumer`
receiver without loading a new document. A top-frame, same-origin document-start
adapter supplies that URL-only interface when absent; when the engine already
supplies it, the adapter wraps/delegates its setter and preserves the queue,
receiver, return value and later launches. It supplies one initial-URL receipt
to settle the shared receiver's cold-duplicate handling. The engine stream keeps
that same existing first-callback/initial-URL rule separately, so a delayed cold
receipt cannot override a newer native link; later engine callbacks are forwarded.
No timer guesses whether a callback was startup, and this does not claim an
additional launch-source identity that the standard API does not provide.

Only the latest undelivered native URL is held in memory. Its Promise settles
when the consumer receives it, not when the server accepts navigation. The
shared client still owns authentication, unsaved editors, newer navigation,
errors and explicit Retry. Switching computers, closing, retiring the connection
or replacing its document discards an undelivered offer. Document/revision checks
keep late callbacks out of another page. The adapter neither sends commands nor
adds a web-to-native handler, and does not depend on title geometry or the
presentation handshake. A first load may accept a newer link before its consumer
registers; the original cold URL is not submitted a second time as a chat action.
The known sign-in document receives no offer: a never-offered URL can wait through
its normal `/login` to workspace transition. Once offered to a workspace document,
it is never replayed into a replacement document, even if no result was observed.

Native file panels, page
zoom, editing, dialogs and downloads use public AppKit/WebKit APIs. Closing a
window never stops a service. A normal Dock/app launch opens the workspace;
login and notification launches remain passive. Existing Tempo state survives.
Launch classification uses the explicit login-item Apple event or AppKit's
notification-launch key. AppKit's general nondefault-launch flag does not mean
background: it also describes
[restored state](https://developer.apple.com/documentation/appkit/nsapplication/launchisdefaultuserinfokey),
so it cannot suppress the workspace
after an ordinary Open from Installer or Applications. The notification delegate
continues to own its exact chat/reply destination; setup and service startup keep
their existing owners.
The new-user default is applied once before creating any client state.

Canvas files arrive through the page's ordinary authenticated fetch and a
WebKit-declared download. Same-origin Blob object URLs enter `WKDownload`, which
owns the bytes before the page revokes its URL; `NSSavePanel` chooses the local
destination. The initiating frame and committed page must belong to the saved
workspace. Foreign and opaque Blob URLs, ordinary Blob navigation and external
download redirects are refused. There is no file transport in the presentation
bridge and no native credential or cookie copy. Inactive or retired pages cannot
open a Save panel. Cancel remains silent, and successful retry clears only its
unchanged preceding download-failure occurrence.

Workspace notices occupy their own native content row below the normal
titlebar, leaving the page visible underneath. While that row is present the
presentation handshake is suspended; an already-sent layout cannot restore the
transparent titlebar over it. Clearing the current outcome rebinds the same
committed document without reloading its draft or changing its computer.

`HostSetupRunner` calls the trusted same-user installed launcher for
`--consumer-setup-observe` and ordinary `service start/stop --json`. The installed
owner validates installation binding and authenticated health. The explicit
Use This Mac choice saves that returned root/home/origin on its existing registry
entry. A local address alone never grants service ownership. Remote-only
registrations install and start nothing. Existing registrations stay unmanaged.
Opening an explicitly managed local connection starts it only after observing
its stopped state. A native opening window appears before that observation and
shows startup without owning it. Repeated Open brings that same pending window
forward; closing it leaves the operation running but suppresses its later
workspace opening. A completed Installer handoff reuses its observation before
the same installed startup owner revalidates the service. Closing a workspace
has no service effect. Quit observes that
same binding, warns before stopping it, and waits for confirmed stop. The current
host seam exposes no complete active-work snapshot, so the app always warns for
a running managed service rather than claiming it is idle. Unknown outcomes are
observed without automatic action replay. Workspace JavaScript gets no service
bridge. Canonical setup owns new-install sign-in defaults; the app does not infer
a preference from the observation's `requested` field or change existing ones.
After **Quit and Stop**, `WorkspaceShutdownWindow` shows **Shutting down…**
while the existing installed owner stops each confirmed local installation.
Its standard AppKit app-modal loop keeps keyboard and pointer input out of other
windows; their existing contents are dimmed and marked disabled for accessibility,
without replacing pages, first responders or drafts. The same window covers every
stop and cannot cancel or repeat one. Existing `quitting` admission keeps Dock
reopen/navigation out and saves incoming notification replies in the existing
journal without sending them. Failure restores presentation before the error
alert. Its default keeps the app open; explicit **Quit Anyway** saves the latest
native draft and allows app termination without confirming the service stopped.
It sends no observation or service action. A failed draft save still refuses
termination, and an in-flight local operation retains its existing quit exclusion.
Remote-only quit and the managed identity/handoff rechecks are unchanged.
The ordinary menu enters AppKit termination synchronously. Its existing
asynchronous termination reply first cancels app-only restart preparation, then
observes and confirms local shutdown. Calling `terminate` from a Swift concurrency
task can leave AppKit's nested termination loop holding the main executor needed
by that reply; cancellation therefore belongs to the termination owner.
For an exact pending per-user removal, Quit uses the existing external
`remove-observe` transport instead of requiring the deleted launcher. Only the
canonical owner's fresh confirmed removal leaves that installation out of the
stop list; a saved plan, missing file or uncertain result is insufficient.
The handoff and all managed registrations are rechecked across observations and
stops. Other managed installations retain the same observation and confirmation
path, and no registration or removal receipt is discarded. This exceptional
observation retains the existing pinned-Python preparation and can require a
download; it is not added to ordinary Quit without a pending removal.
Full package/installed qualification is separate from this source.
Use This Mac first opens the single explicitly managed registration, preserving
its exact root and pause choice. Several managed installations require choosing
one in Settings. Only an account without a saved managed installation uses the
package's canonical default; no hostname alias or directory scan selects an owner.

## Current client

### Shared software removal

The separate **Remove Amplifier from This Mac…** entry opens the exact
`Amplifier-Uninstaller.pkg` embedded in the installed helper. The helper's code
signature covers a manifest binding package bytes, native source, version and
build. Both fixed installed bundles must match the signing team and build and
carry `AmplifierSoftwareRemovalAdmission = executable-flock-v1`. Older unmarked
bundles require a matching signed Installer update before this path is available.

The ordinary universal build first signs a fixed-role helper resource and builds
and notarizes a no-payload removal PKG. It embeds that package and its hash
manifest before signing the final installed helper and composing the normal
Installer. The same original artifact retains both packages and their separate
notarization receipts; native publication offers the remover alongside the
existing paired-Installer link. There is no recursive package or new downloader.
The separately downloaded signed remover remains usable to observe the original
root receipt after the installed bundles are absent; it does not reinstall them.

Apple Installer owns administrator approval. Its extracted signed helper runs
outside the two deletion targets, confirms the active account, and uses the
existing private root receipt owner. It records the original operation before
launching the installed app's closed same-user confirmation role. That child
finishes and exits before exclusive executable admission. Current app/helper or
bootstrap activity, changed identities and unsupported access refuse removal;
no other account or host is stopped. Advisory executable leases fence the marked
entrypoints, not older code or arbitrary Installer replacement. Live process
checks and exact identity checks remain necessary at each destructive boundary.

Ordinary startup takes the shared executable lease after either Finder or Apple
Installer placement. It records the opened file's actual owner and keeps that
owner, path, inode, link count and non-writable-by-others mode unchanged for the
lease. It does not require root ownership merely to run. Privileged removal still
requires the root-owned signed pair and exclusive leases; a user-owned Finder
copy is not made eligible for administrative deletion by opening it.

The read-only scanner normally classifies the kernel executable path. A missing
path (`ENOENT`) with a confirmed same-live BSD identity is still unknown, not
absence. Only that boundary may use positive kernel code-signing evidence:
Apple platform binary, signed and currently valid, never debugged. Platform-by-path
or a filename is insufficient. This distinguishes platform code from our
Developer-ID app/helper images, including an older image whose inode was replaced.
The original PID/UID/start time and kernel unique ID/exec version must stay equal
across the supplemental reads; reuse, exec, unsupported reads and uncertain
identity refuse removal. The ordinary pathname API never fabricates a path.

Argument inspection remains limited to readable Python interpreter paths and this
exceptional positively identified platform image. Both must exclude the exact
installed bootstrap argument using the existing bounded argument reader; platform
code alone cannot exclude an interpreter running that bootstrap. The reader checks
every declared argument, never interprets environment entries, and returns only a
match/refusal. Arguments, raw signing flags and process identities are not logged
or retained. The 1 MiB argument, 65,536-process and five-second scan bounds remain.
Any incomplete/nonplatform evidence remains refused, including a live missing path
that the supplemental evidence cannot classify. Existing executable leases and
signed-pair checks remain separate admission requirements.

The ordinary root-authority check qualifies known executable app/helper use and
unrelatedness. Its separate ambient all-process observation may refuse an opaque
live process on a hosted runner; it does not assume that runner-wide absence is
provable or turn that refusal into absence. Native tests also exercise actual
unlinked-process/bootstrap identity and the Swift refusal boundary. Signed,
installed all-accounts removal remains a distinct required acceptance result;
source checks or a successful package build cannot replace it.

Removal walks only the two signed fixed bundle roots through retained directory
descriptors, with bounded depth/count, no-follow opens and no symbolic-link
traversal. Only the fixed `/Applications` ancestor may retain its ordinary
root-owned, actual `admin`-group write permission; world-write, writable other
ancestors and writable selected bundles are refused. Other accounts' data, host services, credentials and all certificate
trust remain. The original root receipt records each removed bundle. Uncertain
cleanup or admitted deletion is observation-only. A completed keep-settings child
followed by a known admission refusal records unchanged, permitting a new explicit
review when the actual blocker ends; the earlier receipt is retained.

After ordinary signed Installer replacement, a fresh removal may target the new
matching pair only when **both** fixed bundle roots have different device/inode
identities from the earlier uncertain operation. A version or code-hash change
alone is insufficient. The existing root receipt owner preserves the old unknown
receipt's exact private-file bytes before the new confirmation; a preexisting
archive must match those bytes. It is never marked recovered. Same, partly replaced, missing
or unproved software remains refused. The new same-account child takes the
existing state lock, validates current pending work and obtains new consent;
historical cleanup uncertainty does not replace those current guards or replay
an earlier cleanup command.

Optional current-account settings cleanup runs as the installed app so Keychain,
SMAppService and WebKit retain their normal identity. It shares ordinary startup's
private folder and `client.lock`, including first launch, and checks file identity
and absence witnesses after awaited work. Pending/unconfirmed native replies,
drafts, pending dismissals and Installer handoffs prevent this option. Accepted
terminal native reply records may be cleared under that explicit consent; host
history is never deleted. Only the native Keychain service, native preference
domain, known native records, login item and this app's named WebKit profiles are
cleared. The native data folder/lock, other browsers, downloads, remote grants and
unknown files remain. WebKit enumeration includes forgotten named profiles,
releases retained pages, refuses active downloads and requires empty readback;
it makes no claim about default, external or former-bundle stores.

The existing `WorkspaceWindows` fetch holds a public nonpersistent WebKit store
through each enumeration, including first use in a cold cleanup process. This
is compatibility context, not a documented caller prerequisite or proof of a
particular crash cause. At the inspected WebKit revision, the public factory's
[API object initialization](https://github.com/WebKit/WebKit/blob/8ef35992003753e9c2c546fb355f35a8c5f1ffdb/Source/WebKit/Shared/API/APIObject.cpp#L52)
reaches the framework's one-time main-run-loop initialization. The context is
memory-only: our code creates no default or named persistent profile, page,
navigation, network destination, permission request or policy change. Framework
allocation, managed-policy IPC and brokered process/session initialization may
still occur; releasing this store does not prove brokered-process termination.
The mandatory direct cold check uses this same product fetch for parent and
seed-child inventories, retains its exact two-profile deletion scope, and checks
that unrelated identifiers remain. Debugger observations do not qualify it.

The initiating app keeps its existing workspace windows until Launch Services
accepts the ordinary Installer open. A known rejected open restores that same
workspace owner; it neither closes windows nor enters Quit or host stop. An
accepted open is not replayed if a late download prevents closure. After a
successful handoff the initiating app exits without the ordinary Quit action's
host stop. This
source and its tests still require native CI, signed packaging and actual
installed removal/OS-consent qualification.

The Swift package separates the shared client, native app and setup presentation. `ClientCore` owns endpoint validation,
restricted device pairing, compact host observation, URL routing and durable
reply intent. `AmplifierApp` owns AppKit, UserNotifications, Keychain, login
startup, Sparkle and the Tempo surfaces. The client process does not embed an
agent runtime. A full download may carry a sealed standalone Unified host archive
in its signed resources. The separately installed host owns the agent runtime.

`HostSetupWindow` presents first-run local setup or an existing-host connection.
`HostSetupRunner` checks the embedded delivery's architecture and exact digests,
then calls Unified's structured `consumer_setup` entrypoint from its private
Python. Setup readiness must come from authenticated service health; registration
alone never enables Continue. Native certificate confirmation is a separate
action, followed by the existing restricted browser pairing flow. A client-only
download has no embedded payload and keeps the existing connection screen.
The verified setup/observe result supplies the normalized application `home`
separately from its installation root. Local certificate material comes only
from that bound home, including after existing-home adoption; missing bindings
or material fail without guessing `root/app`. Root/launcher identity,
certificate fingerprint and canonical constrained-offer validation still apply.
A completed consumer installation can be discovered outside the default
destination; its verified root binds the launcher and certificate operation.
Fresh and script-update operation handles remain bound to the selected destination.
For a recognized consumer installation, explicit `canRepair` enables repair with
the same signed payload and prepare/activate/observe/start commands. The prepare
request retains discovery's original proposed destination and opaque selection;
the returned actual root binds its result and every later operation. Reopening
rediscovers an unfinished repair through the canonical service registration,
including a custom installation location, without a native saved-root store.
Unified verifies that the bundled version is suitable, retains the installation's
data and connection, and owns stopping, replacement and recovery. Native discovery
never starts repair, and an unknown operation never offers another preparation.
Settings and Help route explicit Repair through this same window when the app
includes a complete payload. The selected managed installation binds discovery
and every operation; fresh setup, script adoption and another root are refused
in this role. The existing same-account connection witness is rechecked before
preparation and activation and after confirmed completion. Repair keeps the saved
registration and returns to the existing Settings observation without pairing or
requesting trust again. A stopped result stays stopped; Start remains its separate
Settings action. Native-only downloads retain the existing online Installer path.
An existing HTTPS origin is retained exactly, and leaf verification uses that
hostname. This does not create a new address or permit an unqualified trust import.

An existing local HTTP installation can retain its connection only when Unified
explicitly returns `network.mode: retained-loopback-http`, a numeric loopback HTTP
origin with its retained port, and no CA fields. The ready screen then offers
**Open Amplifier** without certificate work or a secure-connection claim. It still
uses the verified installed launcher and authenticated readiness. Missing or
unknown modes cannot enable HTTP; HTTPS validation and fresh HTTPS setup stay
unchanged. This applies to the original migration and later discovery of that
completed consumer installation. Native setup changes no network configuration.

For a fresh installation only, native Setup prefers port 8941 and chooses an
available alternative when that port is occupied. Its bounded probe checks the
same IPv4 and IPv6 wildcard listeners that the bundled host uses, without
connecting to or stopping another app. The chosen nonzero port is sent through
Unified's existing prepare request; Unified owns the saved network identity.
The probe releases its sockets before preparation and is not a lasting reservation.
Actual host binding and authenticated readiness still decide success. Adoption
never supplies a port, and an existing or uncertain operation is observed without
probing again or changing its saved choice. No address field or Terminal command
is added to the setup journey.

Transient certificate helpers use a dedicated POSIX process group. The native
runner retains its direct child until all group signals finish, preventing PID
reuse from redirecting cleanup. Host installation/service supervision stays on
its separate lifecycle path. A timed-out trust request keeps its public material
and an owner-only operation record keyed by host identity, not the current leaf
certificate or offer digest. Reopening either native app checks that operation
before starting another. Check again uses read-only OS trust verification;
completed trust can continue, and an unverified request whose helper exited offers
an explicit retry after the person finishes or cancels any macOS approval. The
retained `settled` field describes helper exit only: an OS authorization dialog
can outlive that process and commit trust later. Recovery always checks actual
trust first and never automatically imports again. Verified trust can continue
while a helper is alive, retaining its files until exit is observed. No timeout implies
rollback, and recovery never signals a process ID read from disk.

Browser-trust reuse requires both native leaf/hostname verification and a
compatible SSL rule in the user or admin domain for the exact confirmed root. A macOS hostname
`PolicyString` can pass native verification while Chromium ignores it, so that
older rule enters the ordinary confirmed repair flow instead of reporting
browser readiness. Recovery reads actual trust before deciding whether another
import is allowed. Correct SSL-only trust is reused without another prompt.
Every new local or remote trust import uses the included Unified offer validator
to require critical installation-name constraints and a CA path length of zero;
matching a local fingerprint alone never authorizes an unconstrained legacy CA.
Local setup may reuse exact, already browser-compatible trust after actual leaf
verification without importing anything. A ready legacy host that cannot meet
new-import validation and is not browser-verified is presented as an existing
installation, with no repeated Enable/Retry action or claim of browser readiness.
The existing standalone and remote-connection import writes only to the person's
login keychain, for SSL, without a hostname policy string. The standard online
package has the separately approved machine-wide boundary described in
[online installation](online-installation.md). Both use names permitted by the constrained
certificate, including localhost/loopback, rather than the former additional
remote-host-only OS restriction. Actual leaf/hostname verification remains
required. Native TLS success still does not establish an installed browser's
acceptance or sign-in.

This adapter is a draft integration. Exact signed full-package assembly and an
ARM64 and Intel Sparkle updates are qualified in the [assessment](contract-assessment.md).
Native certificate interaction, physical nearby-host selection and real network
transitions remain unqualified. No full installer release is claimed by these
candidate checks.

`NearbyHostBrowser` observes Unified's existing `_amplifier-web._tcp.local.`
Bonjour publication only while the connection window is open. `NearbyHosts`
validates the installation-name/HTTPS contract, coalesces duplicate hints and
rejects conflicting origins. Saved registrations match only their original
origin; Bonjour's installation ID is not the companion's authenticated host
identity. Selecting a saved row performs a fresh authenticated identity check.
Choosing a new nearby row downloads only its fixed `/setup/connection` public
offer. A dedicated ephemeral transport sends no credentials or cookies, follows
no redirects, bounds time and bytes, and accepts a bootstrap TLS challenge only
for that exact selected HTTPS origin and GET. Its peer certificate and downloaded
material remain untrusted: the included Unified validator checks the constrained
chain, then the native adapter requires the exact selected installation/origin
and the observed peer leaf to match. Only the existing independent comparison
code confirmation can enter `TrustOperation` and the ordinary OS trust prompt.
This bootstrap never changes the normal authenticated transports or system TLS
policy. Explicit connection-file import remains the fallback for an unreachable
or older host. No advertised address changes a saved credential, registry entry
or captured pending action. Cancellation retires the original fetch; a late
result cannot reopen a closed window or grant trust.
Local-network denial leaves the saved/file paths available. Tailscale alternate
origins are not silently substituted; that needs an authenticated association
contract, independent of local discovery.

`HostClient` uses the host's current HTTP API. It attaches a native client,
follows the advertised bounded sessions/attention/activity collections and polls
every five seconds. It requires identity and shared-dismissal discovery; unsupported
hosts remain unavailable without a second feed or credential escalation.
Errors back off to sixty seconds; waking the Mac reconnects. Response previews
are bounded and requested when needed, not by loading the whole history.

The host owns canonical attention receipts, exact-state shared display dismissals
and chat classification. Local
notification delivery deduplication is not another unread-state authority.
Commands capture their endpoint, durable host identity and chat before waiting.
The journal retains original command IDs before sending; reconnect never replays
old uncertain replies automatically. The host owns command admission and receipts.

`companion-v1` grants compact reads, bounded previews, managed-chat creation and
sending messages plus exact-state display dismissal. The loopback native overlay
can also answer ordinary tool approvals through `POST /api/ink/approval-respond`
with a required `expectedRequestHash` and, when supplied, `expectedApprovalScope`.
`capability:` / `external:` approvals still require Amplifier UI; non-loopback
companions are refused. This does not grant settings changes, arbitrary filesystem
access, device administration or local browser control. Native client IDs are
separate from credentials and are bound to the approving device.

## Local identity and storage

The app bundle and Keychain service use `com.microsoft.amplifier.macos`.
Preferences use the app's standard defaults domain. The owner-only journal is
`~/Library/Application Support/Amplifier for Mac/journal.json`. Keep these identities
stable after public release. Changing branding does not require changing storage.
No credential is placed in preferences, navigation URLs, release metadata or logs.

The official icon is compiled into the main app bundle; avatar artwork resides
in the generated `AmplifierMac_AmplifierApp.bundle`. Both are signed with the app.
Release signing includes nested Sparkle code before signing the containing app.

## Native workspace and installation

`WorkspaceKit` renders the host-served web client in native windows. The app's
one saved-computer registry serves workspace navigation, Tempo and notifications.
Each registration keeps its own persistent WebKit session, and each window keeps
its views and drafts when switching computers. Normal host sign-in needs no
companion grant. External navigation offers the ordinary browser; the page has
no privileged JavaScript bridge or native credential injection.

The online package includes this app and the existing native Installer. Unified's
bootstrap/installed launcher remains the setup, repair and service owner. A
private transient setup input binds the exact installed root/home/origin to the
registry after observation; the installer never writes app preferences. The
[online package](online-installation.md) describes handoff and signing. Source,
native checks, signed distribution and actual installed journeys have separate
results in the [assessment](contract-assessment.md).

## Alternate origins: proposed next boundary

This is a proposal, not implemented route switching. Unified's authenticated
native attach response (`client_observations.py`) is the existing owner for a
versioned connection capability. A candidate capability would bind its durable
`hostIdentity`, consumer `installationId`, canonical local origin, and currently
ready Tailscale origin, with a revision and expiry. `consumer_network.py` and
`consumer_tailscale.py` remain the origin/certificate owners. Bonjour stays an
untrusted hint. There is no additional enrollment service or peer-grant ledger.

The client would store accepted route metadata on the existing registration,
separately from its original Keychain credential account and captured pending
intents. Before sending credentials to an alternate origin, it must prove that
origin is the same accepted host. A cached name association alone is insufficient
after a MagicDNS name is reassigned or a route certificate changes. The smallest
bounded version can pin the authenticated route certificate with a finite
expiry, then require reconfirmation on change. Seamless rotation while the
original route is unavailable needs an additional public, nonce-bound identity
proof using a previously accepted host key; its protocol and key lifecycle must
be specified and tested before adding automatic switching.

The shared owners are Unified's `contracts/client-state.v1.md`,
`contracts/device-connections.v1.md` and `docs/clients/native-pairing.md`; Mac
`ClientCore` would implement the negotiated capability. Windows needs its own
adapter acceptance. Cases must include spoofed hints, reassigned names, changed
certificates, expiry/revocation, missing old routes, stale replies and pending
messages through a route change. Unsupported hosts keep today's exact-origin
behavior. A PWA remains a separate origin-bound browser installation: an
authenticated native route association does not move browser cookies, service
workers or unsent forms between `.local` and `.ts.net`. Prefer a stable trusted
origin and explicit navigation when a different browser origin is required.

## Optional device seam

A future device capability can use an outbound authenticated channel, a signed
local helper and an explicitly enrolled browser extension. It needs separately
revocable execution grants, exact browser/profile/tab identity, local Stop/Take
over, bounded queues and honest unknown-effect recovery. Browser native messaging
is initiated by the extension; it is not a server-initiated connection to the Mac.
Shared UI-use owns task decisions and browser adapters; canonical computer-use
owns desktop fallback. See the roadmap; this is not implemented browser control.

## Multiple registered services

`ServiceRegistry` stores nonsecret registrations and the preferred destination
in a versioned defaults value. Each registration has a local immutable ID,
validated origin, optional display name, pause state and pinned durable host
identity. The legacy endpoint is imported once without moving its Keychain
account. An existing empty catalog stays empty; a corrupt catalog is preserved
for recovery rather than silently replaced. Default HTTP/HTTPS ports are treated
as aliases when adding, while an existing credential account spelling is retained.

One `ServiceConnection` per registration owns its `HostClient`, polling generation,
backoff, current availability and detail caches. Successful first observation pins
the host identity; replacement requires explicit reapproval. Pause/forget cancels
only that connection. Late callbacks from canceled generations cannot publish
state. An offline snapshot is not current activity; the menu names unavailable
services while continuing to show healthy services.

The controller aggregates attention/work into one Tempo surface. Notification
threads, row identities, dismissal records and reaction identities are scoped
by service/host. Menus group chats by service; cards and desktop notices name the
service when more than one is registered. The journal already scopes notifications,
followed chats and saved commands by endpoint and durable host identity.

`ServiceTarget` captures registration, endpoint, durable host and optional chat.
A composer draft keeps that capture across refreshes or default-service changes.
Forgetting/readding an origin does not silently retarget a draft. The default
only orders new destinations and handles generic Open Amplifier. Captured sends
still use the original client and host receipt rules. Registration changes block
only while that service has in-flight or waiting message delivery.

Visible detail reads rotate services and chats, with shared ceilings of five
work-detail and ten response-detail reads. Main snapshot polling/backoff remains
independent. This uses the existing companion-v1 API; there is no service proxy,
credential replication, merged host history, server change, or execution authority.


## Shared display dismissal

`SharedDismissals` persists bounded pending intents in `dismissals.json` next to
the reply journal, with owner-only permissions. A click hides only the host-issued
identity/fingerprint and sends the captured host a stable `presentation.dismiss`
command. Lost responses can retry that exact receipt after reconnect. A complete
fresh observation retires confirmed or obsolete intent; a new response/action
never inherits an older hide. Other devices learn the accepted receipt from the
same generalized observations. This does not mark a chat read, resolve attention,
or replay a chat command. Corrupt storage is preserved for recovery.

Avatar/placement/visibility/sound/grouping remain local. Existing followed-chat
exceptions remain local; host pins are the shared opt-in for agent-created chats.
## Shared host setup presentation

`HostSetupKit` supplies the same native setup flow to the optional full client
and the standalone `AmplifierHostSetup` application. The standalone application
opens the host's existing owner-browser entry; it installs no companion or
client updater. Unified composes this template with its exact sealed host
payload and owns final signing, installation, updates, rollback and publication.
The template alone is not an installer download. An existing completed host is
observed through its verified launcher and keeps its version and data.

The initial local/remote choice has no default Return action. The bundled
Unified setup owner discovers existing installations before the native window
offers a local action. A recognized script installation offers **Update
Amplifier**; that explicit action asks Unified to adopt it while retaining its
chat home. An existing consumer installation keeps its installed updater.
The client neither searches legacy paths nor treats a service registration as
authority to execute or replace it. Unified validates the discovered identity
again before making changes and owns work preservation, handover and rollback.

Explicit Repair from a complete app passes the saved local root to this same
bundled owner. Native code checks that discovery selects that consumer root and
round-trips the owner's opaque selection. It does not first run the old launcher
or evaluate certificate trust: those are not ownership of the local program files
that need repair. Unified validates the installation and preserves its home,
configuration, connection and stopped state. Native completion follows the
original operation without adding a trust request or a Start action. The
independently installed online helper retains its separate witness protocol.

After adoption starts, the window observes the original operation. When the
host reports that replacement has not begun, its waiting instruction can offer
**Continue update** for the same operation. The initial Update action activates
a newly prepared operation once; subsequent observation never activates it.
A lost reply or closed window does not authorize a second adoption. Pending
work, saved input and Stop remain under the host's existing controls. An
installed but stopped host is not started by discovery or observation. Only
confirmed readiness can enter the ordinary connection flow; an unknown or
unsupported installation stays unchanged with a useful explanation.
When Unified confirms the migrated installation is stopped and returns
`canStart`, **Start Amplifier** sends that same operation handle to the canonical
start action. The window clears the permission before sending; a lost response
offers observation, never another start based on the earlier result.
Reopened operations need their durable handle, not another discovery selection.
Failed operation replies retain that handle and message even when the helper
exits unsuccessfully. The original startup request is intent; readiness still
requires actual registered, healthy service evidence.
Closing during preparation or activation retires native callbacks without
signalling the helper. The standalone app then quits; reopening discovers the
durable operation, including a preparation that finished without a subsequent
activation. It does not promise that a closed app will dispatch that next step.

An explicitly selected [recovery download](host-recovery.md) reuses this window
and signing pipeline. Its new bundled command repairs only the recognized cache
additions before the old launcher observes the installation. It has no fresh
setup, service-start or certificate action, and leaves updates to the existing
host. Composer and application revisions remain separately recorded.
