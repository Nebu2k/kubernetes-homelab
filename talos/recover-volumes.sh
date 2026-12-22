#!/usr/bin/env bash
#
# Recreates Longhorn volumes from their newest backup, for the state right after
# an etcd restore: every PV is bound, but the replicas are gone and all volumes
# are faulted. See RECOVERY.md.
#
#   ./recover-volumes.sh mealie-data mealie-postgresql-data
#   ./recover-volumes.sh --all          # every faulted volume that has a backup
#
# The new volume keeps the old name, so the backup chain continues, and its
# labels, so the recurring job groups carry over. Longhorn deletes PV and PVC
# along with a volume, hence both are saved first and created again afterwards.
#
# Touches faulted volumes only. A healthy one is refused, which makes a run
# against the wrong cluster harmless. Pods that use the volume have to be gone
# (workloads.sh down), a StatefulSet would otherwise answer the missing PVC with
# an empty new one. One restore at a time: two parallel ones make a CIFS mount
# fail and leave a volume faulted.
#
# A volume that is healthy although its node was wiped is blank, not saved: see
# "The first node" in RECOVERY.md.
#
# REPLICAS=1 for a cluster that has a single node.

set -euo pipefail

saved=$(mktemp -d "${TMPDIR:-/tmp}/recover-volumes.XXXXXX")

lh() { kubectl -n longhorn-system "$@"; }

wait_for() { # wait_for <seconds> <command...>
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ $SECONDS -lt $deadline ] || return 1
    sleep 2
  done
}

# The etcd snapshot is older than the last backups and does not know them yet.
request_sync() {
  synced_after=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  lh patch backuptargets.longhorn.io default --type=merge \
    -p '{"spec":{"syncRequestedAt":"'"$synced_after"'"}}' >/dev/null
}
# shellcheck disable=SC2329 # called through wait_for
target_synced() {
  lh get backuptargets.longhorn.io default -o json |
    jq -e --arg t "$synced_after" '.status.available and .status.lastSyncedAt >= $t' >/dev/null
}
# shellcheck disable=SC2329
volume_synced() {
  lh get backupvolumes.longhorn.io -o json | jq -e --arg v "$1" --arg t "$synced_after" \
    'any(.items[]; .spec.volumeName == $v and .status.lastSyncedAt >= $t)' >/dev/null
}

latest_backup() {
  lh get backupvolumes.longhorn.io -o json | jq -r --arg v "$1" \
    '.items[] | select(.spec.volumeName == $v) | .status.lastBackupName // empty'
}
backup_url() { lh get backups.longhorn.io "$1" -o jsonpath='{.status.url}' 2>/dev/null; }
# shellcheck disable=SC2329 # these are called through wait_for
has_url() { [ -n "$(backup_url "$1")" ]; }
# shellcheck disable=SC2329
detached() { [ "$(lh get volumes.longhorn.io "$1" -o jsonpath='{.status.state}')" = detached ]; }
# shellcheck disable=SC2329
restored() {
  [ "$(lh get volumes.longhorn.io "$1" \
    -o jsonpath='{.status.restoreRequired}{.status.state}')" = falsedetached ]
}

# shellcheck disable=SC2329
gone() { [ -z "$(kubectl get "$@" --ignore-not-found -o name)" ]; }

# Without the uid of the old claim, or the new one would never bind. The PVC also
# without volumeName: the claimRef of the PV binds the two, and with the field set
# at creation every later ArgoCD sync fails on an immutable spec.
clean() {
  jq 'del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
      .metadata.deletionTimestamp, .metadata.deletionGracePeriodSeconds, .metadata.finalizers,
      .metadata.managedFields, .metadata.generation,
      .metadata.annotations["pv.kubernetes.io/bind-completed"],
      .metadata.annotations["pv.kubernetes.io/bound-by-controller"],
      .spec.claimRef.uid, .spec.claimRef.resourceVersion)
    | if .kind == "PersistentVolumeClaim" then del(.spec.claimRef, .spec.volumeName) else . end'
}

recover() {
  local volume=$1 start=$SECONDS old backup url pv="" ns="" pvc="" users created
  if [ "$(lh get volumes.longhorn.io "$volume" -o jsonpath='{.status.robustness}')" != faulted ]; then
    echo "$volume: not faulted, left alone" >&2
    return 1
  fi
  # Takes minutes after an etcd restore, Longhorn first gives up on the lost nodes.
  if ! wait_for 600 detached "$volume"; then
    echo "$volume: still attached, left alone" >&2
    return 1
  fi
  old=$(lh get volumes.longhorn.io "$volume" -o json)
  if ! wait_for 60 volume_synced "$volume"; then
    echo "$volume: no backup on the target, left alone" >&2
    return 1
  fi
  backup=$(latest_backup "$volume")
  if [ -z "$backup" ] || ! wait_for 60 has_url "$backup"; then
    echo "$volume: no backup, left alone" >&2
    return 1
  fi
  url=$(backup_url "$backup")
  created=$(lh get backups.longhorn.io "$backup" -o jsonpath='{.status.backupCreatedAt}')

  read -r pv ns pvc < <(kubectl get pv -o json | jq -r --arg v "$volume" '
    .items[] | select(.spec.csi.volumeHandle == $v)
    | "\(.metadata.name) \(.spec.claimRef.namespace // "") \(.spec.claimRef.name // "")"') || true
  if [ -n "$pvc" ]; then
    users=$(kubectl -n "$ns" get pods -o json | jq -r --arg c "$pvc" '
      .items[] | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $c))
      | .metadata.name')
    if [ -n "$users" ]; then
      echo "$volume: used by $ns/${users//$'\n'/, }, left alone" >&2
      return 1
    fi
    kubectl -n "$ns" get pvc "$pvc" -o json | clean >"$saved/$volume.pvc.json"
  fi
  if [ -n "$pv" ]; then
    kubectl get pv "$pv" -o json | clean >"$saved/$volume.pv.json"
    # With "Delete" the CSI provisioner asks Longhorn to delete the volume of
    # that name once more, and by then that is the restored one.
    kubectl patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null
  fi

  lh delete volumes.longhorn.io "$volume" --timeout=120s >/dev/null
  if [ -n "$pvc" ]; then
    kubectl -n "$ns" delete pvc "$pvc" --ignore-not-found --timeout=60s >/dev/null
  fi
  if [ -n "$pv" ]; then
    kubectl delete pv "$pv" --ignore-not-found --wait=false >/dev/null
    kubectl patch pv "$pv" -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    wait_for 60 gone pv "$pv"
  fi

  jq --arg url "$url" --arg replicas "${REPLICAS:-}" '{
      apiVersion, kind,
      metadata: {name: .metadata.name, namespace: .metadata.namespace, labels: .metadata.labels},
      spec: (.spec
        | .fromBackup = $url
        | .nodeID = "" | .engineNodeID = "" | .migrationNodeID = "" | .lastAttachedBy = ""
        | if $replicas != "" then .numberOfReplicas = ($replicas | tonumber) else . end)
    }' <<<"$old" | lh create -f - >/dev/null
  if ! wait_for 1800 restored "$volume"; then
    echo "$volume: restore from $backup did not finish, PV and PVC are in $saved" >&2
    return 1
  fi
  if [ -n "$pv" ]; then kubectl create -f "$saved/$volume.pv.json" >/dev/null; fi
  if [ -n "$pvc" ]; then
    kubectl create -f "$saved/$volume.pvc.json" >/dev/null
    kubectl -n "$ns" wait pvc "$pvc" --for=jsonpath='{.status.phase}'=Bound --timeout=60s >/dev/null
  fi
  echo "$volume: restored the backup of $created in $((SECONDS - start))s${pvc:+, bound to $ns/$pvc}"
}

if [ "${1:-}" = --all ]; then
  # shellcheck disable=SC2046 # volume names contain no whitespace
  set -- $(lh get volumes.longhorn.io -o json |
    jq -r '.items[] | select(.status.robustness == "faulted") | .metadata.name')
fi
[ $# -gt 0 ] || { echo "nothing to do" >&2; exit 1; }

request_sync
wait_for 120 target_synced || { echo "backup target not available" >&2; exit 1; }

failed=0
for volume in "$@"; do
  recover "$volume" || failed=1
done
exit $failed
