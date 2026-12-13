# Working on Amplifier for Mac

This codebase is yours: what it's for and how it's built are your call, and you'll keep building on it.

Read docs/VISION.md, contracts/README.md, docs/compatibility.md and
docs/contract-assessment.md before changing product behavior. Use
docs/architecture.md and docs/ux-contract.md for implementation detail. Amplifier
is the app; Desktop Companion (formerly Tempo) is its optional floating companion.
Keep implemented behavior and future workspace/device capabilities clearly separated.

Proactively strip down over-engineered state, whole-snapshot hashing/serialization,
redundant round-trips, and duplicated lists/paths as you touch nearby code.
Guest-editing agents should actively leave touched paths simpler, faster, and
cleaner rather than bolting workarounds onto legacy complexity.

Run meaningful core/native checks for behavioral changes and release-tool tests
for packaging/publication changes. Native acceptance requires macOS; fixtures do
not establish focus, notifications, signing or update behavior. Use isolated,
synthetic host state for integration tests. Never restart or modify a user's
shared host to test this client.

This is public source. Do not include personal paths, machine names, account
identifiers, private chat content, screenshots, credentials or diagnostic dumps.
Use reserved example domains and synthetic fixtures. Preserve required license,
security, support and artwork attribution. Commit identity may use GitHub's
noreply address. Keep build outputs and signing materials outside Git.

Use pull requests and the canonical repository ruleset. Never bypass checks by
weakening protection or force-pushing main. Release only through the signed
workflow and its qualification gate. Clean owned temporary test resources after
preserving useful nonsecret evidence; do not touch another task's resources.

Keep MP/MR clause IDs stable and link work to the applicable promise and observable
failure. Shared DC/CX/CS rules stay in Unified; do not copy them into a platform
contract. Record reviewed revisions, affected consumers, compatibility and evidence
for shared changes. A new Windows client needs its own OS implementation and
qualification; Mac results do not establish Windows parity. Keep DRAFT proposals,
RATIFIED direction, implementation observations and actual release/adoption distinct.

## Ecosystem maps

Keep this repository's README and product-page maps aligned with the
[Constellation map guide](https://github.com/microsoft/amplifier-constellation/blob/main/docs/ecosystem-maps.md)
and its canonical registry; start with this repository's
`docs/ecosystem-map.json`. When creating, renaming, splitting, retiring, or
changing a role, interface, parent, or dependency, inspect incoming and outgoing
relationships and update every affected parent/consumer map and link, including
the centralized product pages. Regenerate from source data and synchronize local
records/images rather than hand-editing generated images. Describe actual
boundaries and optional choices; a role highlight is not a compatibility claim.
Documentation work does not authorize deployment or resume paused product work.
