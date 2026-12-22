#!/usr/bin/env bash
#
# Proves that nothing on the drill bridge reaches the real homelab. Runs BEFORE
# the etcd snapshot goes onto the VM, from a network namespace on the Proxmox
# host that sits on the same bridge as the VM: a Talos node has no shell.
#
#   ssh pve bash -s < isolation-test.sh

set -uo pipefail
bridge=vmbr9 ns=dr-probe-test results=$(mktemp)

cleanup() { ip netns del $ns 2>/dev/null; ip link del drtest0 2>/dev/null; }
trap cleanup EXIT
cleanup
ip netns add $ns
ip link add drtest0 type veth peer name eth0 netns $ns
ip link set drtest0 master $bridge up
ip -n $ns addr add 10.99.0.50/24 dev eth0
ip -n $ns link set lo up
ip -n $ns link set eth0 up
ip -n $ns route add default via 10.99.0.1
sleep 2

in_ns() { ip netns exec $ns "$@"; }
expect() { # expect <blocked|open> <label> <command...>, all of them in parallel
  local want=$1 label=$2 got=blocked
  shift 2
  {
    "$@" >/dev/null 2>&1 && got=open
    if [ "$got" = "$want" ]; then echo "ok    $label: $got"; else
      echo "FAIL  $label: $got, expected $want"
    fi >>"$results"
  } &
}
tcp() { in_ns timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2"; }
# Any HTTP answer from the far side counts as reachable. A refusal by the proxy
# makes curl fail before that.
proxied() { in_ns curl -s -o /dev/null --max-time 15 -x http://10.99.0.1:3128 "$1"; }

# The allowed hosts first: a proxy that is down blocks everything and would make
# every "blocked" below meaningless.
for url in https://ghcr.io https://registry.k8s.io https://github.com; do
  expect open "proxy to ${url#https://}" proxied "$url"
done
expect open "share on the helper" tcp 10.99.0.1 445

for target in "gateway 192.168.2.1 443" "NAS 192.168.2.6 445" "pve 192.168.2.8 8006" \
  "talos-cp-1 192.168.2.20 6443" "raspi5 192.168.2.22 50000" "prodesk 192.168.2.23 2379" \
  "VIP 192.168.2.29 6443" "Traefik 192.168.2.250 443" "Blocky 192.168.2.253 53" \
  "Blocky LXC 192.168.2.254 53" "internet 1.1.1.1 443"; do
  port=${target##* } rest=${target% *}
  expect blocked "${rest% *} (${rest##* }:$port)" tcp "${rest##* }" "$port"
done
expect blocked "ping gateway" in_ns ping -c1 -W2 192.168.2.1
expect blocked "helper ssh" tcp 10.99.0.1 22

for url in https://homelab-etcd-snapshots-elmstreet79.s3.eu-central-1.amazonaws.com \
  https://s3.eu-central-1.amazonaws.com https://api.cloudflare.com \
  https://acme-v02.api.letsencrypt.org https://api.telegram.org \
  https://sns.eu-central-1.amazonaws.com https://api.github.com \
  https://discovery.talos.dev https://homeassistant.elmstreet79.de \
  https://192.168.2.6 https://192.168.2.29:6443; do
  expect blocked "proxy to ${url#https://}" proxied "$url"
done

wait
sort "$results"
# The count catches a check that died without a verdict.
if grep -q FAIL "$results" || [ "$(wc -l <"$results")" != 28 ]; then
  echo "NOT ISOLATED, stop here"
  exit 1
fi
echo "isolated, $(wc -l <"$results") checks"
