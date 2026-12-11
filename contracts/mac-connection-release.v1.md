# Mac connection and distribution — v1 (RATIFIED 2026-10-20)

Clause prefix: **MR**. Parent: [Mac vision](../docs/VISION.md).
Governs native connection storage, recovery controls and independently released
Mac packages; shared authority and receipt rules remain owned by Unified.

## Who builds against this

Mac transport, persistence and release maintainers; host integration reviewers.
Use the [compatibility record](../docs/compatibility.md) for the exact reviewed
pairing, observation, command and chat-link specifications.

## What it is

```text
Saved HTTPS connection -> workspace sign-in -> isolated WebKit session
Optional Tempo -> browser approval + comparison code -> restricted credential
  -> macOS Keychain -> native attachment -> bounded observation / explicit send
Local reply intent -> durable journal -> host receipt / saved uncertain intent
Signed candidate -> notarization / Gatekeeper / upgrade qualification -> release
```

## The promises

1. **MR1 — Protect the approved connection.** Workspace connections use normal
   host sign-in in their isolated WebKit profile; saving one grants no native
   companion or service authority. Optional Tempo uses Unified's browser approval
   seam and macOS Keychain. Failed/cancelled approval preserves the saved connection;
   the disclosed manual-token fallback retains its broader authority.
   Register services independently; adding one preserves the others. Scope
   credentials, health, retries and observations to the exact service. Migrate
   the existing single registration without copying credentials.
   Broken: a credential enters a URL, log or preferences file, or a failed setup
   replaces a saved host.
   Affected: people connecting to one or several hosts.

2. **MR2 — Save intent before delivery.** Implement CS1/4 and DC6 with the private
   journal before sending. A fresh explicit startup reply may wait up to 30 seconds
   for its exact endpoint and durable host; old uncertain replies require Retry.
   Closing Tempo or confirming app termination preserves native unsent text and
   its captured destination separately from delivery intent. Only an explicit
   reopen shows that draft; only Send creates a pending message. A failed save
   keeps the current editor/app open instead of losing the draft.
   Broken: restart loses a reply or a callback silently sends it twice.
   Affected: people replying through notifications and unreliable networks.

3. **MR3 — Connection controls preserve work.** Disconnect persists a pause;
   Resume uses the saved credential. Confirmed Forget removes that local credential
   while retaining messages/preferences and explaining separate host revocation.
   These actions apply only to the named service. An unavailable service cannot
   block healthy services or make their activity disappear. A default selection
   cannot retarget a captured draft, notification reply or saved command.
   Selecting a computer to manage does not change the default; Make Default is
   an explicit separate choice. Adding or editing a connection preserves an
   existing default; the first connection supplies one when none exists.
   Broken: Forget deletes a draft or connection changes retarget an in-flight send.
   Affected: people managing connected devices.

4. **MR4 — Updates are verifiable and local.** Use signed Sparkle archives and
   HTTPS feeds, notarized app distribution and standard installation UI. Preserve
   app identity, credentials, preferences and saved intent across qualified upgrades.
   A standard Finder-installed app can open without administrator-owned program
   files. Eligibility for privileged all-accounts removal is separate from startup.
   The full download may install its included standalone Unified host after the
   person chooses setup on this Mac. Reuse Unified's verified installation,
   service and update owners; an existing host is never replaced as a side effect
   of a client update. Ordinary host installation and updates use complete
   payloads without PyPI access. A client-only download still installs no host.
   A fresh host can use an available local port without stopping another app or
   asking the person to enter an address. Existing hosts keep their saved address;
   an uncertain setup outcome never authorizes choosing another port and retrying.
   A complete download stays complete across client updates; the independently
   installed host retains its own update authority.
   A standard online package may obtain that complete payload through Unified's
   public channel owner. Recommended is the new-install default; repair preserves
   the saved channel and update preferences unless explicitly changed. Same-account
   Repair preserves the existing connection and stopped-service choice. With an
   included host payload, its setup owner validates the selected installation and
   admits repair; a working old launcher or browser trust is not a prerequisite.
   Connection readiness still requires normal macOS SSL evaluation. The separate
   installed online helper retains its existing connection-witness protocol.
   Repair neither widens trust nor requires a new browser-wide rule. Installer
   may establish machine-wide SSL trust only for the exact validated, constrained
   installation CA under administrator approval. User data, private keys and
   service ownership remain with the confirmed intended account.
   Broken: an unverified update installs, a client update replaces an existing
   host, or a full download requires a package-manager command for first chat.
   Affected: recipients and host operators.

5. **MR5 — Lifecycle stays user controlled.** Native-app login startup is opt-in
   through SMAppService and reflects actual OS state. The installed service's
   sign-in default is on only for a new local installation; existing choices stay.
   Hiding Tempo or closing a workspace leaves work running. Quit stops only a
   local installation explicitly managed through this app, using its installed
   lifecycle owner and an informed confirmation if work may still be active.
   Remote-only connections own no local service. Existing saved local addresses
   do not silently acquire service ownership. Unknown effects are observed, not
   automatically replayed. If observation or stopping fails, explicit **Quit
   Anyway** closes only the app after saving its draft; it neither confirms the
   service stopped nor sends another service command. Keeping the app open remains
   the default. Updates respect the person's check/install choices.
   Broken: opening settings enables login startup or Quit starts a keep-alive loop.
   Affected: people controlling what runs on their Mac.

6. **MR6 — Release claims match evidence.** Follow CD3/5/6 with exact source,
   artifact and peer records. Separate native, synthetic and installed checks;
   retain unsupported cases and compatibility gaps in public release notes.
   Broken: a universal build is called physical Intel acceptance or a version
   label is treated as a tested host floor. Affected: recipients and maintainers.

## Not in v1

Client-owned host upgrades, automatic device execution grants, cross-host credentials,
Windows credential/update mechanisms, or comprehensive platform acceptance.
An unknown recovery outcome is not permission to replay work.

## How the kit checks it

Use core journal/transport checks, native login controls, publisher tests and
DJ3/5/6 on a Mac with isolated host state. Qualify the exact signed candidate,
Gatekeeper and a real signed upgrade, then verify anonymous downloads/feed.
The [assessment](../docs/contract-assessment.md) records evidence and remaining work.

## Open questions

Which oldest released host supports the full restricted-client path under test?
What additional recovery cases must be demonstrated before expanding preview claims?

## Changelog

| Date | Change | Basis |
| --- | --- | --- |
| 2026-10-20 | Name MR1–6 without changing transport, authority or release gates. | Product-owner approval to align existing connection/distribution requirements with shared contracts and evidence. |

2026-11-10: MR1/MR3 extended for user-requested simultaneous registrations,
per-service controls and safe migration of the existing credential account.
This is client-owned behavior using unchanged shared CS1/4/5 and DC6 semantics.

2026-11-28: MR4 permits the requested full package using the same standalone
Unified host installer. The native app owns setup presentation; Unified retains
lifecycle and update authority. Native distribution, certificate and offline
first-chat qualification remain required before release claims.

2026-12-01: MR4 permits the approved lightweight online package and machine-wide
local certificate trust. Shared delivery selection and lifecycle ownership stay
in Unified. Native Installer, trust and browser qualification remain required.

2026-12-02: MR1 and MR5 adopt browser-only registration and explicit managed-local
lifecycle under the common Amplifier product contracts. Existing credentials,
remote authority and sign-in preferences remain intact.

2026-12-10: MR4 separates embedded local Repair admission from connection
readiness. The included canonical setup owner validates the selected root and
preserves its data, connection and stopped state; native code no longer requires
the old program or browser trust to work before offering that repair.

2026-12-11: MR4 makes ordinary Finder installation independent of privileged
all-accounts removal eligibility. Startup still participates in executable-use
coordination; it does not acquire removal authority.
