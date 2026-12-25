#!/usr/bin/env bash
# Report deploy/<environment> commit statuses for delivered tags once the rollout on the
# cluster is actually complete (new replicas Ready). CI keeps its check pending until this
# status exists.
#
# Installed as /opt/cu3rd-self-service/status.sh. Runs out of band: after an apply (from
# reconcile.sh, as a transient unit) and periodically (from watch.sh). It uses its own lock
# and never takes the apply lock, so a slow or hanging rollout cannot delay a deployment.
set -euo pipefail
umask 077
export PATH=/opt/cu3rd-self-service/bin:/usr/local/bin:/usr/bin:/bin

install_dir=/opt/cu3rd-self-service
state=/var/lib/cu3rd-self-service
repo_dir=${REPO_DIR:-$install_dir/repo}
status_root=$state/deploy-status

log() { printf '%s status: %s\n' "$(date -u +%FT%TZ)" "$*"; }

mkdir -p "$status_root"
exec 8>"$state/status.lock"
if ! flock -n 8; then
  log "previous report still running; skipping"
  exit 0
fi

cd "$repo_dir"
# origin/master is kept fresh by reconcile.sh's fetch; a delivery cannot appear in
# deployments/ without an apply, so there is nothing to read that this ref does not have.
revision=$(git rev-parse --verify origin/master 2>/dev/null || true)
if [[ -z $revision ]]; then
  log "no origin/master ref yet; nothing to report"
  exit 0
fi

curl_cfg=$(mktemp "$state/status-curl.XXXXXX")
trap 'rm -f "$curl_cfg"' EXIT
awk -F': *' '/^user/{u=$2} /^password/{p=$2} END{printf "user = \"%s:%s\"\n", u, p}' \
  /root/k8s/keys/forgejo-admin.txt >"$curl_cfg"
chmod 600 "$curl_cfg"

# Snapshot of what the cluster actually runs; a tag is reported only once its image is live.
kubectl get deployments -A -o json 2>/dev/null | jq -r '
  .items[] | select(.metadata.namespace | startswith("cu3rd-"))
  | [.metadata.namespace, .metadata.name, .spec.template.spec.containers[0].image]
  | @tsv' >"$status_root/.live" 2>/dev/null || : >"$status_root/.live"

reported=0
pending=0
while IFS= read -r file; do
  content=$(git show "$revision:$file" 2>/dev/null) || continue
  p=${file#deployments/}
  project=${p%%/*}
  p=${p#*/}
  environment=${p%%/*}
  app=${p#*/}; app=${app%.yaml}
  repository=$(sed -n 's/^repository:[[:space:]]*//p' <<<"$content" | head -1)
  tag=$(sed -n 's/^tag:[[:space:]]*//p' <<<"$content" | head -1)
  repository=${repository%\"}; repository=${repository#\"}
  tag=${tag%\"}; tag=${tag#\"}
  [[ $repository == */* && $tag =~ ^[0-9a-f]{40}$ ]] || continue
  namespace="cu3rd-$project-$environment"
  release="$project-$environment-$app"
  state_file="$status_root/$repository/$release"
  mkdir -p "$(dirname "$state_file")"
  [[ $(cat "$state_file" 2>/dev/null || true) == "$tag" ]] && continue
  live=$(awk -F'\t' -v k="$namespace/$release" '$1"/"$2==k{print $3}' "$status_root/.live")
  [[ $live == *:"$tag" ]] || { rm -f "$state_file"; continue; }
  if kubectl -n "$namespace" rollout status "deploy/$release" --timeout=90s >/dev/null 2>&1; then
    body=$(printf '{"state":"success","context":"deploy/%s","description":"rolled out on cluster"}' "$environment")
    code=$(curl -s --max-time 30 -K "$curl_cfg" -H 'Content-Type: application/json' \
      -X POST "https://git.cu3rd.ru/api/v1/repos/$repository/statuses/$tag" \
      -d "$body" -o /dev/null -w '%{http_code}' || echo 0)
    if [[ $code == 2* ]]; then
      printf '%s\n' "$tag" >"$state_file"
      reported=$((reported + 1))
    fi
  else
    pending=$((pending + 1))
  fi
done < <(git ls-tree -r --name-only "$revision" -- deployments \
  | awk -F/ 'NF==4 && $4 ~ /\.yaml$/')

log "revision ${revision:0:12}: reported $reported, pending $pending"
