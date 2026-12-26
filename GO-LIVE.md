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
platform roles first. The host logs in for each job using the approved role below.
Only the resulting token, valid for at most one hour, enters the VM.

| AppRole | Approves | Vault inputs |
|---|---|---|
| `mobile-staging-e2e` | Both test lanes on current main or a labeled same-repo PR | Montage mobile config and staging test account |
| `mobile-staging-android` | Android deployment on current main | Mobile config and Firebase |
| `mobile-staging-ios` | iOS or combined deployment on current main | Mobile config, Firebase, Match password and App Store Connect |

For each Mac and role, have the Vault operator deliver the role ID and a fresh
response-wrapping token through an approved private channel. The role ID comes
from `auth/approle/role/<role>/role-id`. Request a wrapped write to
`auth/approle/role/<role>/secret-id` with a five-minute wrapping TTL. Include
the Mac name in the issuance metadata. The enrollment below records the
SecretID accessor, issue time and lifetime in a private file. Never pass
credentials in command arguments.

Staging SecretIDs expire after 30 days. Schedule replacement by day 21, or
earlier if Vault reports a shorter lifetime. Drain the Mac, repeat the
enrollment below, verify all three roles with private jobs and revoke the old
SecretIDs by accessor. The previous accessor stays in
`enrollment.previous.json` until revocation is confirmed. Remove that file
afterward. If an older installation has a SecretID without an enrollment
record, reconcile and revoke it with the operator before replacing it. Keep an
overdue Mac off the queue until it is enrolled.

Run the following in Bash from the agent checkout as the LaunchAgent user.

```bash
(
  set +x
  set -euo pipefail
  umask 077
  export VAULT_ADDR=https://vault.tech.cgholdings.internal
  export VAULT_CACERT="$PWD/vault/platform-ca.crt"
  for role in mobile-staging-e2e mobile-staging-android mobile-staging-ios; do
    dir="secrets/$role"
    mkdir -p "$dir"
    chmod 700 "$dir"
    if [[ -e "$dir/enrollment.previous.json" ]]; then
      echo "Reconcile the previous $role enrollment before replacing it." >&2
      exit 1
    fi
    if [[ -e "$dir/secret_id" && ! -e "$dir/enrollment.json" ]]; then
      echo "The existing $role enrollment has no accessor record." >&2
      exit 1
    fi
    read -rs -p "$role role ID " rid </dev/tty
    read -rs -p " wrapping token " wrap </dev/tty
    test -n "$rid" && test -n "$wrap" || exit 1
    tmp=$(mktemp "$dir/.unwrap.XXXXXX")
    record=$(mktemp "$dir/.enrollment.XXXXXX")
    trap 'rm -f "$tmp" "$record"' EXIT
    VAULT_TOKEN="$wrap" vault unwrap -format=json | python3.12 -c '
import datetime, json, pathlib, sys
data = json.load(sys.stdin)["data"]
if not (data["secret_id"] and data["secret_id_accessor"] and data["secret_id_ttl"] > 0):
    raise SystemExit("Incomplete wrapped AppRole credential")
pathlib.Path(sys.argv[1]).write_text(data["secret_id"])
pathlib.Path(sys.argv[2]).write_text(json.dumps({
    "role": sys.argv[3],
    "secret_id_accessor": data["secret_id_accessor"],
    "issued_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "secret_id_ttl_seconds": data["secret_id_ttl"],
}))
' "$tmp" "$record" "$role"
    test -s "$tmp"
    printf '%s' "$rid" > "$dir/role_id"
    chmod 600 "$dir/role_id"
    if [[ -e "$dir/enrollment.json" ]]; then
      mv "$dir/enrollment.json" "$dir/enrollment.previous.json"
    fi
    mv "$record" "$dir/enrollment.json"
    mv "$tmp" "$dir/secret_id"
    unset wrap rid
  done
)
```

## 6. Verify the approved staging rollout

Update every idle agent and restart its build service with
`launchctl kickstart -k gui/$(id -u)/com.cgholdings.buildagent`. Confirm the
installed Argo dispatcher pins the source SHA and both PR checks forward
`staging_pr`. Old agents must be offline before resuming submissions. Verify the
new config and account paths and coordinate the mobile-app merge, which triggers
Firebase distribution. Check the staging deployment from main and an approved
PR test on both platforms. The PR merge gate can merge a passing PR.

The host checks the current main SHA before a staging build. If main advances
while a job waits, the older job fails before receiving credentials. Check
the newer run for both platforms. Keep the original job pinned to its SHA.

Verify each checkout SHA and Vault audit role. A stale revision, unapproved PR
or missing role must fail without a build. Confirm VM inputs and Android handoff
files were deleted. If a check fails, pause delivery and restore the previously
verified reader, credentials, dispatcher and agent revisions as a set.

After the new jobs pass, the Vault operator revokes each recorded previous
SecretID. Run this from the agent checkout with the operator's authenticated
Vault CLI and trusted CA. A failed revoke leaves the record for investigation.

```bash
(
  set +x
  set -euo pipefail
  for role in mobile-staging-e2e mobile-staging-android mobile-staging-ios; do
    previous="secrets/$role/enrollment.previous.json"
    [[ -f "$previous" ]] || continue
    accessor="$(python3.12 -c 'import json,sys; print(json.load(open(sys.argv[1]))["secret_id_accessor"])' "$previous")"
    test -n "$accessor"
    vault write "auth/approle/role/$role/secret-id-accessor/destroy" \
      secret_id_accessor="$accessor" >/dev/null
    rm "$previous"
  done
)
```

Watch the Mac during the run.
```bash
tail -f $AGENT/logs/agent.out.log        # job pickup + phase status
ls -lt $AGENT/build-workspace/*/out/     # per-job build.log
```
The Argo node streams `accepted → building (checkout, init) → publishing (make target) → succeeded`.

The dispatcher reads `pubspec.lock` at the selected SHA and verifies the client
package names at their locked revisions. The read-only checkout token lets
Flutter fetch the app and its declared clients.
Adding or removing a client only changes the mobile repository. Confirm the
GitHub App can read new client repositories. When iOS
profiles need renewal it also supplies write access scoped to `ios-certificates`.
The staging role can read the existing shared Apple and Firebase credentials.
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
