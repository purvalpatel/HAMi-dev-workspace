#!/usr/bin/env bash
# Installs or upgrades the ml-workspace JupyterHub. Reads config.env and detects everything else
# from the cluster, so the same files work on any cluster. Safe to re-run: every step is idempotent.
#
#   ./deploy.sh             install / upgrade
#   ./deploy.sh --dry-run   show what would be deployed, render the chart, change nothing
#
# Any config.env setting can be overridden for one run:  NODE_PORT=31000 ./deploy.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
q()    { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; printf '"%s"' "$s"; }   # YAML/JSON string

# --- settings: config.env, overridable from the environment ------------------------------------
KEYS=(IMAGES NAMESPACE RELEASE CHART_VERSION NODE_PORT ADMIN_USER STORAGE_CLASS HUB_NODE)
declare -A FROM_ENV=()
for k in "${KEYS[@]}"; do [[ -n "${!k+set}" ]] && FROM_ENV[$k]="${!k}"; done
[[ -f "$HERE/config.env" ]] || die "$HERE/config.env not found"
# shellcheck source=/dev/null
source "$HERE/config.env"
for k in "${!FROM_ENV[@]}"; do printf -v "$k" '%s' "${FROM_ENV[$k]}"; done
for k in IMAGES NAMESPACE RELEASE CHART_VERSION NODE_PORT ADMIN_USER; do
  [[ -n "${!k:-}" ]] || die "$k is empty - set it in config.env"
done
[[ "$NODE_PORT" =~ ^[0-9]+$ ]] && (( NODE_PORT >= 30000 && NODE_PORT <= 32767 )) \
  || die "NODE_PORT=$NODE_PORT - must be a NodePort number between 30000 and 32767"
STORAGE_CLASS=${STORAGE_CLASS:-}
HUB_NODE=${HUB_NODE:-}

command -v kubectl >/dev/null || die "kubectl not found"
command -v helm >/dev/null || die "helm not found"
kubectl get nodes >/dev/null 2>&1 || die "kubectl can't reach the cluster (check your kubeconfig)"

node_ready() { [[ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == "True" ]]; }
pv_node() {  # node a PV is tied to (node-local storage), or empty
  kubectl get pv "$1" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[?(@.key=="kubernetes.io/hostname")].values[0]}' 2>/dev/null || true
}
is_node_local() {  # storage class whose volumes live on one node's disk
  local p; p=$(kubectl get storageclass "$1" -o jsonpath='{.provisioner}')
  [[ "$p" == *local-path* || "$p" == "kubernetes.io/no-provisioner" || "$p" == */local ]]
}

# --- images: "<name> <image> [gpu]" per line -> JSON for the hub (WORKSPACE_IMAGES) -------------
images_json=""
image_list=()
declare -A seen=()
while read -r name image flag extra; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "IMAGES: name '$name' - use lowercase letters, digits and '-'"
  [[ "$image" =~ ^[A-Za-z0-9._/:@-]+$ ]] || die "IMAGES: '$name' needs an image reference, e.g. registry/ml-workspace:tag"
  [[ -z "$flag" || "$flag" == gpu ]] || die "IMAGES: '$name' - the third column can only be 'gpu' (got '$flag')"
  [[ -z "$extra" ]] || die "IMAGES: '$name' - too many columns (<name> <image> [gpu])"
  [[ -z "${seen[$name]:-}" ]] || die "IMAGES: name '$name' is listed twice"
  seen[$name]=1
  images_json+="${images_json:+,}{\"name\":\"$name\",\"image\":\"$image\",\"gpu\":$([[ "$flag" == gpu ]] && echo true || echo false)}"
  image_list+=("$name=$image${flag:+ (gpu)}")
done <<<"$IMAGES"
(( ${#image_list[@]} )) || die "IMAGES in config.env lists no images"
images_json="[$images_json]"
if command -v docker >/dev/null && ! $DRY_RUN; then
  while read -r _ image _; do
    [[ -n "$image" ]] || continue
    docker manifest inspect "$image" >/dev/null 2>&1 \
      || warn "Couldn't confirm $image exists in the registry (not pushed yet, or no 'docker login' here)."
  done < <(grep -v '^[[:space:]]*#' <<<"$IMAGES")
fi

# --- GPU nodes ---------------------------------------------------------------------------------
# Same order the hub uses: our own override label first, then NVIDIA GPU Feature Discovery's.
# (a missing label prints "-": the template's default "<no value>" would split into two columns)
gpu_nodes=$(kubectl get nodes -o go-template='{{range .items}}{{.metadata.name}} {{or (index .metadata.labels "ml-workspace/gpu-count") "-"}} {{or (index .metadata.labels "nvidia.com/gpu.count") "-"}}{{"\n"}}{{end}}' \
  | awk '{ n = ($2 ~ /^[0-9]+$/) ? $2 : (($3 ~ /^[0-9]+$/) ? $3 : 0); if (n > 0) print $1 " (" n " GPUs)" }')
if [[ -z "$gpu_nodes" ]]; then
  warn "No node has a GPU-count label, so the hub treats every node as CPU-only. Install NVIDIA GPU"
  warn "Feature Discovery or label nodes by hand - see FULL-SETUP.md (step 3)."
fi

# --- storage -----------------------------------------------------------------------------------
if [[ -z "$STORAGE_CLASS" ]]; then
  STORAGE_CLASS=$(kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | head -n1)
  [[ -n "$STORAGE_CLASS" ]] || die "No STORAGE_CLASS in config.env and the cluster has no default StorageClass."
fi
kubectl get storageclass "$STORAGE_CLASS" >/dev/null 2>&1 || die "StorageClass '$STORAGE_CLASS' doesn't exist (kubectl get storageclass)."

# The hub's database volume can't move or change class once it exists - follow it on upgrades.
DB_SC=$STORAGE_CLASS
db_pv=""
if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 && kubectl -n "$NAMESPACE" get pvc hub-db-dir >/dev/null 2>&1; then
  DB_SC=$(kubectl -n "$NAMESPACE" get pvc hub-db-dir -o jsonpath='{.spec.storageClassName}')
  db_pv=$(kubectl -n "$NAMESPACE" get pvc hub-db-dir -o jsonpath='{.spec.volumeName}')
  [[ "$DB_SC" == "$STORAGE_CLASS" ]] \
    || info "Hub database stays on its existing class '$DB_SC'; new user volumes use '$STORAGE_CLASS'."
fi

# --- where the hub runs ------------------------------------------------------------------------
db_node=""
[[ -n "$db_pv" ]] && db_node=$(pv_node "$db_pv")
if [[ -n "$db_node" ]]; then
  [[ -z "$HUB_NODE" || "$HUB_NODE" == "$db_node" ]] \
    || die "HUB_NODE=$HUB_NODE, but the hub's database (users, passwords, assignments) is on $db_node's disk. Leave HUB_NODE empty."
  HUB_NODE=$db_node
  node_ready "$HUB_NODE" || warn "The hub's node $HUB_NODE is not Ready - the hub can't start until it is."
elif [[ -n "$HUB_NODE" ]]; then
  kubectl get node "$HUB_NODE" >/dev/null 2>&1 || die "HUB_NODE=$HUB_NODE is not a node in this cluster."
elif is_node_local "$DB_SC"; then
  # Node-local storage only works on some nodes (e.g. local-path's nodePathMap). Prefer a Ready
  # node that already holds volumes of this class - proof that it can provision there.
  for n in $(kubectl get pv -o jsonpath="{range .items[?(@.spec.storageClassName==\"$DB_SC\")]}{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}{\"\\n\"}{end}" \
             | grep -v '^$' | sort | uniq -c | sort -rn | awk '{print $2}'); do
    if node_ready "$n"; then HUB_NODE=$n; break; fi
  done
  if [[ -z "$HUB_NODE" ]]; then
    for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
      kubectl get node "$n" -o jsonpath='{.metadata.labels}' | grep -q 'node-role.kubernetes.io/control-plane' && continue
      if node_ready "$n"; then HUB_NODE=$n; break; fi
    done
    [[ -n "$HUB_NODE" ]] || die "No Ready worker node found for the hub."
    warn "'$DB_SC' is node-local and has no volumes yet to show where it works; putting the hub on $HUB_NODE."
    warn "If hub-db-dir then stays Pending (e.g. 'config doesn't contain node'), set HUB_NODE in config.env."
  fi
fi

# --- summary -----------------------------------------------------------------------------------
info "Release '$RELEASE' (chart $CHART_VERSION) in namespace '$NAMESPACE'"
info "Images:        $(printf '%s, ' "${image_list[@]}" | sed 's/, $//')"
info "Storage:       users '$STORAGE_CLASS'$(is_node_local "$STORAGE_CLASS" && echo ' (node-local)'), hub database '$DB_SC'"
info "Hub node:      ${HUB_NODE:-not pinned (any node)}"
info "Admin user:    $ADMIN_USER     NodePort: $NODE_PORT"
info "GPU nodes:     $(echo "${gpu_nodes:-none}" | paste -sd, - | sed 's/,/, /g')"

# --- values for this cluster -------------------------------------------------------------------
overrides=$(mktemp)
trap 'rm -f "$overrides"' EXIT
{
  echo "hub:"
  echo "  extraEnv:"
  echo "    WORKSPACE_IMAGES: $(q "$images_json")"
  echo "  config:"
  echo "    Authenticator:"
  echo "      admin_users: [$(q "$ADMIN_USER")]"
  echo "  db:"
  echo "    pvc:"
  echo "      storageClassName: $(q "$DB_SC")"
  if [[ -n "$HUB_NODE" ]]; then
    echo "  nodeSelector:"
    echo "    kubernetes.io/hostname: $(q "$HUB_NODE")"
  fi
  echo "proxy:"
  echo "  service:"
  echo "    nodePorts:"
  echo "      http: $NODE_PORT"
  echo "singleuser:"
  echo "  storage:"
  echo "    dynamic:"
  echo "      storageClass: $(q "$STORAGE_CLASS")"
} >"$overrides"

helm repo add jupyterhub https://hub.jupyter.org/helm-chart/ --force-update >/dev/null
helm repo update jupyterhub >/dev/null

if $DRY_RUN; then
  info "Dry run - values generated for this cluster:"
  cat "$overrides"
  helm template "$RELEASE" jupyterhub/jupyterhub --version "$CHART_VERSION" -n "$NAMESPACE" \
    -f "$HERE/values.yaml" -f "$overrides" >/dev/null
  info "Chart renders fine. Nothing was changed."
  exit 0
fi

# --- namespace and permissions -----------------------------------------------------------------
info "Namespace and permissions"
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# privileged Pod Security level: workspaces need SYS_ADMIN/NET_ADMIN for nested Docker (they're
# still not privileged pods)
kubectl label --overwrite namespace "$NAMESPACE" >/dev/null \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
sed -e "s/namespace: jhub$/namespace: $NAMESPACE/" -e "s/name: jhub-hub-/name: $NAMESPACE-hub-/" \
  "$HERE/hub-node-reader.yaml" | kubectl apply -f - >/dev/null

# --- install / upgrade -------------------------------------------------------------------------
info "helm upgrade --install (the first install pulls the hub images, give it a few minutes)"
helm upgrade --install "$RELEASE" jupyterhub/jupyterhub --version "$CHART_VERSION" -n "$NAMESPACE" \
  -f "$HERE/values.yaml" -f "$overrides" --timeout 15m
kubectl -n "$NAMESPACE" rollout status deploy/hub --timeout=10m \
  || die "The hub didn't become ready: kubectl -n $NAMESPACE describe pod -l component=hub ; kubectl -n $NAMESPACE logs deploy/hub"

ip=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' | head -n1)
info "Done. Open http://$ip:$NODE_PORT  (any node's IP works)"
info "First install: sign up as '$ADMIN_USER' at http://$ip:$NODE_PORT/hub/signup before anyone else,"
info "then assign resources on http://$ip:$NODE_PORT/hub/resources. Running servers keep their old"
info "image/settings until they're stopped and started again."
