#!/usr/bin/env bash
# What a developer has, and where their data lives on the servers.
#
#   ./user-info.sh <username>    assignment, running server (CPU/RAM/GPU limits and live usage),
#                                volumes, and the node + directory (or NFS export) holding each one
#   ./user-info.sh --all         every user's volumes and where their data is
#
# Namespace: NAMESPACE from config.env, or NAMESPACE=... ./user-info.sh <username>
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${NAMESPACE:-}" && -f "$HERE/config.env" ]]; then
  # shellcheck source=/dev/null
  NAMESPACE=$(source "$HERE/config.env"; echo "${NAMESPACE:-}")
fi
NS=${NAMESPACE:-jhub}
[[ $# -eq 1 ]] || { sed -n '2,8p' "$0"; exit 1; }

h() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# Where a PersistentVolume's data physically is.
pv_location() {
  local pv=$1 out
  out=$(kubectl get pv "$pv" -o jsonpath='{.spec.local.path}{.spec.hostPath.path}|{.spec.nfs.server}|{.spec.nfs.path}|{.spec.csi.driver}|{.spec.csi.volumeHandle}|{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}' 2>/dev/null) \
    || { echo "PV $pv not found"; return; }
  IFS='|' read -r path nfs_server nfs_path csi_driver csi_handle node <<<"$out"
  if [[ -n "$path" ]]; then
    echo "node ${node:-?}, directory $path"
  elif [[ -n "$nfs_server" ]]; then
    echo "NFS ${nfs_server}:${nfs_path}"
  elif [[ -n "$csi_driver" ]]; then
    echo "CSI $csi_driver, volume $csi_handle${node:+ (node $node)}"
  else
    echo "see: kubectl get pv $pv -o yaml"
  fi
}

# All of a user's volumes (home + extra), by their owner annotation; the home volume's name as a
# fallback (not a name prefix - "claim-ann-" would also match a user called "ann-marie").
user_pvcs() {
  kubectl -n "$NS" get pvc -o go-template='{{range .items}}{{.metadata.name}} {{index .metadata.annotations "hub.jupyter.org/username"}}{{"\n"}}{{end}}' \
    | awk -v u="$1" '$2 == u || $1 == "claim-" u { print $1 }' | sort -u
}

volume_table() {  # PVC names on stdin
  printf '%-34s %-8s %-18s %-7s %s\n' VOLUME STATUS CLASS SIZE "DATA LOCATION"
  while read -r pvc; do
    [[ -n "$pvc" ]] || continue
    IFS='|' read -r status sc size pv mount < <(kubectl -n "$NS" get pvc "$pvc" -o go-template='{{.status.phase}}|{{.spec.storageClassName}}|{{index .spec.resources.requests "storage"}}|{{.spec.volumeName}}|{{index .metadata.annotations "ml-workspace/mount"}}{{"\n"}}')
    for v in sc pv mount; do [[ "${!v}" == "<no value>" ]] && printf -v "$v" '%s' ""; done   # missing fields
    loc="not created on disk yet"
    [[ -n "$pv" ]] && loc=$(pv_location "$pv")
    printf '%-34s %-8s %-18s %-7s %s%s\n' "$pvc" "$status" "$sc" "$size" "$loc" "${mount:+  [mounted at $mount]}"
  done
}

if [[ "$1" == "--all" ]]; then
  h "All user volumes in namespace $NS"
  kubectl -n "$NS" get pvc -o go-template='{{range .items}}{{if index .metadata.annotations "hub.jupyter.org/username"}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' | volume_table
  h "Running servers"
  kubectl -n "$NS" get pods -l component=singleuser-server \
    -o custom-columns='USER:.metadata.annotations.hub\.jupyter\.org/username,NODE:.spec.nodeName,CPU:.spec.containers[0].resources.limits.cpu,MEMORY:.spec.containers[0].resources.limits.memory,GPUS:.metadata.annotations.ml-workspace/gpus,STATUS:.status.phase'
  exit 0
fi

USER_NAME=$1

h "Assigned by an admin (Users & Resources)"
kubectl -n "$NS" exec deploy/hub -- python3 -c '
import json, sys
try:
    data = json.load(open("/srv/jupyterhub/user-resources.json"))
except FileNotFoundError:
    data = {}
res = data.get(sys.argv[1])
print(json.dumps(res, indent=2) if res else "nothing assigned - the user cannot start a server")
' "$USER_NAME" 2>/dev/null || echo "couldn't read it - is the hub running? (kubectl -n $NS get pods -l component=hub)"

h "Server"
pod=$(kubectl -n "$NS" get pods -l component=singleuser-server -o go-template='{{range .items}}{{if eq (index .metadata.annotations "hub.jupyter.org/username") "'"$USER_NAME"'"}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' | head -n1)
if [[ -z "$pod" ]]; then
  echo "not running"
else
  kubectl -n "$NS" get pod "$pod" -o go-template='pod:      {{.metadata.name}} ({{.status.phase}}) on node {{.spec.nodeName}}
image:    {{(index .spec.containers 0).image}}
limits:   cpu {{index (index .spec.containers 0).resources.limits "cpu"}}, memory {{index (index .spec.containers 0).resources.limits "memory"}}
gpus:     {{index .metadata.annotations "ml-workspace/gpus"}}
'
  if [[ "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}')" == "Running" ]]; then
    echo "inside the server (what is actually enforced):"
    kubectl -n "$NS" exec "$pod" -- sh -c '
      read q p < /sys/fs/cgroup/cpu.max; [ "$q" = max ] && echo "  CPU limit:     none" || echo "  CPU limit:     $((q / p)) cores"
      m=$(cat /sys/fs/cgroup/memory.max); u=$(cat /sys/fs/cgroup/memory.current)
      echo "  memory:        $((u / 1073741824)) GB used of $([ "$m" = max ] && echo unlimited || echo $((m / 1073741824)) GB)"
      echo "  GPUs visible:  ${NVIDIA_VISIBLE_DEVICES:-unset}"
      command -v nvidia-smi >/dev/null && nvidia-smi --query-gpu=index,name,memory.used,memory.total --format=csv,noheader | sed "s/^/                 /"
      echo "  disk usage of the volumes:"
      df -h $(awk "\$2 ~ /^\/(home|workspace|var\/lib\/docker|data|mnt)/ {print \$2}" /proc/mounts | sort -u) 2>/dev/null | sed "s/^/    /"
    ' || true
    echo "live usage:"
    if usage=$(kubectl -n "$NS" top pod "$pod" 2>/dev/null); then
      echo "$usage" | sed 's/^/  /'
    else
      echo "  not available (needs metrics-server in the cluster)"
    fi
  fi
fi

h "Volumes and where the data is"
pvcs=$(user_pvcs "$USER_NAME")
if [[ -z "$pvcs" ]]; then
  echo "no volumes yet (created at the first server start)"
else
  echo "$pvcs" | volume_table
  echo
  echo "To look at the data: log in to the node shown and open the directory (e.g. 'sudo du -sh <dir>'),"
  echo "or mount the NFS export. Inside a running server it's /home/$USER_NAME, /workspace and any mount shown."
fi
