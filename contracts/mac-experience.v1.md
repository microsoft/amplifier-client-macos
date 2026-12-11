# Mac experience — v1 (RATIFIED 2026-10-20)

Clause prefix: **MP**. Parent: [Mac vision](../docs/VISION.md).
Names the existing approved Mac presentation promises; implementation evidence
and unverified cases live in the [assessment](../docs/contract-assessment.md).

## Who builds against this

Mac UI maintainers and native acceptance reviewers. Shared desktop meaning belongs
to DC/CX/CS at the [reviewed Unified revision](../docs/compatibility.md), including
attention, focus, exact-chat navigation, authority and reply recovery.

## What it is

Amplifier is the application; Tempo is its optional floating companion.
The [interaction guide](../docs/ux-contract.md) specifies the platform details
under these promises. It is not a second shared desktop contract.

```text
Amplifier.app
  Workspace -> native windows serving the connected host’s web experience
  Quick interaction -> menu bar / notification reply / composer
  Tempo -> avatar / status pill / collapsed or expanded notices
  Settings -> six shared groups / scoped native preferences / host page links
```

## The promises

1. **MP1 — Native interaction stays native.** Apply DC3 and CX6/8 using ordinary
   window levels, native editing/keyboard behavior and nonactivating companion
   panels. System materials adapt to the OS and accessibility settings.
   Broken: settings floats above unrelated apps or dragging steals typing.
   Affected: people using the Mac alongside their other work.

2. **MP2 — Appearance is a direct choice.** Expose six shapes, eight swatches and
   Clear/Dark finishes; one choice updates all previews immediately and persists.
   The six are Relay, Accord, d20, Crest, Meter and Clippy; retired Arc/Chord
   choices migrate to d20/Accord without changing other preferences.
   Default to blue Relay/Clear with a visible, accessible selection.
   Broken: changing color needs a second menu or changes only one preview.
   Affected: people personalizing the companion.

3. **MP3 — Attention has quiet surfaces.** Apply DC1/2 through a numberless menu
   badge, exact attention counts inside the app, and semantic status independent
   of avatar palette. The host feed, not delivery history, determines updates.
   State-specific light and motion remain consistent across finishes/palettes.
   Completion/error reactions play once per observed event, then ongoing work
   resumes its animation without clearing unread/error indicators. Offline and
   Reduce Motion remain still; animation never marks an update read.
   Notice symbols retain the sidebar's work/unread/question/error meanings.
   Combine current attention and work across registered services, with distinct
   service labels and explicit unavailable-service status. Never count stale
   observations as current or equate a partial outage with no remaining work.
   A shared exact-state dismissal does not acknowledge host attention. Dismissed work stays
   hidden until its known execution state changes, not on each progress refresh.
   Broken: working alone increments attention or a palette disguises an error.
   Affected: people deciding what needs review.

4. **MP4 — Notices remain compact and usable.** Support collapsed reveals and
   explicit expansion/collapse; drag from notices and capture wheel input across
   transparent list gaps without visible scrollbars. Keep screen margins and
   close avatar spacing. Updates preserve the reader's row and scroll offset.
   Dragging the expanded header resizes the list: full extent follows content
   up to the screen boundary; dragging shorter remembers a height cap. Both
   modes shrink to fit fewer items. The bottom stays just above the avatar;
   reaching the top margin reduces the viewport instead of flipping the list
   below or over the avatar. Screen clipping does not erase the remembered cap.
   By default, sort attention across services: input/errors, unread updates,
   then work alone. Optional grouping applies that order within each service,
   with separately optional service headings/separators. Headings are not notices.
   Show public action detail on one truncated
   line, with model waits labeled “Thinking…”. Response snippets are plain text;
   detail uses the available width independently of the title. Prefer public
   action metadata over generic tool names; never dump raw inputs or outputs.
   Broken: an update resets scrolling,
   scrolling gaps moves the app behind Tempo,
   or an opaque rectangle fills the notice list. Affected: companion users.

5. **MP5 — Workspaces keep their computer and session.** Open the host-served
   workspace in ordinary Amplifier windows. Each saved connection has its own persistent web session; explicit approval of
   a different identified host rotates that session; its windows share that session but
   keep their own navigation. Switching computers in a window preserves each
   computer's page, draft and navigation for the return visit.
   Explicit New Window creates another window. Closing one leaves work running.
   A changed or removed connection retires its old pages instead of retargeting
   them. Native notifications and native chat links open the exact saved computer
   and chat in its frontmost existing work window, without reloading that page;
   create a window only when none currently displays that connection/profile.
   A minimized matching window is restored. Settings opens in that same workspace
   document and preserves its navigation guards and unfinished editors. The six
   shared groups compose native and connected-host preferences in one content
   surface, with scope shown where it matters. The same shared presentation stays
   usable for local preferences without a reachable host; no host action follows
   merely from displaying a group. Reset remains a
   separate document, and explicit New Window creates an independent window.
   Open in Browser uses the person's default browser without copying cookies.
   The shared web header fills the window title area while standard native
   buttons and menus remain usable. Unsupported pages retain the ordinary native
   titlebar. The only web-to-native presentation messages describe bounded title
   layout, report the actual mounted Settings group or open the existing computer
   menu, bound to the current document. Settings presentation carries no action,
   credential, editor value or preference mutation.
   Uploads, downloads, dialogs and editing use public native APIs. No web content
   receives a shell bridge or companion credentials; normal host sign-in and TLS
   verification apply. Browser-only capabilities retain an explicit browser path.
   Broken: two computers share login cookies or changing the default loses a draft.
   Affected: people using one or several computers from Amplifier.

## App lifecycle

The [common product contracts](https://github.com/microsoft/amplifier/tree/main/docs/product/contracts)
own Close, Quit, managed-local service and remote-only meaning. This revision
adopts that approved direction; source and released lifecycle integration remain separate from the
assessment's actual acceptance. Tempo starts hidden only
for new users; existing visibility and other settings stay unchanged.

## Not in v1

Private WebKit APIs, copying browser sessions, or arbitrary web-to-shell calls.
Mac material choices and badge geometry do not prescribe another platform's UI.

## How the kit checks it

Map MP1–5 to [DJ1–DJ7](../docs/compatibility.md#shared-contract-baseline).
Use native surface/editing checks and actual Mac interaction, including passive
focus, bright/dark backgrounds, keyboard/VoiceOver, reduced motion/transparency,
multiple displays and real warm/cold navigation. Record missing coverage.

## Open questions

Which physical accessibility/display combinations become the next qualified set?
What browser handoff coverage is needed before adding another supported browser?

## Changelog

| Date | Change | Basis |
| --- | --- | --- |
| 2026-11-05 | Extend MP3/4 with stable scrolling, resize/fit semantics, local dismissal and sidebar-style status/action detail. | Product-owner request; shared attention authority remains unchanged. |
| 2026-10-20 | Give existing Mac UX requirements MP1–5; delegate shared meanings to DC/CX/CS. | Product-owner approval of contract alignment; preserves the existing interaction guide and separates future Windows implementation. |

2026-11-10: MP3 extended for combined visibility across explicitly registered
services, service identification and truthful partial-unavailability reporting.
Host attention authority and the work/attention distinction are unchanged.

2026-11-13: MP4 extended at the product owner's request: notices have Visible,
Hidden and On hover presentation choices, independent of their collapsed/expanded
view and inclusion of ongoing work. Hover keeps the list usable while traversing
to its cards or dragging/resizing; leaving preserves the view/scroll position.
Explicit accessible Show/Hide and Escape remain available. Avatar activity, host
attention and desktop notification permission do not depend on this choice.

2026-12-02: MP5 adopts the approved native workspace direction; persistent
connection isolation, multiple windows, default-browser fallback and fresh-user
Tempo defaults. Source, native checks and signed delivery remain separate.

2026-12-10: MP5 adopts the approved same-window Settings direction. Native
preferences keep their original owners and a same-window offline entrance;
Reset remains separate. Paired source, native execution and delivery are distinct.

2026-12-11: MP5 replaces the separate native Settings accessory with the shared
presentation online and offline, as requested by the product owner. Existing
local/remote action, credential and lifecycle authority remains unchanged.
