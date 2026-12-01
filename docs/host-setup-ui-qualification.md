# Qualifying the Mac installer window

`host-setup-ui.yml` checks the exact signed standalone Setup in two separate
disposable macOS jobs: a clean account and an actual old-script installation.
It does not build or publish another candidate. Dispatch only after inspecting
the selected producer's original outcome and arranging the dedicated test
connection. Repeated uncertain installation operations are not automatic retries.

Supply the successful `host-setup-candidate.yml` run (or its `full-candidate.yml`
entry with `package_kind=host-setup`) and attempt, target, exact
Unified qualification source, and the published legacy version and source.
The representative baseline is `0.136.3`; its immutable source must match that
release's tag. The fixture checks the producer, receipt, archive hashes, embedded
host, code signature and notarization before opening the application.

Use a temporary Actions secret named
`CONSUMER_QUALIFICATION_OPENAI_API_KEY`, plus the nonsecret model and HTTPS API
endpoint inputs. The coordinating owner installs the secret through encrypted
GitHub secret input and removes it after the selected jobs are terminal. A
missing key or synthetic inference fails the check. The fixture writes private
connection input under a private, unique `Library/Caches/AmplifierSetupUI`
folder in the runner account; it never uploads raw
configuration, tokens, operation logs or helper exceptions. Only the finite
result and Setup-window screenshots are uploaded.

The old install script runs normally in the runner account, before blocking
standard PyPI hosts. Before seeding a chat, the fixture observes the installed
CLI's local HTTP health. It leaves the script's connection, service and folders
unchanged: no TLS setup, restart, certificate import or preparatory repair.
Unified's fixture then creates a real synthetic chat reply, held
input, model selection and Stop state through their owners. The seeded service
stays running and idle while **Update Amplifier** asks its normal owner to pause
it and migrate; the fixture does not stop it before that Update. This qualifies
idle-host migration, not interruption of active work; stopped-host behavior has
separate focused coverage. Setup uses the real HOME and normal LaunchAgent paths;
there is no alternate-home simulation or mutation of a kept Mac.

The native fixture activates the exact Setup executable, clicks **Set up on this
Mac** or **Update Amplifier**, captures the actual window, then uses **Open
Amplifier**. Fresh setup requires **Enable secure connection** first. The old
script case must retain loopback HTTP and go directly to **Open Amplifier**;
certificate approval there is a failure, not a workaround. A helper does not start the service
behind the UI. A certificate confirmation which
cannot complete remains a failed check; the fixture does not inject trusted
certificates or bypass a password prompt. A backend-only setup call, launcher
health response, or a screenshot without the native actions is insufficient.
For the opted-in disposable hosted account, the existing GUI workflow compiles
its Swift/OpenDirectory password helper before downloading the signed installer
or supplying the API credential. Ordinary macOS tooling checks also compile it
and exercise invalid-input refusal without an account effect. The fixture binds
the helper to its source and executable digests, sets the temporary password
once through the native account API, and separately verifies it as the ordinary
user before entering it in the unchanged certificate prompt. A signal, timeout
or missing result remains unknown and is never replayed. These compile and
fixture checks do not establish that the actual account operation or fresh
installer journey succeeded.

The installed host must authenticate as the selected application, preserve the
legacy state, and complete one new real model response. A waiting migration is
not reported as ready, and **Check progress** is not an activation shortcut.
The shared state helper observes ordinary first-connection maintenance for up
to 180 seconds before admitting another action. Each read rechecks the selected
installation; accepted or uncertain provider, chat and model requests are never
replayed to get past maintenance.

## Shared fixture boundary

The selected Unified revision owns
`tests/fixtures/consumer_macos_ui_state.py`, its companion
`consumer_api_model.py`, and the existing hosted-only
`consumer_launchd_install.py` PyPI-blocking context. Before any installation,
the native fixture checks all three files are present, tracked at the exact
selected commit and unchanged. It imports only `blocked_pypi` from the launchd
fixture; it does not run that fixture's standalone installer. It invokes
the state helper once per operation, with a JSON object on stdin containing:

- `schemaVersion: 1`, `operation`, `case` (`fresh` or `legacy`);
- private `connectionFile` and `privateDirectory` paths;
- `expectedVersion`/`expectedRevision` for the app operating that phase (legacy
  release during seed, candidate afterward), and a unique uppercase
  `nonce` for `seed`, `initialize` and `chat`;
- `installationRoot` from the completed consumer installation when present.

The helper runs with the installed app's Python and `-B -I`. For legacy uv,
the generated launch-agent command identifies the entry point and its generated
Python shebang, including the shell wrapper form. For consumer Setup, the
completed installation record supplies `bootstrap/bin/python3.13`. The runner's
Python and a source checkout never substitute for the installed application.

Every successful response has `schemaVersion: 1` and `ok: true`.

| Operation | Required evidence |
| --- | --- |
| `seed` | A `continuity` record containing actual synthetic state: `dataIdentity`, `tlsFingerprint`, `chatIds`, held `inputIds`, `modelSelections`, `stopStates`, and `historyDigest`. |
| `initialize` | Create the same owned state through the completed fresh consumer installation before its separate new-nonce chat. |
| `observe` | `authenticated`, `consumer`, `serviceReady`, `version`, `revision`, and the same `continuity` fields for legacy. |
| `chat` | A nested `chat` proof with `inference: live OpenAI API`, the coordinated HTTPS endpoint, actual provider and `gpt-6.2-sol` model accounting, `terminal: completed`, one completed generation, at least one provider request, session/input/generation IDs, and the exact nonce as assistant text. |
| `cleanup` | Archive the owned chat and remove its temporary provider. The native fixture separately uninstalls the exact owned service through its normal launcher and verifies the job and registration are absent. |

Unified owns state preparation and interpretation. This repository does not
write its database, manufacture a consumer installation record, or import source
into the installed runtime. The helper must qualify the actual installed app
and must not return real-inference evidence for a mock provider. The test does
not start until that helper exists at the supplied immutable source.

## Evidence limits and cleanup

The standard hostname block covers `pypi.org`, `files.pythonhosted.org` and
`pypi.python.org` for the installer and launchd children. It is not a general
network-isolation claim. The block is removed through its original owner. The
fixture stops only its own Setup process, archives its owned synthetic chat,
removes its temporary provider, uninstalls the exact owned service, deletes the
temporary connection file, and records each outcome. Successful runs remove
their private fixture folder; failed runs keep private diagnostics outside the
artifact upload while still attempting service and credential cleanup.

Remaining application data, browser state and native certificate trust belong
to the assigned GitHub-hosted runner lifecycle. The result explicitly says their
removal and VM disposal were **not observed by this process**. This qualifies
the installer journey and bounded fixture cleanup, not a full uninstaller or
trust-removal journey. A changed or uncertain service remains a failed cleanup;
the fixture never removes a certificate by its display name or recursively
deletes the account's application data.

Focused Python tests reject kept-host admission, redirected HOME, changed
producer/artifact identity, empty or altered continuity, and synthetic or
incomplete model replies. They do not establish macOS window interaction.
Hosted native results and a subsequent kept-Mac install-over are separate
evidence. No successful native execution is claimed merely by adding this
workflow.

Source preparation and local fixture checks are not native acceptance. Dispatch
only the coordinated immutable GUI and Unified revisions after their required
source checks pass and the temporary connection is available. Keep the original
native run, result and cleanup limitations as the actual acceptance evidence.
