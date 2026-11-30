# Repair an existing Amplifier installation

The recovery download uses the existing standalone native setup presentation and
signing owner. It is a repair tool for an existing installation, not a fresh
installer or a host update. This preserves the separation of client presentation
and host lifecycle in MR4/MR6 and the [architecture](architecture.md#shared-host-setup-presentation).

Opening the window does not change anything. **Repair Amplifier** runs the public
`amplifier_web.consumer_recovery --installation ROOT` command from the download's
verified new payload, with explicit `-B -I`. Unified owns the narrow allowed-file
check, backup, removal and strict inventory validation. The native adapter then
asks the old installed launcher for status. It does not start a service, update
the app, add trust or change permissions. A completed repair and an unavailable
old host are reported separately. The person continues the ordinary update from
their existing Amplifier.

The signed app selects this mode with `AmplifierRecoveryOnly` in its Info.plist.
The existing setup mode and companion remain independent. Recovery mode hides
fresh setup, remote connection and certificate controls; a missing installation
is an error without extracting or launching a helper.

## Build ownership

Use `host-setup-candidate.yml` in this repository with `mode=recovery`, the exact
successful signed-host `host_run`, its `target`, and the exact Unified
`producer_source` containing `scripts/package_consumer_desktop.py`. The producer
revision is independent of the application revision in the original signed host
receipt. The selected payload must contain the public recovery module. The
workflow emits `amplifier-unified-recovery-VERSION-TARGET.zip`, `.dmg`,
`HOST-SETUP-CANDIDATE.json` and the existing notary receipts. It preserves the
original embedded host archive and manifest bytes.

Publication belongs to the Unified release owner and requires separate original
asset hashes/receipt. Recovery assets are not substituted for runtime update
assets or enrolled in a new update channel. Source checks and notarization alone
do not establish that an existing installation was repaired: qualify the actual
native action on a synthetic old installation with the recognized generated
caches, then verify strict inventory and old-launcher observation.
