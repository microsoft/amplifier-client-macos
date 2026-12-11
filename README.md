# Amplifier for Mac

Amplifier brings your host's workspace into Mac windows, with quick chat,
notifications and **Tempo**, an optional floating companion. Each connected
computer keeps its own sign-in. Open another window or use your default browser.

## Get started

[Download Amplifier Installer (.pkg)](https://github.com/microsoft/amplifier-unified/releases/download/v0.142.5/Amplifier-Installer.pkg).
This complete, Developer ID signed and Apple notarized package includes native
app `0.1.21` and its matching Installer helper. It installs **Amplifier.app** in
**Applications** and sets up, updates or repairs Amplifier on this Mac. An internet
connection is required; existing chats and settings stay in place.

1. Open the package, review its installation plan and follow the macOS approval
   prompts.
2. When setup finishes, choose **Open Amplifier** and sign in to the workspace.
   Open it again from **Applications** or keep it in your Dock. If setup preserves
   a stopped installation, **Open Amplifier** starts it; **Done** leaves it stopped.

To connect another computer, choose **File → Manage Computers…** or
**Settings → Computers**, then **Add…**. Enter its HTTPS address, choose
**Open Workspace** and sign in. Use **File → New Window** or **Switch Computer…**
to work with your saved computers. **Make Default** chooses where a new app
opening starts; managing a different computer does not change that default.

Tempo and its notification connection are optional. **Enable Tempo…** uses
separate browser approval; workspace sign-in does not require it. See
[connection and privacy](docs/connection-and-privacy.md) for connection controls.

The current app requires macOS 26 or 27. The package contains Apple silicon and
Intel builds; Intel remains a preview. See [release readiness](docs/release-readiness.md)
for the qualification scope. Development workflow artifacts are for testing, not
public installers.

## Stay close to your work

- See work and unread updates in the menu bar. Counts represent attention, not
  every active chat. Reading the latest response in a focused chat clears its
  shared unread state on the next poll.
- Reply from a native notification or open **New message…** to start or continue
  a chat. Saved or uncertain messages can be inspected and explicitly retried.
- Tempo starts hidden. Choose **Show Tempo** for movable artwork, compact activity
  bubbles and quick chat.
  Drag it or the notice stack to reposition it. Double-click the avatar to open
  Amplifier; click a notice to open that chat. Passive interaction preserves the
  current application's keyboard focus.
- Choose among six shapes, eight colors and Clear / Dark finishes. New installs
  use blue Relay with Clear glass. The status pill uses consistent semantic
  colors independently of the artwork.

Notifications default to pinned chats and chats used from this app. Existing
activity establishes a quiet baseline on first connection. You can include all
chats, show ongoing work, or opt into login startup in Settings.

Closing a workspace window keeps work running. **Quit Amplifier** asks before
stopping a local installation explicitly managed through this app.
Remote and separately owned hosts continue running. [Uninstall and connection controls](docs/connection-and-privacy.md#disconnect-and-uninstall)
explain what stays on your Mac and how to revoke host access.

## Updates and repair

Use the complete installer above to update the native app and its Installer helper
together. For local repair, choose **File → Repair This Mac…** or select the local
computer in **Settings → Computers → Repair Amplifier…**. Review the plan before
continuing. Repair preserves chats, settings and a stopped service; opening
Amplifier afterward is a separate choice.

**Check for Updates…** in the menu bar menu uses the signed native update feed;
automatic checks are optional. When a complete-package offer shows **Learn More…**,
choose it to open the installer download in your browser, then open the downloaded
package in Apple Installer. The
[assessment](docs/contract-assessment.md#paired-installer-update-discovery-candidate)
records source, feed publication and installed-offer evidence separately.
The direct installer above is always available.

The local Amplifier service keeps its own update channel and automatic-update
choices. See the [interaction guide](docs/ux-contract.md#connection-approval-and-updates)
for setup, repair and update behavior.

## Direction

Amplifier for Mac is growing around three experiences: a full workspace, quick
interaction, and the optional Tempo companion. Native integration belongs to the
Mac client; conversation execution remains with the connected host. Read the
[product vision](docs/VISION.md), [architecture](docs/architecture.md), and
[roadmap](docs/roadmap.md) for the distinction between current behavior and plans.
The [contract index](contracts/README.md) connects platform promises to the shared
desktop journeys, [compatibility record](docs/compatibility.md), and
[evidence/gap assessment](docs/contract-assessment.md).

## Build and contribute

Use Xcode 26.3 or newer with its macOS SDK:

```sh
git clone https://github.com/microsoft/amplifier-client-macos.git
cd amplifier-client-macos
# Reuse the exact web-client dist already built for the paired app.
export AMPLIFIER_SETTINGS_DIRECTORY=/path/to/prepared-client/dist
export AMPLIFIER_SETTINGS_SOURCE=<full-client-commit>
bash build-app.sh --development
open dist/development/Amplifier.app
```

This incremental debug build targets the current Mac, reuses SwiftPM's build
and pinned dependencies, and signs locally without an Apple account. It produces
only the app, with no automatic update feed, ZIP, DMG or notarization. Run the
affected tests separately, for example `swift test --filter WorkspaceRestart`.
The Settings renderer comes from the canonical web-client build, not a second
native build. For release builds, point `AMPLIFIER_SETTINGS_DIRECTORY` at
`amplifier_web/static` extracted from the already verified selected application
wheel; its `client-component.json` binds the selected source and asset hashes.
An explicit `AMPLIFIER_SETTINGS_SOURCE` is needed only for a local dist without
that receipt. Staging refuses a missing Settings entry or mismatched assets.
The same inputs apply to the online package. No npm or network fetch runs here.

Ordinary CI and signed packaging use `shared-settings.source.json` to select one
immutable published application wheel. They run
`python3 scripts/prepare-settings-input.py --output /path/to/settings`, then pass
that directory to the staging command. The helper verifies the wheel digest and
the canonical client receipt; it never installs the wheel or builds the client.
Pass `--wheel /path/to/already-acquired.whl` to reuse the exact local original.
Updating this build input is deliberate source selection, separate from the
running service's channel and preferences.

Use an isolated development account or disposable Mac: the app keeps the normal
bundle identity and can see that account's existing Amplifier preferences.

`bash build-app.sh` retains the universal distribution build and all core/native
checks. See [contributing](CONTRIBUTING.md) and
[release instructions](docs/releasing.md).

This is an experimental preview; see the [support policy](SUPPORT.md).
Do not post host credentials, private chats or personal addresses.
Security concerns follow the [Microsoft security reporting policy](SECURITY.md).

## License and artwork

Source is available under the [MIT license](LICENSE). Official Amplifier app and
menu-bar icons retain their [upstream attribution](Assets/README.md).
[Tempo artwork provenance](Sources/AmplifierApp/Resources/ARTWORK.md) is included.
Sparkle is a separately licensed dependency; its license ships in its framework.


<!-- ecosystem-map:start -->
## Where this fits

A native Mac companion that connects to Unified; optional full packaging reuses the separately owned Unified host installer.

Roles: Experience. Supports: Conversation.

![Ecosystem roles and component relationships](docs/ecosystem-map.svg)

[Open the map](docs/ecosystem-map.svg) · [Product overview](https://microsoft.github.io/amplifier-constellation/projects/amplifier-client-macos/) · [Map guide](https://github.com/microsoft/amplifier-constellation/blob/main/docs/ecosystem-maps.md)

<details>
<summary>The five shared building blocks</summary>

[![Experience, Conversation, Agent Instance, Connection and Tool](https://raw.githubusercontent.com/microsoft/amplifier-constellation/main/site/assets/art/building-blocks.png)](https://microsoft.github.io/amplifier-constellation/)

</details>

<!-- ecosystem-map:end -->

## Contributing

> [!NOTE]
> This project is not currently accepting external contributions, but we're actively working toward opening this up. We value community input and look forward to collaborating in the future. For now, feel free to fork and experiment!

Most contributions require you to agree to a
Contributor License Agreement (CLA) declaring that you have the right to, and actually do, grant us
the rights to use your contribution. For details, visit [Contributor License Agreements](https://cla.opensource.microsoft.com).

When you submit a pull request, a CLA bot will automatically determine whether you need to provide
a CLA and decorate the PR appropriately (e.g., status check, comment). Simply follow the instructions
provided by the bot. You will only need to do this once across all repos using our CLA.

This project has adopted the [Microsoft Open Source Code of Conduct](https://opensource.microsoft.com/codeofconduct/).
For more information see the [Code of Conduct FAQ](https://opensource.microsoft.com/codeofconduct/faq/) or
contact [opencode@microsoft.com](mailto:opencode@microsoft.com) with any additional questions or comments.

## Trademarks

This project may contain trademarks or logos for projects, products, or services. Authorized use of Microsoft
trademarks or logos is subject to and must follow
[Microsoft's Trademark & Brand Guidelines](https://www.microsoft.com/legal/intellectualproperty/trademarks/usage/general).
Use of Microsoft trademarks or logos in modified versions of this project must not cause confusion or imply Microsoft sponsorship.
Any use of third-party trademarks or logos are subject to those third-party's policies.
