# mobile-build-agent — Go-Live Runbook

Complete instructions to take this Mac from "code staged" to "producing signed builds published
from Argo." Steps 1–4 are the remaining **manual** actions (they need your `sudo`/approval);
steps 5–6 verify; step 7 is day-to-day ops.

Path prefix throughout: `/Users/tech/mobile-build-agent` (call it `$AGENT`).
If `tart`/`vault` aren't on your PATH in a new shell: `export PATH=/opt/homebrew/bin:$PATH`.

---

## Already done (automated, verified)
- Homebrew, **Tart 2.32.1**, **Vault CLI**, Python 3.12 venv, agent code.
- **Base VM image `mobile-builder-base`** — Flutter, melos, fastlane, Android SDK 34, cocoapods, iOS SDK.
- **Vault Agent** supplies the internal CA, `vault/rabbitmq.env` and its own token sink.
- **Build agent online** — connected to `rabbitmq.tech.cgholdings.internal:5671` (TLS), consuming
  `mobile.builds` as `mac-m4-01`. Both LaunchAgents installed (`RunAtLoad`+`KeepAlive`).
- Build pipeline: checkout → `melos bootstrap` → `melos run gen` → build in `app/` → signed AAB
  → fastlane (Play / TestFlight / Firebase) → status back to RabbitMQ.

---

## 1. Bake the Firebase CLI into the image  *(only needed for the Firebase publish target)*
The fastlane firebase plugin authenticates with a `cli_token`, which requires the `firebase` binary
in the VM. The script downloads it from `firebase.tools` (review it first — that's why it's manual):
```bash
cd $AGENT
./fb-update.sh          # ~3 min; clones base → installs firebase CLI → re-snapshots. Logs: logs/fb-update.log
```
Skip this if you only publish to Play/TestFlight for now.

## 2. FileVault — required decision for unattended boot
`fdesetup status` currently shows **On**, which blocks auto-login (disk needs a password at boot).
For a headless auto-starting agent, disable it (standard for CI build Macs; disk no longer encrypted
at rest):
```bash
sudo fdesetup disable
```
If policy requires FileVault, you cannot auto-start headless — you'd unlock the disk + log in
manually after each reboot, and the agents come up after that login.

## 3. Auto-login (creates the GUI session Tart needs)
```bash
sudo sysadminctl -autologin set -userName tech      # prompts for tech's password
# GUI alternative: System Settings → Users & Groups → Automatically log in as → tech
```

## 4. Headless power hygiene
```bash
sudo pmset -a sleep 0 disksleep 0 displaysleep 0 powernap 0   # never sleep
sudo pmset -a autorestart 1                                   # power on after outage
sudo systemsetup -setrestartfreeze on 2>/dev/null            # reboot if hung
sudo systemsetup -setremotelogin on                          # (optional) SSH access
# (optional) System Settings → General → Sharing → Screen Sharing for remote GUI
```

---

## 5. Verify locally
```bash
export PATH=/opt/homebrew/bin:$PATH
launchctl list | grep cgholdings          # both services present, 3rd col = 0
tail -3 $AGENT/logs/agent.out.log         # "connected; consuming 'mobile.builds'. Agent online."
tail -3 $AGENT/logs/vault-agent.err.log   # "renewed auth token", no errors
nc -vz rabbitmq.tech.cgholdings.internal 5671    # broker reachable
```
Then reboot once and re-run the above — proves auto-login + auto-start actually work.

Also confirm it's visible as a consumer: RabbitMQ mgmt UI `https://rabbitmq-mgmt.tech.cgholdings.internal`
(over VPN) → Connections/Consumers → `cg-build-agent/mac-m4-01`.

## Staging credentials

Pause new submissions and drain queued and active jobs on every Mac. Install the
platform roles first. Enroll each Mac once as `mobile-staging-agent`. For
each approved job the host requests and immediately consumes a fresh single-use
SecretID for the lane below. Its lifetime is 60 seconds.
Only the resulting token, valid for at most one hour, enters the VM.

| AppRole | Approves | Vault inputs |
|---|---|---|
| `mobile-staging-e2e` | Both test lanes on current main or a labeled same-repo PR | Montage mobile config and staging test account |
| `mobile-staging-android` | Android deployment on current main | Mobile config and Firebase |
| `mobile-staging-ios` | iOS or combined deployment on current main | Mobile config, Firebase, Match password and App Store Connect |

The staging issuer cannot read application data. It can issue credentials
only for these three roles. It is separate from the release Vault Agent.
The operator issues a distinct, response-wrapped SecretID per Mac for
`auth/approle/role/mobile-staging-agent` and records its accessor and Mac
name privately. Use five-minute wrapping and deliver the role ID and wrapping
token privately. The host enrollment stays valid until revoked. Rotate it on
ownership changes or replacement, and revoke it when retiring the Mac.
No lane credentials are stored between builds.

With the queue drained, run in Bash from the checkout as the LaunchAgent user.
On replacement keep the previous accessor until verification succeeds.

```bash
(
  set +x
  set -euo pipefail
  umask 077
  export VAULT_ADDR=https://vault.tech.cgholdings.internal
  export VAULT_CACERT="$PWD/vault/platform-ca.crt"
  dir=secrets/mobile-staging-agent
  mkdir -p "$dir"
  chmod 700 "$dir"
  test ! -e "$dir/previous.accessor" || { echo "Resolve the previous enrollment first"; exit 1; }
  read -rs -p "Staging issuer role ID " rid </dev/tty
  read -rs -p "Wrapping token " wrap </dev/tty
  test -n "$rid" && test -n "$wrap"
  VAULT_TOKEN="$wrap" vault unwrap -format=json | ROLE_ID="$rid" python3.12 -c '
import json, os, pathlib, sys, tempfile
folder = pathlib.Path(sys.argv[1])
current = folder / "enrollment.json"
data = json.load(sys.stdin)["data"]
if not (data["secret_id"] and data["secret_id_accessor"] and data["secret_id_ttl"] == 0):
    raise SystemExit("Unexpected issuer enrollment")
with tempfile.NamedTemporaryFile(mode="w", dir=folder, delete=False) as tmp:
    json.dump({"role_id": os.environ["ROLE_ID"], "secret_id": data["secret_id"],
               "accessor": data["secret_id_accessor"]}, tmp)
if current.exists():
    (folder / "previous.accessor").write_text(json.loads(current.read_text())["accessor"])
os.replace(tmp.name, current)
' "$dir"
)
```

## 6. Verify the approved staging rollout

During the approved mobile hold, freeze merges and disable the staging deploy
and E2E merge workflows in mobile-app. Drain dispatched work before updating
agents. Verify host Python trusts GitHub, the installed FVM supports
`--skip-pub-get` and the lane SecretID response reports one permitted use.
Restart each updated agent with
`launchctl kickstart -k gui/$(id -u)/com.cgholdings.buildagent`. Confirm the
installed dispatcher pins the SHA and forwards `staging_pr`. Keep old agents
offline. Test the held revision in an isolated checkout with build-only targets.

Only after approval to distribute, restore staging deploy before the coordinated
main push and verify both Firebase releases. Update open PR branches before
restoring the E2E workflow. Only label a PR `e2e:merge` if it may merge and
publish. Follow the platform staging migration runbook for the rollback window.

The host checks the current main SHA before a staging build. If main advances
while a job waits, the older job fails before receiving credentials. Check
the newer run for both platforms. Keep the original job pinned to its SHA.
A GitHub or Vault outage also stops a job. Check recovery and recheck the
revision before an approved retry. Do not requeue an old job.

Verify each checkout SHA and Vault audit role. A stale revision, unapproved PR
or missing role must fail without a build. Confirm VM inputs and Android handoff
files were deleted. If a check fails, pause delivery and restore the previously
verified reader, credentials, dispatcher and agent revisions as a set.

After a successful replacement the operator revokes the previous enrollment
with the trusted Vault CLI. Keep the accessor record if revocation fails.

```bash
(
  set +x
  set -eu
  previous=secrets/mobile-staging-agent/previous.accessor
  if [[ -s "$previous" ]]; then
    vault write auth/approle/role/mobile-staging-agent/secret-id-accessor/destroy \
      secret_id_accessor=- < "$previous" >/dev/null
    rm "$previous"
  fi
)
```

Watch the Mac during the run.
```bash
tail -f $AGENT/logs/agent.out.log        # job pickup + phase status
ls -lt $AGENT/build-workspace/*/out/     # per-job build.log
```
The Argo node streams `accepted → building (checkout, init) → publishing (make target) → succeeded`.

The dispatcher reads `pubspec.lock` at the selected SHA and verifies each private
package name at its locked revision and path. The read-only checkout token lets
Flutter fetch the app and its declared packages.
Adding or removing a client only changes the mobile repository. Confirm the
GitHub App can read new client repositories. When iOS
profiles need renewal it also supplies write access scoped to `ios-certificates`.
Only the iOS staging deploy role reads the shared Apple inputs. Both deploy roles read Firebase.
Restrict those provider accounts separately if they need narrower rights.

---

## 7. Day-to-day operations
**Restart / stop:**
```bash
launchctl kickstart -k gui/$(id -u)/com.cgholdings.buildagent      # restart build agent
launchctl kickstart -k gui/$(id -u)/com.cgholdings.vault-agent     # restart vault agent
launchctl bootout   gui/$(id -u)/com.cgholdings.buildagent         # stop (until next login/bootstrap)
```
**Logs:** `$AGENT/logs/{agent.out.log, agent.err.log, vault-agent.err.log}`; per-job under
`$AGENT/build-workspace/<job_id>.<run>/out/`.

**Android E2E host:** `make android-host` installs the emulator, the `cgh-e2e` AVD and the
checksum-pinned AndroidX Test Orchestrator APKs (`<sdk>/androidx-test/`) that every Android E2E
run installs. Re-run it after pulling a change to `setup-android-host.sh`; until then Android E2E
jobs fail with `missing …/androidx-test/…apk; run make android-host`.

**Secret rotation:** rotate in Vault; Vault Agent re-renders and auto-bounces the build agent.
If the AppRole `secret_id` is rotated, drop the new one into `$AGENT/secrets/vault_secret_id`
(unwrap a fresh wrapping token) and `launchctl kickstart -k gui/$(id -u)/com.cgholdings.vault-agent`.

**Update the base image** (new Flutter/tooling): edit `provision-base-image.sh`, then
`./provision-base-image.sh` (rebuilds + re-snapshots `mobile-builder-base`). In-flight builds
clone the old image until it swaps.

**Concurrency / more Macs:** raise `agent.prefetch` (max 2 VMs/Apple host) in `config.yaml`; or set
up another Mac the same way with a unique `agent.name` — it consumes the same queue automatically.

**Manually inspect a VM:** `tart clone mobile-builder-base scratch && tart run scratch --no-graphics &`
then `ssh -o StrictHostKeyChecking=no admin@$(tart ip scratch)` (admin/admin); `tart delete scratch` after.

---

## Troubleshooting
- **Agent not online:** VPN up (`ifconfig | grep utun`); `nc -vz rabbitmq.tech.cgholdings.internal 5671`;
  `test -s vault/rabbitmq.env`; `tail logs/agent.err.log`.
- **Vault Agent errors:** `tail logs/vault-agent.err.log`; re-check `secrets/vault_secret_id` valid;
  CA at `vault/platform-ca.crt` (fingerprint `C3:3B:2A:…:65:E5`).
- **Android signing fails.** The app's Fastlane creates a temporary properties
  file and sets `MOBILE_SIGNING_PROPERTIES` for `app/android/app/build.gradle.kts`.
  Check the Fastlane step and that Gradle uses that path. Local builds can
  still use `android/key.properties`. Keep signing inputs out of the workspace.
- **VM won't boot / no IP:** must be in a GUI login session (auto-login on, not just SSH); `tart list`.
- **After reboot nothing runs:** FileVault must be OFF and auto-login ON (steps 2–3).
