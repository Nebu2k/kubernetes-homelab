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

KEEP_NAMESPACES="argocd default kube-node-lease kube-public kube-system longhorn-system"

if k get node dr-probe >/dev/null 2>&1; then
  echo "refusing: the drill node is registered already" >&2
  exit 1
fi

echo "== admission webhooks"
# No pod answers them, so they would reject every change to a CRD below.
# longhorn-manager recreates its own on start.
k delete validatingwebhookconfigurations,mutatingwebhookconfigurations --all

echo "== CronJobs and Jobs"
k get cronjobs -A --no-headers -o custom-columns=:.metadata.namespace,:.metadata.name |
  while read -r ns name; do
    k -n "$ns" patch cronjob "$name" --type=merge -p '{"spec":{"suspend":true}}'
  done
k delete jobs -A --all --cascade=background --wait=false >/dev/null

echo "== Longhorn schedules, tuppr plans, MetalLB pools"
k -n longhorn-system delete recurringjobs.longhorn.io --all
k delete talosupgrades.tuppr.home-operations.com,kubernetesupgrades.tuppr.home-operations.com \
  -A --all --wait=false
k -n metallb-system delete ipaddresspools.metallb.io,l2advertisements.metallb.io --all --wait=false
# Talos stops issuing API credentials for the etcd backup and for tuppr.
k delete serviceaccounts.talos.dev -A --all --wait=false

echo "== ArgoCD Applications"
# Finalizers first: without them the deletion does not cascade into the
# workloads, and no controller is running that could remove them.
for app in $(k -n argocd get applications.argoproj.io -o name); do
  k -n argocd patch "$app" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  k -n argocd delete "$app"
done

echo "== workloads"
for ns in $(k get ns -o jsonpath='{.items[*].metadata.name}'); do
  case " $KEEP_NAMESPACES " in *" $ns "*) continue ;; esac
  # The quota is the actual lock, admission enforces it for every new pod no
  # matter which controller creates it. Scaling down only keeps the events quiet.
  k -n "$ns" create quota dr-probe-freeze --hard=pods=0
  k -n "$ns" scale deployments,statefulsets --all --replicas=0 >/dev/null 2>&1 || true
  for ds in $(k -n "$ns" get daemonsets -o name); do
    k -n "$ns" patch "$ds" --type=merge \
      -p '{"spec":{"template":{"spec":{"nodeSelector":{"dr-probe":"never"}}}}}' >/dev/null
  done
done
# Started again by the drill, after the Applications it is meant to see exist.
k -n argocd scale deployments,statefulsets --all --replicas=0

echo "== lost nodes, their pods and attachments"
k delete nodes --all --wait=false
k delete pods -A --all --force --grace-period=0 --wait=false >/dev/null 2>&1
for va in $(k get volumeattachments -o name); do
  k patch "$va" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  k delete "$va" --wait=false >/dev/null
done

echo
echo "== what will start once a node registers"
k get deployments,statefulsets,daemonsets -A -o json | jq -r '
  .items[]
  | select(.kind == "DaemonSet" or .spec.replicas > 0)
  | select((.spec.template.spec.nodeSelector // {})["dr-probe"] != "never")
  | "\(.metadata.namespace)/\(.kind)/\(.metadata.name)"'
echo "== must all be empty"
k get cronjobs -A -o json | jq -r '.items[] | select(.spec.suspend != true) | .metadata.name'
k get jobs,applications.argoproj.io,recurringjobs.longhorn.io,talosupgrades.tuppr.home-operations.com,kubernetesupgrades.tuppr.home-operations.com -A -o name
