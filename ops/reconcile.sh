#!/usr/bin/env bash
# Apply reviewed cu3rd self-service master.
# Installed as /opt/cu3rd-self-service/reconcile.sh; never executed from an unreviewed PR.
#
# Only the apply lives here: validator -> tofu plan -> plan-audit -> apply -> applied-revision.
# Rollout status reporting is a separate, out-of-band process (ops/status.sh), so waiting for
# pods to become Ready can never delay the next revision. The watcher (ops/watch.sh) calls
# this script; `systemctl start cu3rd-self-service.service` runs it once by hand.
set -euo pipefail
umask 077
export PATH=/opt/cu3rd-self-service/bin:/usr/local/bin:/usr/bin:/bin
export TF_IN_AUTOMATION=1
export TF_INPUT=0

install_dir=/opt/cu3rd-self-service
state=/var/lib/cu3rd-self-service
repo_dir=${REPO_DIR:-$install_dir/repo}
validator=$install_dir/bin/validator

log() { printf '%s reconcile: %s\n' "$(date -u +%FT%TZ)" "$*"; }

mkdir -p "$state"
# One lock for every apply, whichever path started it: the watcher, the manual one-shot unit
# or a hand-run script. A second starter leaves immediately instead of racing tofu.
exec 9>"$state/reconcile.lock"
if ! flock -n 9; then
  log "another apply holds $state/reconcile.lock; skipping"
  exit 0
fi

set -a
source /etc/cu3rd-self-service/runtime.env
if [[ -f /etc/cu3rd-self-service/cloudflare.env ]]; then source /etc/cu3rd-self-service/cloudflare.env; fi
set +a

cd "$repo_dir"
git fetch --quiet origin master
git checkout --quiet --detach origin/master
revision=$(git rev-parse HEAD)
last=$(cat "$state/applied-revision" 2>/dev/null || true)

# The watcher only calls us when master moved (or hourly for drift); this guard exists for
# manual runs, so `systemctl start` cannot re-plan the whole platform for nothing.
if [[ $revision == "$last" && ${FORCE_APPLY:-0} != 1 ]]; then
  log "master $revision already applied; nothing to do (FORCE_APPLY=1 re-applies for drift)"
  "$validator" tls-collect
  exit 0
fi

log "applying $revision (previous ${last:-none})"
"$validator" validate .
export TF_VAR_chart_revision="$revision"
export TF_VAR_postgres_host=$(kubectl -n postgres get service pg-grm-rw -o jsonpath='{.spec.clusterIP}')
export TF_VAR_postgres_port=5432
trap 'rm -f "$state/apply.tfplan"' EXIT
tofu init -input=false -backend-config=/etc/cu3rd-self-service/backend.hcl
tofu validate
tofu plan -lock-timeout=60s -out="$state/apply.tfplan"
tofu show -json "$state/apply.tfplan" | "$validator" plan-audit
tofu apply -input=false -lock-timeout=60s "$state/apply.tfplan"
"$validator" tls-collect
printf '%s\n' "$revision" >"$state/applied-revision"
log "applied $revision"

# Report delivered rollouts right away, but out of band: a transient unit escapes this
# oneshot's cgroup, so status.sh keeps running after we exit and never delays the next apply.
# The watcher also kicks status.sh on its own tick, so a failure here is not fatal.
if [[ -x $install_dir/status.sh ]] && command -v systemd-run >/dev/null 2>&1; then
  if ! systemd-run --quiet --collect \
    --unit="cu3rd-self-service-status-$(date +%s)-$$" \
    --description="Report cu3rd self-service rollout status" \
    --setenv=PATH=/opt/cu3rd-self-service/bin:/usr/local/bin:/usr/bin:/bin \
    "$install_dir/status.sh" >/dev/null 2>&1; then
    log "could not start status.sh; the watcher reports on its next tick"
  fi
fi
