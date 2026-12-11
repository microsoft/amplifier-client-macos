# Amplifier for Mac

Amplifier brings the complete host-served workspace into ordinary Mac windows,
with native menus, notifications, settings and the optional Tempo companion.
Connect to this Mac or another computer through one saved connection list.
Each computer keeps its own signed-in web session. Open another window when
needed, or open the workspace in the default browser.

The [Amplifier product vision](https://github.com/microsoft/amplifier/tree/main/docs/product/VISION.md)
and its common contracts own connection, lifecycle and delivery meaning. This
repository owns the Mac implementation and MP/MR platform promises. Local setup
and background work remain the installed host's responsibility; this app does
not embed another agent runtime or take remote service ownership.

Tempo starts hidden for new users. Existing appearance, connection, identity,
notification and visibility choices are preserved. Closing a workspace leaves
work running. The integrated local-app lifecycle follows the common contract;
its exact implementation and qualification status is recorded in the
[assessment](contract-assessment.md), never implied by a source proposal.

Use public AppKit and WebKit APIs, ordinary OS approvals and the host's supported
interfaces. No copied browser cookies, private web views or generic privileged script
bridge. Shared Settings uses a closed local interface to existing native owners;
credential entry and consequential confirmations stay native. Keep an explicit browser path for capabilities the embedded view cannot
provide. Build for the latest two generally available macOS major releases;
record the concrete tested OS and architecture matrix with each release.
