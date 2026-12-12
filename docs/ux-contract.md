# Amplifier for Mac interaction guide

Platform implementation detail under [MP](../contracts/mac-experience.v1.md) and
[MR](../contracts/mac-connection-release.v1.md), preserving the approved interaction
requirements previously collected here. Shared rules are owned by the
[reviewed Unified contracts](compatibility.md), including CX8: minimize interaction
cost without overwhelming the interface. This guide explains the Mac treatment;
it does not define Windows controls or a second host protocol.

| Detail below | Governing clauses |
| --- | --- |
| Direct choices, native materials, settings | MP1/2; CX6/8 |
| Attention and work | MP3; DC1/2/3/5 |
| Floating notice layout and acceptance | MP1/4; DC3, DJ4/7 |
| Opening Amplifier | MP5; DC4 |
| Login startup | MR5; DC5 |
| Connection approval and updates | MR1/4/6; shared native pairing |
| Recovery and connection controls | MR2/3; DC6, CS1/4 |

The [assessment](contract-assessment.md) records checks and gaps. A detailed
requirement or acceptance checklist here is not a statement that it has passed.

Tempo is the optional desktop companion. Application settings, connections,
notifications and updates belong to Amplifier. Hiding Tempo preserves those
services. Closing a workspace leaves work running. Quit stops an explicitly
managed local service after confirmation; remote and separately owned services
remain running. An old saved local address does not silently gain management.
After the person confirms **Quit and Stop**, show **Shutting down…** immediately
in a native app-modal progress window. Keep other windows visibly dimmed and
unavailable to pointer, keyboard and accessibility interaction while preserving
their pages and unsent drafts. Do not offer another Stop or imply that closing
progress can cancel an admitted stop. If shutdown cannot be confirmed, remove
the busy presentation before showing the failure. Offer **Keep Amplifier Open**
by default and explicit **Quit Anyway**, explaining that work on this Mac may
still be running. Quit Anyway saves the latest draft and closes only the app;
it does not retry observation or Stop. A draft-save failure keeps the app open.
A notification reply received during quitting stays saved for explicit Retry.

## Direct choices

- Expose the eight color swatches and the Clear / Dark avatar finishes. Each selection takes one action from Appearance, applies immediately to every preview and the avatar, and retains a visible and accessible selected state. Clear is the default; the interface itself follows macOS appearance.
- Keep six shapes in a three-by-two grid: Relay, Accord, d20, Crest, Meter, Clippy. New installations use blue Relay.
- Apply reversible preferences immediately. Connection fields remain drafts until Connect; credentials and external effects do not gain automatic submission merely to save a click.
- Use disclosure for large chat lists and uncommon diagnostics. Count complete journeys, including opening menus and saving; compare clarity and keyboard use as well as pointer actions.

## Native materials and controls

Use standard platform components in their intended context, built with the current SDK. A native glass API is not a reason to apply glass to every control. Let the OS own focus, pressed/disabled states, dimensions, adaptive appearance and accessibility. Prefer system layout metrics and constraints over fixed frames. Apple's [adoption guide](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass) is the implementation baseline.

Liquid Glass is the elevated control/navigation layer. Settings content, grouped rows and avatar previews use standard content surfaces. Do not put a separate glass background behind every field, group or gallery item, and do not stack glass controls inside another glass surface. Within a shared glass container use the native contained-control treatment or a thin selection overlay. This follows [Materials](https://developer.apple.com/design/human-interface-guidelines/materials) and [Meet Liquid Glass](https://developer.apple.com/videos/play/wwdc2025/219/).

Choose regular adaptive glass for Tempo's text-heavy floating UI over arbitrary desktops. Apple's clear material is intended for media backgrounds with controlled legibility; it is unrelated to our Clear / Dark avatar artwork. Label that preference **Avatar finish** and default to Clear. Do not let it override the application's system appearance or material settings.

Use color selectively for status, selection and important actions. Keep the artwork and swatches colorful, but avoid large accent-filled backgrounds competing across the gallery, finish control and navigation. Selection must also have a non-color cue. See [Color](https://developer.apple.com/design/human-interface-guidelines/color) and [Toggles](https://developer.apple.com/design/human-interface-guidelines/toggles).

## Settings structure

Settings has six functional groups matching the shared client: General, AI &
tools, Computers & connections, Appearance & notifications, Updates & repair,
and Privacy & data. App-menu Settings, Command-Comma and menu-bar Settings enter
the current workspace document. Check for Updates requests its Updates & repair
group through the same navigation guard, retaining unfinished editors, and starts
the existing guarded check for this Mac's installed service and desktop app.

One shared navigation and content surface presents each group. Native app
preferences appear inline with related host preferences, using the same visual
components. There is no second “This Mac” form beside or below a web modal.
Scope appears next to controls where it changes their meaning. Computers that
run Amplifier and computers an agent can use retain distinct, clear descriptions.

Without a usable host, that same window uses the packaged shared Settings entry.
Local login, saved connections, Tempo and installed service actions remain usable;
host-only preferences say that their computer is unavailable. The preserved host
page and its drafts are restored when returning online. Group navigation alone
never starts, reconnects or repairs a service.

General includes local service controls and desktop login startup. Appearance &
notifications includes immediate Tempo preferences. Updates & repair retains one
local Check/Update action through the existing maintenance owner. The ordinary
host automatic-install preference stays primary; Sparkle's separate automatic
check preference is accurately labeled in desktop details. Privacy & data retains
Reset and the distinct native removal confirmations. Remote computers keep their
own service controls; native service actions never silently target this Mac from
a remote workspace. Credential entry and OS approvals remain ordinary native
sheets at the action that needs them.

Tempo preferences remain immediate choices: six avatar shapes, eight colors,
clear/dark finish, notice visibility, grouping and notification scope. Shared
controls preserve labels, keyboard operation and visible selection. Connection
editing does not connect until the person submits its native sheet.

For floating companion surfaces, retain a single coherent glass treatment for each functional group. The composer and capsule can share glass behind their contained controls. A notice panel should keep its readable list content distinct from its elevated controls. Collapsed-stack reveals must not create nested full glass effects. This is Tempo's application of the layering guidance, not an Apple-prescribed companion layout.

## Attention and work

The menu bar contains the Amplifier logo and an optional flat 10-point blue attention badge at the lower-right, never a number. Keep the logo a system-tinted template. Apple’s [menu-bar guidance](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar) recommends adaptive symbols/icons but does not prescribe badge geometry; the marker follows neighboring status badges without a success checkmark. Work alone does not add that badge. Your chats and its rows distinguish updates, working, and simultaneous work plus updates with status symbols and descriptions. The expanded-list header counts distinct chats in the list, including work-only chats when enabled. It excludes headings and dismissed cards. Animation supplements static meaning and stops for Reduce Motion, hidden or offline surfaces.

Unread state belongs to the host's canonical attention receipts, shared with the
sidebar. A response clears after its latest content is actually visible in a focused
chat; opening a link alone never acknowledges it. Tempo reconciles that feed on
its next poll (normally within five seconds). The local delivery ledger only avoids
repeating desktop notifications; it is not a separate unread list. A chat with both
an update and ongoing work gets one card showing its current sidebar status; after review, ongoing work may
remain without an attention badge.

Each expanded card has a direct dismiss control. Dismissal hides that card from
all connected clients of the same owning account/service, preserving the host's
unread state and canonical attention count.
An unchanged attention fingerprint stays hidden; a new fingerprint can return.
Working cards stay hidden for the same execution node/phase and return for a new
action or lifecycle state. Progress text alone does not resurrect a card, nor
does temporarily missing detail after a restart. Stop/disappearance retires the
matching host-owned dismissal. These records are shared across approved devices
of that account/service; independent services are not federated. Display preferences
remain local. Failed synchronization must be visible and cannot claim cross-device
completion.

Match sidebar symbol meanings with native icons: open progress ring for work,
dot for unread, question circle for a decision, pause circle for blocked work,
and exclamation circle for errors. Use available host facts; do not infer a
blocked state from arbitrary text. Model activity and unspecified model waits
read “Thinking…”. Other activity prefers the producer's useful public title or
summary, without repeating the tool name. Use only selected host-projected hints
when that title is generic: app action path, action/operation identifier, or a
file's leaf name. Never render raw arguments, inputPreview, commands, prompts,
results or model reasoning. Older hosts without hints keep a readable fallback.
When tools overlap, retain the latest available active tool and a compact count;
a model update cannot hide a still-active tool. Counts describe the bounded loaded
activity, not unobserved work. A working chat with an unread answer shows “Unread”
and its current action rather than the previous answer as ongoing activity.

Strip Markdown from response snippets, normalize controls/whitespace and bound
text. Titles and details each truncate independently on one line; detail uses
the width below the status/dismiss controls, with full bounded text in the tooltip
and the chat button's accessibility label. Detail requests rotate through working chats with at most five
work requests in flight; they stop when Tempo is hidden.

## Floating notice list

Refreshes preserve a visible row's position, including removal of earlier rows.
If no visible row survives, retain the distance from the top and clamp to the new
contents. Keep the list background transparent and capture wheel input in gaps.

Click the expanded header to collapse; drag it vertically to resize. Growing to
the content or screen limit enters fit-all mode, which follows later growth and
shrinkage within screen margins. Dragging shorter establishes a persistent maximum
height. The list always shrinks to its contents; that temporary shrink does not
erase the remembered maximum. Card dragging still moves Tempo. Accessible header
actions offer Show all updates, Make list taller and Make list shorter.

The list remains bottom-anchored eight points above the visible avatar artwork.
At the top screen margin, reduce the scroll viewport; never flip the list below
or over the avatar. Moving away from the edge restores the remembered height
without changing the cap or fit-all preference. If even the expanded header
cannot fit, temporarily hide the panel until space returns; retain its state.

Settings → Appearance & notifications → Tempo activity offers Group by service (off by default) and Show service
headings (on by default, enabled only when grouping). Ungrouped sorting applies
across all services; grouped sorting applies within each registration in saved
service order. Requests for input/errors precede unread updates, which precede
work-only cards. An unread chat that is also working stays in the unread tier.
Stable ties preserve host order. Optional headings include a separator and add
layout height but never attention counts or chat/dismiss targets. Cards retain
service names in either mode. Reordering or toggling headings preserves the
visible card and offset; a list already at the top remains at the top.

The resting pill uses semantic colors independent of avatar shape, palette and
finish: red for an unread session error, blue for other updates to review, teal
for work alone, gray for idle and amber for disconnection, in that priority order.
Status descriptions and animation retain meaning without color; Reduce Motion
removes animation.

Avatar, pill and notice panels must not become key/main windows. Hovering,
clicking controls, expanding/collapsing, scrolling and dragging leave the previous
application's keyboard focus intact. Chat navigation deliberately focuses Amplifier;
opening the composer or Settings deliberately enables keyboard input. Do not repair
focus afterward by reactivating a remembered app: avoid stealing it initially.

## Acceptance

Verify actual native controls on a Mac, not just static artwork. Choosing a color or glass finish from Appearance is one action (previously opening a menu plus choosing). Selecting a shape is one action. Check all swatches, both finishes and six avatars, persisted selection, keyboard focus, readable system appearance and selected-state feedback. Exercise active/inactive windows, bright and dark desktop backgrounds, system Liquid Glass preferences, accent colors, Reduce Transparency, Increase Contrast, Reduce Motion, keyboard navigation and VoiceOver. Native defaults help but do not prove that custom elements pass these checks. Validate no badge for work alone, an attention badge with no digits, and separate/combined chat status. Document any extra step whose clarity or authorization benefit warrants it.

## Opening Amplifier

Open Amplifier uses the existing saved native workspace. An explicitly managed
local installation starts through its installed lifecycle owner; a remote
connection has no local service authority. Open in Browser uses the ordinary
default browser. Native entry does not require a PWA or a browser-profile choice;
the obsolete app-shim scanner and profile override UI are removed. Saved browser
preferences remain inert, and existing browser installations are untouched.

The menu bar is deliberately short: actual local service state, Open, optional
quick message/Continue draft, applicable Start or Stop/Restart, Settings and Quit.
Computer switching and chat browsing stay in the workspace or Tempo. View →
Saved messages retains Review, exact-chat Open and explicit Retry for genuinely
unaccepted native messages; moving that entrance never accepts or resends them.
File keeps workspace navigation and Close. Help offers help, feedback, deliberate
connection details and Installer Repair even while the service is unavailable.

## Login startup

Notifications settings exposes **Open Amplifier at login** as a native switch. Use Apple's
`SMAppService.mainApp` registration on supported macOS versions. Startup is opt-in;
opening Settings or starting Tempo must not register it. Read actual system state
when Settings opens and when the app becomes active, so a change in macOS Settings
wins over any old UI state. Pending OS approval must be labeled and offer a direct
link to Login Items. Registration failures remain visible and never masquerade as
success. Turning this off unregisters future login launches without quitting Tempo.
Quit remains a real quit; this is not a keep-alive service or crash restart loop.

## Connection approval and updates

**Repair This Mac…** in Help uses the single explicitly managed
local installation; if more than one is present, open Computers to choose one.
The selected local computer's **Repair Amplifier…** control never chooses the
default or a remote computer instead. Repair opens the existing native plan,
with no generic preliminary Continue. It preserves paused connections and
stopped services. A complete download uses its included installer to check and
repair the selected local installation, even if its old program or browser
connection does not work. Trust is checked separately when opening the connection;
repair never imports it. Native-only downloads retain the installed online
helper's connection checks and signed-package guidance. Neither route elevates
or repeats an uncertain operation automatically. Web settings has no native Repair
bridge and must not imply otherwise.

The standard online package uses Apple Installer and one confirmation of the
actual **Install Amplifier**, **Update Amplifier** or **Repair Amplifier** action
returned by Unified. Show its selected version, installed version when known,
and actual release channel alongside the intended account and machine-wide
local-certificate scope. The actual action is the Return default; **Cancel** is
separate and Escape cancels. Held Return, Enter or Escape never carries a decision
into the next app-owned alert. There is no earlier generic Continue confirmation.

Recommended is the new-install default; omitting an override preserves the
installed channel and manual update preferences. The secondary **Change…** menu
offers Recommended, Preview and Experimental. Choosing the current channel keeps
the same confirmation open. Choosing a different one returns to progress while
the same bootstrap process resolves a new plan; the client does not infer its
action or version, start another preparation, or approve the new plan implicitly.
Only the new plan can offer its next confirmation. A nonconfirmable result has no
forward setup action.

If Unified explicitly offers an eligible update that first requires making the
existing Amplifier folder private, retain its explanation and label the forward
action **Make private and continue**. Only that action grants the offered folder
consent. Cancel and channel changes grant none; a new plan never inherits it.
Native setup does not discover or change folder permissions itself.

User data, private keys and sign-in startup belong to the confirmed account.
Native progress remains responsive throughout the one operation. Progress ends
its modal session before showing a plan and resumes after its decision, without
admitting another setup. Pre-effect cancellation returns the original result and
does not enter trust or installed-app handoff. A waiting or unconfirmed result
offers inspection, never an automatic repeated setup or trust operation.
After confirmed stopped installation, **Open Amplifier** explicitly starts it;
**Done** leaves it stopped. Opening shows native progress before service checks,
then opens the workspace when ready. Closing progress does not repeat or cancel
startup, and completion does not reopen a window the person closed.

The existing native check exercises synthetic plans through actual AppKit modal
windows, direct control actions, channel re-planning, cancellation, reentry guards
and responsive completion. It does not establish physical Return/Enter delivery,
foreground keyboard admission or a signed installed journey. Standalone setup
continues to use its embedded payload and separate host-operation protocol.

The primary connection action opens browser approval for the entered host and
shows the comparison code in Tempo. The user signs into that host and explicitly
approves restricted chat access. Store only the issued credential in Keychain;
never copy browser cookies, reveal host control tokens, or send credentials in
navigation URLs. Cancellation, denial, expiry and an unsupported older host keep
the existing saved connection. Retain manual access tokens behind disclosure for
older hosts and migration; those tokens still grant full host authority.

Use Sparkle's standard update UI and verified installer instead of a custom
replacement helper. Let users choose automatic checks and when to install/relaunch.
Update archives and feeds must be signed; the configured feed uses HTTPS and
contains no credentials. Preserve bundle identity, settings, Keychain and pending
messages. An unconfigured preview offers the authenticated downloads page and
never claims automatic updates are active. GitHub credentials must not be bundled
in the application or published feed.

If app restart preparation refuses, show the current reason and offer **Show
Window** for the affected editor or connection dialog. Unknown preparation is
reported as unknown, not as an assumed unfinished edit. While Sparkle's original
install continuation is retained, the existing app-menu update item is **Continue
Update…**. It prepares again and resumes that same installer without a service
request or another update check. **Later** keeps the app and work open. No polling,
old failure or window closure retries installation or discards a draft.

## Recovery and connection controls

**Reset…** in Settings → Privacy & data open that installation's signed-in Reset page. The page names
what it will clear and keeps chats by default; opening it changes nothing.
Use a separate workspace window so an unfinished draft or reading position is
not replaced. A paused or remote registration is not a local Reset target.
Native connection credentials, app preferences, login items and OS trust remain
outside this host operation and must not be implied cleared.

**Remove this account’s host…** is a separate local-only Privacy & data action.
It names what the host owner will remove and retain, defaults to Cancel, and
keeps data unless the person selects and separately confirms the listed local
records. It explicitly keeps Amplifier in Applications, native connections,
login startup and Mac certificate trust. Do not call this full uninstall.
After an uncertain result, an explicit reopen checks the same operation from
outside the removed runtime; background launch does not display recovery or
start another host. A deliberate reinstall is a new confirmed Setup operation,
never an inferred response to missing software or an old error.

**Remove Amplifier from This Mac…** is distinct from removing this account's
host. Normal Apple Installer approval and a separate impact confirmation name
the shared app and Installer and their removal for **all accounts**. Cancel is
the default. Other accounts' data, credentials, drafts, services and work stay;
active native/helper operations cause a refusal, never a forced quit. The
initiating app preserves its draft and exits without stopping its managed host.
Shared certificate trust stays explicitly.

An unchecked separate choice can clear this account's saved native connections,
credentials, preferences, login startup and named embedded-browser profiles.
It does not clear host history, workspaces, downloaded files, another browser,
remote grants or another account. Pending or unconfirmed native messages and
drafts prevent this optional cleanup; keep them and remove software instead.
Accepted terminal native reply records may be cleared under this explicit choice;
host chat history stays. Unknown access/setup
operations remain recorded. Cancellation, partial cleanup and unknown outcomes
must not be called complete removal. The signed removal package can inspect its
original result after the installed helper is gone; opening it never silently
repeats deletion or reinstalls the software.

At fresh setup completion, **Use this Mac’s browser and apps** starts checked.
Open or Done saves the person's current choice; only a later deliberate Open
can continue it through the canonical Computers owner. Done never starts the
service or requests access. An interrupted completion saves no new consent.
Reopened submitted requests are observed, never sent again. Repair or an
existing saved choice never becomes another permission prompt.

The resting status pill is one native regular Liquid Glass surface on macOS 26+,
with a restrained semantic tint; older systems use native material. Keep its full
click/drag target and nonactivating behavior. Do not layer another glass control
inside it or tie the status tint to the avatar palette.

A fresh explicit notification reply is saved before delivery and may wait up to
30 seconds for the exact saved endpoint and durable host identity to connect.
Timeout, pause, changed endpoint or changed host leaves it saved. Reconnection
and repeated notification callbacks never automatically resend old messages.
Review is read-only; Retry is explicit and retains the original command identity.

Disconnect pauses the saved connection across restarts. Resume uses its saved
credential. Forget requires confirmation naming the saved host, deletes only its
local Keychain credential, and preserves messages and preferences. Explain that
host revocation is separate. Refuse connection changes while a message is being
sent or awaiting startup delivery; never silently retarget a pending message.

The approved family and its state-specific light/motion behavior are specified in
[Avatar family and motion](avatar-animation.md). Completion/error reactions are
one-shot and do not restart on polling. Reduce Motion retains a still status pose.

## Several Amplifier services

Connection settings lists registrations and exposes Add, an optional name,
browser approval, and per-service Disconnect/Resume/Forget. Adding starts a draft;
refreshing connection status must not erase it. A registered address is read-only;
use Add for a different origin. Rename changes its local label without reapproval.
Selecting a saved service chooses which computer to manage; it does not change
the default. **Make Default** explicitly chooses the starting computer for generic
Open Amplifier and new composers. New Window retains the front window's computer;
existing drafts and pending replies retain their destination. Adding or editing
a connection preserves the existing default. The first connection supplies one
when none exists.

Computers & connections lists saved services with their own status. Tempo
notice details and desktop notifications include the service name. Duplicate custom names include the address. Attention/work totals describe
currently available services; a partial outage is explicitly labeled unavailable,
not silently reported as a complete zero. Paused services are labeled disconnected.

The full download's Add flow and standalone setup offer saved and nearby
computers by name, with a connection file when discovery is unavailable and
an advanced address entry in the companion. Nearby names are untrusted hints.
A saved selection checks its original HTTPS origin with its existing credential
and pinned authenticated host identity before opening it. It does not resume a
paused connection, change a registration/default, or retarget a pending reply.
An unknown selection requires a matching connection file, independent code
comparison, OS certificate confirmation and normal browser sign-in/pairing.
Seeing a computer nearby never grants trust or proves it is reachable.

Show computer selection before the file chooser. Hide the empty selector when
no usable saved or nearby computers are available. Selecting an unknown nearby
computer explains how to obtain its connection file; it must not immediately
open an unexplained file dialog. The fallback names the host’s **Connect another
computer** page and **Download the connection file** action, explains transfer
to this Mac and code comparison, and accepts `.amplifier-connection` files plus
older `.connection.json` files. File names are a chooser aid, never trust evidence;
the canonical validator and deliberate comparison still own admission.

Local setup first checks for an existing installation without changing it.
For a recognized script installation, offer **Update Amplifier** and explain
that chats and settings stay in place. That one action starts the host-owned
update; display the host's instruction when existing work must finish. Offer
**Continue update** only when the host confirms replacement has not started.
For a confirmed stopped migration, offer **Start Amplifier** as a deliberate
action. Discovery and progress checks never start it. An uncertain response
offers **Check progress**, which only observes the original operation. Closing
and reopening setup must not repeat it, clear Stop or resend chat input.
An existing consumer installation keeps its ordinary updater and, when the host
confirms repair is available, offers **Repair or update Amplifier** using the
included version. Keep opening or connecting to a ready installation as the
primary action; a stopped or damaged installation offers repair directly. This
explicit action uses the same update, progress and Start controls, preserving
chats, settings and the connection. It never silently starts from discovery or
repeats an uncertain repair. Unsupported or ambiguous installations stay unchanged
with an explanation and the remote
connection choice; registration alone never implies readiness.

The composer offers a new-chat destination and chats for each connected service.
The chosen destination stays attached to unfinished input even when that service
goes offline. An unavailable destination keeps the draft editable and sends nothing;
the user can reconnect or explicitly choose another destination. New-chat follow-ups
remain on the original service. Registration and credential changes never migrate
chats or copy credentials to another service.

Closing the Tempo composer saves its unsent text and captured destination in
the existing private journal, then hides the editor. Confirmed app termination
also saves the latest native draft. Startup and visibility preferences never
show or send it: **Continue draft** explicitly reopens it, including when its
computer is offline. Clearing the editor clears the saved draft on close or
quit. A save failure keeps the editor/app open with the text available.
Explicit Send replaces the unsent draft with its pending message in one journal
write before delivery; an uncertain sent message stays in Saved messages and
does not reappear as fresh unsent input. This native Tempo state does not include
web-page drafts, navigation, windows or automatic update restoration.

Per-service pause/forget and offline state do not stop other services' polling or
retarget their messages. Forget removes that registration and credential locally;
server-side revocation is separate. Old uncertain replies stay in Saved messages
with their original destination and command identities.

### Notice viewport edges

Clipped notice content fades to transparency over a short edge region, revealing
the desktop underneath rather than painting a colored overlay. Fade only at an
edge with more content beyond it; a complete first/last card and a list that fits
remain fully visible. The fixed header stays crisp. The fade follows scrolling
and resizing without an independent animation, and the transparent clip view
continues to catch wheel events across gaps and faded edges.

### Notice visibility

Settings → Appearance & notifications → Tempo activity exposes a native three-way Show notices control: Visible
(default), Hidden, and On hover. Inclusion of ongoing work and service grouping
remain separate choices. Visible shows available notices, including unread-only
activity; Hidden keeps the list tucked away. Neither stops the avatar's status
indication or changes host attention or desktop notification permission.

On hover reveals the saved collapsed/expanded view when the pointer enters Tempo.
The list remains open over its cards/header, and a 650 ms leave grace permits
crossing the gap. An active mouse drag holds it open through resizing or moving.
Leaving hides the panel without discarding expansion, height, grouping or scroll.
The expansion choice also persists across restarts and an empty feed. No focus
change or host acknowledgement occurs. Pointer geometry sampling runs only while
hover mode has a visible, connected avatar; hidden/visible modes need no sampler.

The explicit avatar Show/Hide action switches Visible/Hidden. In On hover it
reveals or dismisses the current visit without changing the saved mode. An
explicit non-pointer reveal remains reachable until dismissed or a hover visit
ends. Escape hides the current hover visit until exit/reentry; in Visible it
chooses Hidden. The header's Collapse/Expand controls only the view shape.

Avatar context-menu notification choices are immediate, mutually exclusive and
checked against the same preference as Settings: Always visible, On hover, Hidden.
They are directly in the context menu for frequent use, without a submenu.
Changing this preference preserves expansion and the saved height cap, never marks
attention read, and does not hide the avatar or alter OS notification permission.


## Workspace header

Use one host-themed header, with the standard Mac window buttons and the shared
client's compact computer picker. That picker opens the existing native saved
computer menu; it does not expose the registry to the page. New Window, Open in
Browser, Switch Computer, navigation and zoom remain in ordinary menus. Older
clients, sign-in and unavailable pages keep the normal native titlebar and menus.
Full screen and enlarged/narrow layouts retain their normal accessible controls.
Switching a computer keeps each page's draft, navigation and zoom.
Opening a notification or native chat link brings forward the frontmost work
window already showing that computer and opens the chat there, without reloading
its document. Restore a minimized match. Open a new window only when no work
window currently shows that saved connection/profile; a computer cached behind
another computer and separate Reset windows are not matches. Explicit
New Window remains a separate choice. Existing shared-client draft and unsaved
editor handling owns the navigation.
