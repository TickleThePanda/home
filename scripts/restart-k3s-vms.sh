#!/usr/bin/env bash
# Cold-restart the k3s VMs on proxmox-01, one at a time. Each VM is stopped
# and started with `qm`, which applies pending hardware changes (CPU type,
# cores, memory). A reboot from inside the guest doesn't.
#
# Workers go first, then the control plane. For each worker the script:
# 1. Cordons it and moves its cloudflared replicas off one at a time, so the
#    tunnel (CI's and WARP's way into the LAN) always keeps a replica.
# 2. Drains it, restarts the VM, waits for a new boot and Ready, uncordons.
# The control plane isn't drained: it runs only DaemonSets. Its API is down
# for about a minute; workloads keep running.
#
# It holds kured's lock for the whole run, so nothing else reboots. Safe over
# WARP, since only one VM is ever down. On a failure before a VM restart it
# uncordons and releases the lock. On a failure during one it keeps both and
# says how to finish by hand.
#
# Usage: scripts/restart-k3s-vms.sh [vm-name...]   (default: every k3s VM)
# Env:   PVE_HOST (default 192.168.1.3)

set -Eeuo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
pve_host=${PVE_HOST:-192.168.1.3}
lock_key='weave.works/kured-node-lock'

ssh_opts=(-o UserKnownHostsFile="$repo/ansible/known_hosts" -o BatchMode=yes -o ConnectTimeout=10)
if [[ -f $repo/.keys/deploy ]]; then
  ssh_opts+=(-i "$repo/.keys/deploy" -o IdentitiesOnly=yes)
fi

log() { echo "$(date +%T) $*"; }
die() { log "ERROR: $*" >&2; exit 1; }
# Arguments expand locally on purpose: callers pass a ready-made command.
# shellcheck disable=SC2029
pve() { ssh "${ssh_opts[@]}" "root@$pve_host" "$@"; }

# name -> vmid, from the Ansible source of truth.
declare -A vmids
while IFS=$'\t' read -r name vmid; do
  vmids[$name]=$vmid
done < <(yq -r '.k3s_vms[] | [.name, .vmid] | @tsv' "$repo/ansible/proxmox/vars/main.yml")

if [[ $# -gt 0 ]]; then
  for name in "$@"; do
    [[ -n ${vmids[$name]:-} ]] || die "$name is not a k3s VM (see ansible/proxmox/vars/main.yml)"
  done
  requested=("$@")
else
  requested=("${!vmids[@]}")
fi

# Workers first, control plane last.
workers=() control=()
for name in "${requested[@]}"; do
  role=$(kubectl get node "$name" -o jsonpath='{.metadata.labels.node-role\.kubernetes\.io/control-plane}')
  if [[ $role == true ]]; then
    control+=("$name")
  else
    workers+=("$name")
  fi
done
mapfile -t workers < <(printf '%s\n' "${workers[@]}" | sort)

# --- preflight ---------------------------------------------------------------

holder=$(kubectl -n kube-system get ds kured -o jsonpath="{.metadata.annotations.${lock_key//./\\.}}")
[[ -z $holder ]] || die "kured's lock is held: $holder"

not_ready=$(kubectl get nodes -o json | jq -r '.items[]
  | select(.spec.unschedulable == true
      or ([.status.conditions[] | select(.type == "Ready")][0].status != "True"))
  | .metadata.name')
[[ -z $not_ready ]] || die "nodes not Ready or cordoned: ${not_ready//$'\n'/ }"

pve true || die "can't SSH to root@$pve_host"

# --- lock and failure handling -----------------------------------------------

phase=idle node=''
on_exit() {
  local rc=$?
  [[ $rc -eq 0 ]] && return
  case $phase in
    draining)
      log "uncordoning $node and releasing the lock"
      kubectl uncordon "$node" >/dev/null || true
      kubectl -n kube-system annotate ds kured "$lock_key-" >/dev/null || true ;;
    restarting)
      log "failed while restarting $node. kured's lock and the cordon are kept."
      log "Check the VM (ssh root@$pve_host qm status ${vmids[$node]}), then:"
      log "  kubectl uncordon $node"
      log "  kubectl -n kube-system annotate ds kured $lock_key-" ;;
    *)
      kubectl -n kube-system annotate ds kured "$lock_key-" >/dev/null || true ;;
  esac
}
trap on_exit EXIT

kubectl -n kube-system annotate ds kured "$lock_key"='{"nodeID":"restart-k3s-vms","metadata":{"unschedulable":false},"created":"'"$(date -u +%FT%TZ)"'","TTL":0}' >/dev/null
log "took kured's lock"

# --- steps -------------------------------------------------------------------

# Delete the node's cloudflared pods one by one. Each replacement must be
# available (on another node, since this one is cordoned) before the next.
evacuate_cloudflared() {
  local pod
  for pod in $(kubectl -n cloudflared get pods -l pod=cloudflared \
      --field-selector "spec.nodeName=$1" -o name); do
    log "moving $pod off $1"
    kubectl -n cloudflared delete "$pod" >/dev/null
    kubectl -n cloudflared rollout status deploy/cloudflared-deployment --timeout=5m >/dev/null
  done
}

# Stop and start the VM, then wait for a new boot ID and Ready. kubectl
# errors are expected while the control plane is down.
restart_vm() {
  local name=$1 vmid=${vmids[$1]} boot deadline state
  boot=$(kubectl get node "$name" -o jsonpath='{.status.nodeInfo.bootID}')
  log "restarting $name (VM $vmid)"
  # A transient systemd unit on the host, so a dropped SSH session can't
  # interrupt it between stop and start.
  pve systemd-run --collect --quiet --unit="restart-vm-$vmid-$(date +%s)" \
    sh -c "'qm shutdown $vmid --timeout 150 || qm stop $vmid; qm start $vmid'"
  deadline=$((SECONDS + 900))
  while :; do
    sleep 10
    state=$(kubectl get node "$name" -o jsonpath='{.status.nodeInfo.bootID} {.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) || state=''
    [[ $state == *' True' && $state != "$boot "* ]] && break
    (( SECONDS < deadline )) || die "$name not back and Ready after 15 minutes"
  done
  log "$name is back: $(pve qm config "$vmid" --current | grep '^cpu:' || echo 'cpu: default')"
}

for node in "${workers[@]}"; do
  phase=draining
  kubectl cordon "$node" >/dev/null
  evacuate_cloudflared "$node"
  log "draining $node"
  kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=10m \
    >/dev/null 2> >(grep -vE '^Warning: ignoring DaemonSet|client-side throttling' >&2)
  phase=restarting
  restart_vm "$node"
  kubectl uncordon "$node" >/dev/null
  phase=idle
done

for node in "${control[@]}"; do
  phase=restarting
  restart_vm "$node"
  phase=idle
done

kubectl -n kube-system annotate ds kured "$lock_key-" >/dev/null
log "released kured's lock"

# Draining leaves every cloudflared replica on the last worker still up.
# Move one so a single later drain can't take them all.
mapfile -t cf_nodes < <(kubectl -n cloudflared get pods -l pod=cloudflared \
  -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u)
if [[ ${#cf_nodes[@]} -eq 1 ]]; then
  pod=$(kubectl -n cloudflared get pods -l pod=cloudflared -o name | head -1)
  log "all cloudflared replicas are on ${cf_nodes[0]}; rescheduling $pod"
  kubectl -n cloudflared delete "$pod" >/dev/null
  kubectl -n cloudflared rollout status deploy/cloudflared-deployment --timeout=5m >/dev/null
  kubectl -n cloudflared get pods -l pod=cloudflared -o wide
fi

log "done"
