# Connection and privacy

The native workspace connects to the HTTPS origin you save and signs in through
its normal host page. Each registration has an isolated persistent WebKit profile.
No browser cookies or companion tokens are copied into it. External links use the
default browser, which keeps its own sign-in. Websites receive no native shell or
service-control bridge.

Optional Tempo browser approval shows
a comparison code, requires host sign-in and issues a restricted chat credential.
The credential stays in macOS Keychain. The host stores a credential digest and
lets its owner revoke access at `/devices`. Request names are labels, not proof
of identity; compare the code and host before approving.

Restricted chat access includes reading chat activity/messages, creating managed
chats and sending messages across the host. It is not a per-chat access list.
It excludes host settings, approvals, arbitrary actions and device administration.
The optional manual-token fallback grants full host authority instead. Neither
connection method automatically grants browser or desktop control on this Mac.

Normal system certificate validation is enabled. HTTP is allowed only at loopback
for development. The app does not copy browser cookies, read CLI credentials,
collect analytics or send a Sparkle system profile. It checks the configured
host and, when enabled, the public update service. macOS handles notification
permission; notification content can be retained by macOS.

The private journal stores reply text, destination, command identities and local
notification deduplication. Response previews stay in app memory, although desktop
notifications can retain their own copies. A corrupt journal blocks sending to
avoid losing recovery identities. Saved or uncertain replies require explicit Retry.

## Disconnect and uninstall

Disconnect pauses the saved connection across restarts; Resume reconnects.
Forget removes the local host credential after confirmation and keeps saved
messages/preferences. Host revocation is separate: choose Manage connected devices.

To uninstall, disable Open Amplifier at login, revoke host access if desired,
Forget the local credential, quit Amplifier and remove Amplifier.app. Preferences
and saved messages remain in `~/Library/Application Support/Amplifier for Mac` and
the `com.microsoft.amplifier.macos` defaults domain. The application does not
remove host or CLI data. Full local-data removal is not currently an in-app action.


## Multiple services (development successor)

Each registered service has a separate origin-bound Keychain credential. Settings
stores only the address, optional local name, pause state, registration ID and
observed durable host identity. Browser-only registrations also record their profile
generation; explicit local management adds the installed root/home/origin binding. The existing single connection migrates once
without moving its credential. Workspace sign-in requires no separate companion pairing. Enabling Tempo uses its
own browser approval (or explicit manual token); no credential is copied from a
registered service. Use HTTPS except for supported loopback HTTP addresses.

Service identity is part of every chat/reply destination. Current activity is
combined locally, with source labels; no history, credentials or messages are
replicated between services. An unavailable service is named in the menu while
healthy ones continue. Forget removes only the selected registration/credential;
saved uncertain messages remain tied to their original endpoint and host.
This client-only behavior does not grant browser or desktop execution.


## This Mac and Quit

Use This Mac explicitly lets Amplifier manage that installed local service.
The app calls the existing installed launcher to check, start or stop it; it never
reads its control credential or manages launchd itself. Closing a workspace leaves
work running. Quit warns before stopping a running managed service and waits for
its confirmed result. Other computers and separately owned local services keep
running. Merely saving a loopback address grants no service management.
