#!/usr/bin/env bash
# Install as /opt/cu3rd-self-service/reconcile.sh; not executed from unreviewed PRs.
set -euo pipefail
umask 077
export PATH=/opt/cu3rd-self-service/bin:/usr/local/bin:/usr/bin:/bin
export TF_IN_AUTOMATION=1
export TF_INPUT=0
exec 9>/var/lib/cu3rd-self-service/reconcile.lock
flock -n 9 || exit 0
set -a
source /etc/cu3rd-self-service/runtime.env
if [[ -f /etc/cu3rd-self-service/cloudflare.env ]]; then source /etc/cu3rd-self-service/cloudflare.env; fi
set +a
cd /opt/cu3rd-self-service/repo
git fetch --quiet origin master
git checkout --quiet --detach origin/master
revision=$(git rev-parse HEAD)
# Report delivered tags: for every delivery in master, set a deploy/<environment>
# success status on the source commit once the rollout is actually complete
# (new replicas Ready). CI keeps its check pending until this status exists.
status_root=/var/lib/cu3rd-self-service/deploy-status
mkdir -p "$status_root"
curl_cfg=$(mktemp /var/lib/cu3rd-self-service/status-curl.XXXXXX)
awk -F': *' '/^user/{u=$2} /^password/{p=$2} END{printf "user = \"%s:%s\"\n", u, p}' \
  /root/k8s/keys/forgejo-admin.txt >"$curl_cfg"
chmod 600 "$curl_cfg"
kubectl get deployments -A -o json 2>/dev/null | jq -r '
  .items[] | select(.metadata.namespace | startswith("cu3rd-"))
  | [.metadata.namespace, .metadata.name, .spec.template.spec.containers[0].image]
  | @tsv' >"$status_root/.live" 2>/dev/null || : >"$status_root/.live"
while IFS= read -r file; do
  p=${file#deployments/}
  project=${p%%/*}
  p=${p#*/}
  environment=${p%%/*}
  app=${p#*/}; app=${app%.yaml}
  repository=$(sed -n 's/^repository:[[:space:]]*//p' "$file" | head -1)
  tag=$(sed -n 's/^tag:[[:space:]]*//p' "$file" | head -1)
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
    if [[ $code == 2* ]]; then printf '%s\n' "$tag" >"$state_file"; fi
  fi
done < <(find deployments -mindepth 3 -maxdepth 3 -name '*.yaml')
rm -f "$curl_cfg"
# Reconcile every hour too, so external drift is eventually repaired.
last=$(cat /var/lib/cu3rd-self-service/applied-revision 2>/dev/null || true)
if [[ "$revision" == "$last" ]] && find /var/lib/cu3rd-self-service/applied-revision -mmin -60 | read -r _; then
  /opt/cu3rd-self-service/bin/validator tls-collect
  exit 0
fi
/opt/cu3rd-self-service/bin/validator validate .
export TF_VAR_chart_revision="$revision"
export TF_VAR_postgres_host=$(kubectl -n postgres get service pg-grm-rw -o jsonpath='{.spec.clusterIP}')
export TF_VAR_postgres_port=5432
trap 'rm -f /var/lib/cu3rd-self-service/apply.tfplan' EXIT
tofu init -input=false -backend-config=/etc/cu3rd-self-service/backend.hcl
tofu validate
tofu plan -lock-timeout=60s -out=/var/lib/cu3rd-self-service/apply.tfplan
tofu show -json /var/lib/cu3rd-self-service/apply.tfplan | /opt/cu3rd-self-service/bin/validator plan-audit
tofu apply -input=false -lock-timeout=60s /var/lib/cu3rd-self-service/apply.tfplan
/opt/cu3rd-self-service/bin/validator tls-collect
printf '%s\n' "$revision" > /var/lib/cu3rd-self-service/applied-revision
