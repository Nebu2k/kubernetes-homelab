# shellcheck shell=bash
# Sourced by the drill scripts, see ../RECOVERY.md.
#
# The restored cluster has the CAs, the credentials and even the kubeconfig
# context name of the real one. A plain "kubectl" would happily accept either,
# so nothing here runs without DR_KUBECONFIG and the check below.
set -euo pipefail

: "${DR_KUBECONFIG:?kubeconfig of the drill cluster, never the real one}"
unset KUBECONFIG

k() { kubectl --kubeconfig "$DR_KUBECONFIG" "$@"; }

# The API server publishes its own address in default/kubernetes. Only the drill
# node has one in 10.99.0.0/24.
# Right after a restore the lost control planes are still listed until their
# leases expire, hence the retries.
assert_drill() {
  local addresses
  for _ in $(seq 12); do
    addresses=$(k -n default get endpointslices kubernetes \
      -o jsonpath='{.endpoints[*].addresses[*]}')
    [ "$addresses" = "10.99.0.10" ] && return
    sleep 5
  done
  echo "refusing: API server at '$addresses' is not the drill node" >&2
  exit 1
}
