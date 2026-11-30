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
standard PyPI hosts. Unified's fixture creates synthetic saved chat, held input,
model selection and Stop state through their owners. It then stops that owned
baseline through the normal service owner before the native update. The receipt
names that manual step: this does **not** qualify automatic draining of active
work. Setup runs with the real account HOME and ordinary LaunchAgent paths;
there is no alternate-home simulation or mutation of a kept Mac.

The native fixture activates the exact Setup executable, clicks **Set up on this
Mac** or **Update Amplifier**, captures the actual window, then uses **Enable
secure connection** and **Open Amplifier**. The stopped legacy case must first
show and use **Start Amplifier** after migration; a helper does not start it
behind the UI. A certificate confirmation which
cannot complete remains a failed check; the fixture does not inject trusted
certificates or bypass a password prompt. A backend-only setup call, launcher
health response, or a screenshot without the native actions is insufficient.
The installed host must authenticate as the selected application, preserve the
legacy state, and complete one new real model response. A waiting migration is
not reported as ready, and **Check progress** is not an activation shortcut.

## Shared fixture boundary

The selected Unified revision owns
`tests/fixtures/consumer_macos_ui_state.py` and the existing hosted-only
`consumer_launchd_install.py` PyPI-blocking context. The native fixture invokes
the state helper once per operation, with a JSON object on stdin containing:

- `schemaVersion: 1`, `operation`, `case` (`fresh` or `legacy`);
- private `connectionFile` and `privateDirectory` paths;
- `expectedVersion`/`expectedRevision` for the app operating that phase (legacy
  release during seed/stop, candidate afterward), and a unique uppercase
  `nonce` for `seed` and `chat`.

Every successful response has `schemaVersion: 1` and `ok: true`.

| Operation | Required evidence |
| --- | --- |
| `seed` | A `continuity` record containing actual synthetic state: `dataIdentity`, `tlsFingerprint`, `chatIds`, held `inputIds`, `modelSelections`, `stopStates`, and `historyDigest`. |
| `stop-baseline` | Confirm the owned old-script service is stopped through its normal owner; do not clear Stop or queued input. |
| `observe` | `authenticated`, `consumer`, `serviceReady`, `version`, `revision`, and the same `continuity` fields for legacy. |
| `chat` | A nested `chat` proof with `inference: live OpenAI API`, the coordinated HTTPS endpoint, `terminal: completed`, one completed generation, at least one provider request, session/input IDs, and the exact nonce as assistant text. |
| `cleanup` | Exact owned service and registration absent, owned installation data removed. Preserve uncertain outcomes as failures. |

Unified owns state preparation and interpretation. This repository does not
write its database, manufacture a consumer installation record, or import source
into the installed runtime. The helper must qualify the actual installed app
and must not return real-inference evidence for a mock provider. The test does
not start until that helper exists at the supplied immutable source.

## Evidence limits and cleanup

The standard hostname block covers `pypi.org`, `files.pythonhosted.org` and
`pypi.python.org` for the installer and launchd children. It is not a general
network-isolation claim. The block is removed through its original owner. The
fixture stops only its own Setup process, asks Unified to remove this job's
installation, deletes the temporary connection file, and records each outcome.
Disposal of the VM alone is not a cleanup pass.

Focused Python tests reject kept-host admission, redirected HOME, changed
producer/artifact identity, empty or altered continuity, and synthetic or
incomplete model replies. They do not establish macOS window interaction.
Hosted native results and a subsequent kept-Mac install-over are separate
evidence. No successful native execution is claimed merely by adding this
workflow.

At initial source landing, the native workflow is **not ready to dispatch**:
the shared helper's fresh-install initialization, installed-Python bootstrap
and exact installation/trust cleanup are still being aligned. The helper's
current chat archive/provider removal is not full installation cleanup. These
gaps must be resolved at an immutable selected revision before a native run;
they are not skips that can become a passing result.
