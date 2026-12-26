#!/bin/bash
# Runs INSIDE the ephemeral Tart VM. Checks out the repo at the job's ref, then runs the
# mobile-app Makefile — which owns the ENTIRE build + publish (fastlane, flavors, signing, stores).
# The agent only does: git checkout -> make init -> make <make_target>.
# Reports progress as "@@STATUS {json}" lines on stdout and its outcome as the exit code plus
# out/result.json; the host turns those into the job's status on RabbitMQ.
set -uo pipefail

MOUNT="/Volumes/My Shared Files/io"
CTX="$MOUNT/in/context.json"
OUT="$MOUNT/out"
WORK="$HOME/build"          # build on the VM's local disk (fast), not the virtio-fs share
mkdir -p "$OUT" "$WORK"
BUILD_LOG="$OUT/build.log"

# Toolchain env — this script runs under a NON-login bash, so the base image's ~/.zprofile (brew,
# pub-cache, Android SDK, rbenv) isn't sourced. Set it explicitly so make/fvm/melos/gradle resolve.
# rbenv shims MUST come first so ruby/bundle/pod use the app's pinned Ruby (app/.ruby-version),
# not macOS system Ruby 2.6 — otherwise `bundle` can't find the Gemfile.lock's bundler.
# ~/fvm/default/bin provides bare `dart`/`flutter` — the Fastfile's `melos run gen` shim calls bare
# `dart` (not `fvm exec`), so it must be on PATH.
export PATH="$HOME/.rbenv/shims:$HOME/.rbenv/bin:/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/fvm/default/bin:$HOME/.pub-cache/bin:$PATH"
# Xcode 26 can choose Metal first; CocoaPods needs XcodeDefault's Swift libraries.
export TOOLCHAINS=com.apple.dt.toolchain.XcodeDefault
export ANDROID_SDK_ROOT="/opt/homebrew/share/android-commandlinetools"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
# UTF-8 locale — fastlane/Ruby otherwise default to US-ASCII and throw "invalid byte sequence"
# on non-ASCII in the Fastfile. (make init sets these inline; deploy-* steps rely on the env.)
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 RUBYOPT=-EUTF-8

# ---- helpers ----------------------------------------------------------------
get() { # get <dotted.path> [default]
  python3 - "$CTX" "$1" "${2-}" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); dflt=sys.argv[3] if len(sys.argv)>3 else ""
cur=d
for p in sys.argv[2].split("."):
    cur = cur.get(p) if isinstance(cur,dict) else None
    if cur is None: break
print(dflt if cur is None else (json.dumps(cur) if isinstance(cur,(list,dict)) else cur))
PY
}
emit() { # emit <state> <phase> <progress> <message...>
  local st="$1" ph="$2" pr="$3"; shift 3
  python3 - "$st" "$ph" "$pr" "$*" <<'PY'
import json,sys
st,ph,pr,msg=sys.argv[1:5]
print("@@STATUS "+json.dumps({"state":st,"phase":ph,"progress":float(pr),"message":msg}))
PY
}
fail() { # fail <phase> <progress> <message...>
  local ph="$1" pr="$2"; shift 2
  python3 - "$OUT/result.json" "$ph" "$pr" "$*" <<'PY'
import json,sys
json.dump({"status":"failed","phase":sys.argv[2],"progress":float(sys.argv[3]),
           "message":sys.argv[4]}, open(sys.argv[1],"w"))
PY
  exit 1
}
# tee to stdout (streamed to Argo by the host) AND build.log in out/ (the host-side share).
# pipefail (set above) makes `run x || fail` see the command's exit, not tee's.
run() { echo "\$ $*" | tee -a "$BUILD_LOG"; "$@" 2>&1 | tee -a "$BUILD_LOG"; }

# ---- job --------------------------------------------------------------------
REPO=$(get repo)
REF=$(get ref main)
MAKE_TARGET=$(get make_target)
GITHUB_TOKEN=$(get github_token)      # short-lived GitHub App installation token, minted by the workflow
[ -z "$MAKE_TARGET" ] && fail parse 0.0 "job has no make_target"
echo "=== job $(get job_id): $REPO @ $REF -> make $MAKE_TARGET ===" >"$BUILD_LOG"

# ---- credentials -------------------------------------------------------------
VAULT_ADDR=$(get vault_addr https://vault.tech.cgholdings.internal)
VAULT_TOKEN=$(get vault_token)
export GITHUB_TOKEN
GIT_KEY=$(get _creds.git_ssh_key)       # optional SSH fallback if no github_token
VAULT_CACERT=$(get _creds.vault_cacert)
if [ -f "$VAULT_CACERT" ]; then
  export VAULT_CACERT
else
  unset VAULT_CACERT
fi
[ -z "$VAULT_TOKEN" ] && fail creds 0.05 "no vault_token in job context (host injects it)"

# ---- checkout ---------------------------------------------------------------
emit building checkout 0.10 "cloning $REPO @ $REF"
rm -rf "$WORK/src"
if [ -n "$GITHUB_TOKEN" ]; then
  # GitHub App installation token (preferred). Set it globally for github.com so the clone AND
  # anything make/fastlane pulls from GitHub (pub git deps, submodules, match certs repo) is
  # authenticated. Via header (not URL) so it isn't in remote configs; VM is torn down after.
  AUTH="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')"
  git config --global "http.https://github.com/.extraheader" "$AUTH"
  MATCH_TOKEN=$(get match_token)
  if [ -n "$MATCH_TOKEN" ]; then
    # Git accumulates extra headers. Clear the checkout credential before selecting Match's.
    match_header="http.https://github.com/cgholdings/ios-certificates.git.extraheader"
    git config --global "$match_header" "" || fail creds 0.10 "cannot isolate Match checkout"
    git config --global --add "$match_header" "AUTHORIZATION: basic $(printf 'x-access-token:%s' "$MATCH_TOKEN" | base64 | tr -d '\n')" || fail creds 0.10 "cannot configure Match checkout"
  fi
  run git clone "$REPO" "$WORK/src" || fail checkout 0.10 "git clone failed (bad/expired GitHub App token?)"
elif [ -n "$GIT_KEY" ]; then
  export GIT_SSH_COMMAND="ssh -i '$GIT_KEY' -o StrictHostKeyChecking=no"
  run git clone "$REPO" "$WORK/src" || fail checkout 0.10 "git clone failed (ssh key)"
else
  run git clone "$REPO" "$WORK/src" || fail checkout 0.10 "git clone failed (private repo needs auth)"
fi
cd "$WORK/src" || fail checkout 0.10 "repo dir missing"
if [[ "$MAKE_TARGET" == *-staging ]]; then
  run git checkout --detach "$REF" || fail checkout 0.10 "staging checkout failed"
  [[ "$(git rev-parse HEAD)" == "$REF" ]] || fail checkout 0.10 "staging SHA mismatch"
else
  run git checkout "$REF" || fail checkout 0.10 "git checkout $REF failed"
fi
export VAULT_ADDR VAULT_TOKEN

# ---- ensure the repo's pinned toolchain is present (make init assumes it; instant when baked) ----
emit building init 0.25 "fvm install (pinned Flutter)"
init_args=(init)
if [[ "$MAKE_TARGET" == *-staging ]]; then
  run fvm install --skip-pub-get || run bash -c "cd app && fvm install --skip-pub-get" || fail init 0.25 "pinned Flutter install failed"
  init_args+=(CI=true)
else
  run fvm install || run bash -c "cd app 2>/dev/null && fvm install" || true
fi
# app/.ruby-version pins Ruby for pod install / fastlane (rbenv). -s = skip if already installed.
run bash -c "cd '$WORK/src/app' 2>/dev/null && rbenv install -s" || run rbenv install -s || true

# ---- make init (FVM/Melos bootstrap, codegen, pods, fastlane gems) -----------
emit building init 0.30 "make init"
run make "${init_args[@]}" || fail init 0.30 "make init failed"

# Files the job leaves here are shipped back to Argo as the run's artifacts (the mobile-app
# E2E script writes failure screenshots here). Lives on the host share, so it survives teardown.
export E2E_ARTIFACT_DIR="$OUT/artifacts"
mkdir -p "$E2E_ARTIFACT_DIR"
# Android E2E cannot run here (no hypervisor inside a macOS VM): the mobile-app E2E script only
# BUILDS the APKs into this dir, and the host runs them on its own emulator (android_e2e.py).
export E2E_ANDROID_HANDOFF_DIR="$OUT/android-e2e"

# ---- make <target> (build + publish; fastlane under the hood) ---------------
emit publishing "$MAKE_TARGET" 0.60 "make $MAKE_TARGET"
run make "$MAKE_TARGET" || fail "$MAKE_TARGET" 0.60 "make $MAKE_TARGET failed"

# ---- done -------------------------------------------------------------------
python3 -c "import json;json.dump({'status':'succeeded','phase':'done','progress':1.0},open('$OUT/result.json','w'))"
