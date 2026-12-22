#!/usr/bin/env bash
#
# Scales every Deployment and StatefulSet to zero and back again, for the time in
# which recover-volumes.sh replaces their volumes. See RECOVERY.md.
#
#   ./workloads.sh down [namespace...]
#   ./workloads.sh up [namespace...]
#
# Without a namespace all of them except kube-system and longhorn-system, which
# the restore itself needs. The replica count is kept in an annotation. ArgoCD
# goes down with the rest, its selfHeal would undo this within seconds.
#
# "down" refuses a cluster without a faulted Longhorn volume, that one is healthy
# and does not need this. FORCE=1 overrides it.

set -euo pipefail

direction=${1:-} mark=recovery.elmstreet79.de/replicas
[ "$direction" = down ] || [ "$direction" = up ] || { sed -n '3,15p' "$0"; exit 1; }
shift
if [ "$direction" = down ] && [ "${FORCE:-}" != 1 ] &&
  ! kubectl -n longhorn-system get volumes.longhorn.io -o json |
  jq -e 'any(.items[]; .status.robustness == "faulted")' >/dev/null; then
  echo "refusing: no faulted Longhorn volume, this cluster looks healthy" >&2
  exit 1
fi
if [ $# = 0 ]; then
  # shellcheck disable=SC2046 # namespaces contain no whitespace
  set -- $(kubectl get ns -o json | jq -r '.items[].metadata.name
    | select(. != "kube-system" and . != "longhorn-system")')
fi

scale() { # scale <namespace> <kind>
  local ns=$1 kind=$2 name replicas kept
  kubectl -n "$ns" get "$kind" -o json |
    jq -r --arg mark "$mark" '.items[]
      | [.metadata.name, .spec.replicas, .metadata.annotations[$mark] // "-"] | @tsv' |
    while read -r name replicas kept; do
      if [ "$direction" = down ] && [ "$replicas" != 0 ]; then
        kubectl -n "$ns" annotate "$kind" "$name" "$mark=$replicas" --overwrite >/dev/null
        kubectl -n "$ns" scale "$kind" "$name" --replicas=0 >/dev/null
        echo "$ns/$name: $replicas -> 0"
      elif [ "$direction" = up ] && [ "$kept" != - ]; then
        kubectl -n "$ns" scale "$kind" "$name" --replicas="$kept" >/dev/null
        kubectl -n "$ns" annotate "$kind" "$name" "$mark-" >/dev/null
        echo "$ns/$name: $replicas -> $kept"
      fi
    done
}

# Deployments before StatefulSets: operators would scale theirs up again.
failed=0
for kind in deployments statefulsets; do
  pids=
  for ns in "$@"; do
    scale "$ns" "$kind" &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid" || failed=1; done
done
exit $failed
