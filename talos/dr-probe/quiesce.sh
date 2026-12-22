#!/usr/bin/env bash
#
# Puts a restored cluster to sleep before its first node registers, so that no
# pod of the restored state ever starts apart from the few the drill needs.
# Runs between the etcd restore and 3-register.yaml. DRILL ONLY: in a real
# recovery the workloads are supposed to come back.
#
# The controller-manager is already running at this point. It cannot start
# anything without a node, but it does queue up work: pods for the lost nodes and
# one Job for every CronJob whose schedule has passed. Hence the order below.

cd "$(dirname "$0")"
. ./lib.sh
assert_drill

# Password of the share on the helper that stands in for the NAS.
: "${DR_SMB_PASSWORD_FILE:?path to the password file of the helper share}"

KEEP_NAMESPACES="argocd default kube-node-lease kube-public kube-system longhorn-system"

if k get node dr-probe >/dev/null 2>&1; then
  echo "refusing: the drill node is registered already" >&2
  exit 1
fi

echo "== admission webhooks"
# No pod answers them, so they would reject every change to a CRD below.
# longhorn-manager recreates its own on start.
k delete validatingwebhookconfigurations,mutatingwebhookconfigurations --all

# Deletes custom resources whose controller no longer runs and cannot clear their
# finalizers. For Applications that also means: no cascade into the workloads.
drop() { # drop <resource> [kubectl options]
  local kind=$1 ns name
  shift
  k get "$kind" "$@" --no-headers -o custom-columns=:.metadata.namespace,:.metadata.name 2>/dev/null |
    while read -r ns name; do
      [ "$ns" = "<none>" ] && ns=default
      k -n "$ns" patch "$kind" "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
      k -n "$ns" delete "$kind" "$name" --wait=false --ignore-not-found
    done
}

echo "== CronJobs and Jobs"
k get cronjobs -A --no-headers -o custom-columns=:.metadata.namespace,:.metadata.name |
  while read -r ns name; do
    k -n "$ns" patch cronjob "$name" --type=merge -p '{"spec":{"suspend":true}}'
  done
k delete jobs -A --all --cascade=background --wait=false >/dev/null

echo "== Longhorn: no schedules, and the copy on the helper as the only backup target"
drop recurringjobs.longhorn.io -A
k -n longhorn-system create secret generic dr-probe-cifs --from-literal=CIFS_USERNAME=probe \
  --from-file=CIFS_PASSWORD="$DR_SMB_PASSWORD_FILE"
# The ConfigMap as well, longhorn-manager resets the target from it on start.
target=cifs://10.99.0.1/longhorn_backup
k -n longhorn-system patch backuptargets.longhorn.io default --type=merge \
  -p '{"spec":{"backupTargetURL":"'$target'","credentialSecret":"dr-probe-cifs"}}'
k -n longhorn-system patch configmap longhorn-default-resource --type=merge \
  -p '{"data":{"default-resource.yaml":"backup-target: '$target'\nbackup-target-credential-secret: dr-probe-cifs"}}'

echo "== tuppr plans, MetalLB pools, Talos API credentials, ArgoCD Applications"
drop talosupgrades.tuppr.home-operations.com -A
drop kubernetesupgrades.tuppr.home-operations.com -A
drop ipaddresspools.metallb.io -A
drop l2advertisements.metallb.io -A
drop serviceaccounts.talos.dev -A
drop applications.argoproj.io -A

echo "== workloads"
freeze() {
  local ns=$1 ds
  # The quota is the actual lock, admission enforces it for every new pod no
  # matter which controller creates it. Scaling down only keeps the events quiet.
  k -n "$ns" create quota dr-probe-freeze --hard=pods=0
  for ds in $(k -n "$ns" get daemonsets -o name); do
    k -n "$ns" patch "$ds" --type=merge \
      -p '{"spec":{"template":{"spec":{"nodeSelector":{"dr-probe":"never"}}}}}' >/dev/null 2>&1
  done
}
for ns in $(k get ns -o jsonpath='{.items[*].metadata.name}'); do
  case " $KEEP_NAMESPACES " in *" $ns "*) continue ;; esac
  freeze "$ns" &
done
wait
# FORCE: the volumes still carry the state of the snapshot, none is faulted yet.
KUBECONFIG=$DR_KUBECONFIG FORCE=1 ../workloads.sh down

echo "== lost nodes, their pods and attachments"
k delete nodes --all --wait=false
k delete pods -A --all --force --grace-period=0 --wait=false >/dev/null 2>&1
drop volumeattachments.storage.k8s.io >/dev/null

echo
echo "== what will start once a node registers"
k get deployments,statefulsets,daemonsets -A -o json | jq -r '
  .items[]
  | select(.kind == "DaemonSet" or .spec.replicas > 0)
  | select((.spec.template.spec.nodeSelector // {})["dr-probe"] != "never")
  | "\(.metadata.namespace)/\(.kind)/\(.metadata.name)"'
echo
echo "== must be empty"
k get cronjobs -A -o json | jq -r '.items[] | select(.spec.suspend != true) | .metadata.name'
left=$(k get jobs,applications.argoproj.io,recurringjobs.longhorn.io,talosupgrades.tuppr.home-operations.com,kubernetesupgrades.tuppr.home-operations.com,ipaddresspools.metallb.io,serviceaccounts.talos.dev,nodes -A -o name)
frozen=$(k get resourcequotas -A -o json | jq '[.items[] | select(.metadata.name == "dr-probe-freeze")] | length')
total=$(k get ns --no-headers | wc -l)
if [ -n "$left" ] || [ $((frozen + $(wc -w <<<"$KEEP_NAMESPACES"))) != $((total)) ]; then
  echo "$left"
  echo "NOT QUIET: $frozen of $((total)) namespaces frozen, do not register the node"
  exit 1
fi
echo "quiet, $frozen namespaces frozen. Next: 3-register.yaml"
