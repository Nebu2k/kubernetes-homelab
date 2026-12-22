#!/usr/bin/env bash
#
# Between the etcd restore and the registration of the first node: scales the
# workloads to zero and removes the nodes that no longer exist, with everything
# bound to them. Longhorn then knows that their replicas are gone and marks the
# volumes as faulted, which is what recover-volumes.sh works on. See ../RECOVERY.md.
#
# Refuses a cluster with more than one API server, that one is not freshly
# restored.

set -euo pipefail
cd "$(dirname "$0")"

# The lost control planes stay listed until their leases expire.
for _ in $(seq 12); do
  servers=$(kubectl -n default get endpointslices kubernetes \
    -o jsonpath='{.endpoints[*].addresses[*]}')
  [ "$(wc -w <<<"$servers")" -eq 1 ] && break
  sleep 5
done
if [ "$(wc -w <<<"$servers")" -ne 1 ]; then
  echo "refusing: more than one API server ($servers)" >&2
  exit 1
fi
if kubectl get node recovery >/dev/null 2>&1; then
  echo "refusing: the first node is registered already" >&2
  exit 1
fi

# FORCE: the volumes still carry the state of the snapshot, none is faulted yet.
FORCE=1 ../workloads.sh down

# The controller-manager catches up on every CronJob whose schedule has passed.
kubectl delete jobs -A --all --cascade=background --wait=false
kubectl delete nodes --all --wait=false
kubectl delete pods -A --all --force --grace-period=0 --wait=false >/dev/null 2>&1
for attachment in $(kubectl get volumeattachments -o name); do
  kubectl patch "$attachment" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  kubectl delete "$attachment" --wait=false --ignore-not-found >/dev/null
done

echo "nodes left: $(kubectl get nodes -o name | wc -l), attachments left: $(kubectl get volumeattachments -o name | wc -l)"
