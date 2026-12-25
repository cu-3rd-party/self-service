#!/usr/bin/env bash
# Long-lived watcher for cu3rd self-service master.
# Installed as /opt/cu3rd-self-service/watch.sh and run by cu3rd-self-service-watch.service.
#
# Polls origin/master with a cheap `git ls-remote` (no fetch, no checkout) and applies a new
# revision immediately. After every run it re-checks at once, so a merge that landed while the
# previous apply was still running is picked up without waiting for the next tick — one round,
# not two. Rollout statuses are reported by status.sh out of band.
set -uo pipefail
umask 077
export PATH=/opt/cu3rd-self-service/bin:/usr/local/bin:/usr/bin:/bin

install_dir=/opt/cu3rd-self-service
state=/var/lib/cu3rd-self-service
repo_dir=${REPO_DIR:-$install_dir/repo}
reconcile=$install_dir/reconcile.sh
status=$install_dir/status.sh
interval=${WATCH_INTERVAL:-5}
drift_interval=${DRIFT_INTERVAL:-3600}
status_interval=${STATUS_INTERVAL:-60}

log() { printf '%s watch: %s\n' "$(date -u +%FT%TZ)" "$*"; }
now() { date +%s; }
read_applied() { cat "$state/applied-revision" 2>/dev/null || true; }

status_next=0
# Kick status.sh in the background (own lock, own lifecycle). It must never block an apply.
kick_status() {
  local t
  t=$(now)
  (( t >= status_next )) || return 0
  status_next=$((t + status_interval))
  ( exec 8>"$state/status.lock"; flock -n 8 || exit 0; exec "$status" ) &
}

cd "$repo_dir" || { log "fatal: no repo at $repo_dir"; exit 1; }
last_drift=$(now)
failures=0
trap 'log "stopping"; exit 0' TERM INT
log "started: repo=$repo_dir interval=${interval}s drift=${drift_interval}s status=${status_interval}s"

while :; do
  remote=$(git ls-remote origin refs/heads/master 2>/dev/null | cut -f1)
  if [[ ! ${remote:-} =~ ^[0-9a-f]{40}$ ]]; then
    log "cannot read origin/master; retrying in ${interval}s"
    kick_status
    sleep "$interval"
    continue
  fi
  applied=$(read_applied)
  drift=0
  (( $(now) - last_drift >= drift_interval )) && drift=1

  if [[ $remote == "$applied" && $drift == 0 ]]; then
    kick_status
    sleep "$interval"
    continue
  fi

  if (( drift == 1 )); then
    log "hourly drift re-apply of $remote"
  else
    log "master moved to $remote (applied ${applied:-none}); applying"
  fi
  started=$(now)
  rc=0
  FORCE_APPLY=$drift "$reconcile" || rc=$?
  elapsed=$(( $(now) - started ))
  kick_status

  if [[ $(read_applied) == "$remote" ]]; then
    failures=0
    last_drift=$(now)
    log "applied $remote in ${elapsed}s (exit $rc)"
    # No sleep: master may have moved while we were applying, and this is what keeps a burst
    # of merges to one extra round instead of one per timer tick.
    continue
  fi

  # Not applied: either another process held the apply lock (reconcile exits 0 and does
  # nothing) or the apply failed. Back off instead of spinning, the next tick re-checks.
  failures=$((failures + 1))
  delay=$(( interval * (1 << (failures > 6 ? 6 : failures)) ))
  (( delay > 300 )) && delay=300
  log "revision $remote not applied (exit $rc, ${elapsed}s); retry in ${delay}s"
  sleep "$delay"
done
