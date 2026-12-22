# Recovery: the whole cluster from git and backups

For the case that the cluster is gone: all control planes lost, or two of three
for good, so that etcd has no quorum left. If one node is lost, this is the wrong
document, see "Eine Node aufnehmen oder tauschen" in [README.md](README.md).

What comes back: every Kubernetes object from the last etcd snapshot (daily, 00:00
to 00:40 UTC) and every volume from the last Longhorn backup (daily, 02:00 UTC).
Up to 24 hours of data are lost.

**Before wiping anything:** a machine whose `/var/lib/longhorn` survived holds
newer data than any backup. Leave it switched off until the volumes are back.

## What has been proven

Drilled twice on 2026-12-22 on a throwaway VM, see [the drill](#the-drill). Steps
marked *not drilled* follow from the Longhorn source and the docs, nobody has run
them yet.

| Step | Time | Drilled |
| --- | --- | --- |
| Clone three repos, link, generate the machine configs | 5 s | yes |
| VM on pve from Terraform | 40 s | yes, with the drill VM |
| Machine config until the node answers | 6 s | yes |
| etcd restore | 6 to 14 s | yes |
| Kubernetes API answers | 30 s | yes |
| Workloads to zero, old nodes gone | 60 s | yes, as part of `quiesce.sh` |
| Node registers, Longhorn is up | 50 s | yes |
| Longhorn gives up on the old replicas | 90 s | yes |
| Restore per volume | 17 to 25 s | yes, volumes of up to 5 GiB |
| Workload is back up | 60 s | yes, Mealie |
| Getting the age key and the snapshot by hand | 5 min | yes, with the logins at hand |
| All volumes in one run (`--all`), the other two nodes | open | **no** |

The evidence: all sealing keys identical to production, Mealie with the same row
count in all 70 tables and identical recipes, 3.1 million TeslaMate positions with
identical sums, and ArgoCD built Mealie from git with its SealedSecrets decrypted.

## What it takes

| What | Where | Without it |
| --- | --- | --- |
| age key | password manager | nothing works: no Talos secrets, no etcd decryption |
| AWS admin login | Identity Center portal | no etcd snapshot, so no sealing keys |
| GitHub login | password manager | one of the three repos is private |
| NAS with the share `longhorn_backup` | on the LAN | only the application dumps in S3 are left |
| SSH key for pve | password manager | Terraform cannot build the VM, the Proxmox web UI can |

Tools: `brew install talosctl kubernetes-cli sops age jq kustomize terraform awscli`

## Recovery

### 1. Workstation

```bash
git clone https://github.com/Nebu2k/homelab-private.git
git clone https://github.com/Nebu2k/kubernetes-homelab.git
git clone https://github.com/Nebu2k/homelab-terraform.git
./homelab-private/link.sh
```

The age key goes to `~/.config/sops/age/keys.txt`, only the line that starts with
`AGE-SECRET-KEY-1`. A password manager may join the lines of the original file.
The result starts with `#`, and sops then sees a comment and no key.

```bash
cd kubernetes-homelab
age-keygen -y ~/.config/sops/age/keys.txt; grep age1 talos/.sops.yaml   # must match
make talos-config
```

Everything below runs in `talos/`, in one shell:

```bash
cd talos
export TALOSCONFIG=$PWD/clusterconfig/talosconfig KUBECONFIG=$PWD/clusterconfig/kubeconfig
```

### 2. etcd snapshot

Bucket `homelab-etcd-snapshots-elmstreet79`, objects `etcd-snapshot-<node>-<unix
time>`, about 105 MB. Take the newest, no matter from which node. The way that
works without any setup is the S3 console in the browser, signed in as admin.

The profile `homelab` lists the bucket but may not read from it. With the CLI,
check `aws sts get-caller-identity` first: without the admin variables the CLI
silently falls back to whatever is in `~/.aws/credentials` and answers 403.

### 3. The first node

**It gets the name `recovery`, never the old name of a wiped machine.** The etcd
snapshot remembers which replica lived on which node. If a node with that name
comes back with an empty disk, Longhorn starts its replicas in an empty directory:
every volume is healthy and blank, the applications initialise themselves from
scratch, and the next backup run stores the result.

```bash
talosctl machineconfig patch clusterconfig/homelab-talos-cp-1.yaml \
  --patch @recovery/1-first-node.yaml -o clusterconfig/recovery-1.yaml
talosctl machineconfig patch clusterconfig/recovery-1.yaml \
  --patch @recovery/2-register.yaml -o clusterconfig/recovery-2.yaml
```

With pve alive, the VM is the fastest first node. Set `agent.enabled` in
`vm-talos.tf` to `false` for the rebuild, the reason is in the comment there.
Without pve, take `homelab-prodesk.yaml` as the base and boot the machine from the
`metal` image of its schematic (README, "Image"). *Not drilled on metal.*

```bash
cd ../../homelab-terraform/proxmox
aws sso login --profile homelab && terraform init
terraform apply -replace='proxmox_virtual_environment_vm.talos["talos-cp-1"]'
cd -
```

The console of the VM shows its DHCP address. After this command the node has its
regular one:

```bash
talosctl apply-config --insecure -n <dhcp-ip> --file clusterconfig/recovery-1.yaml
```

### 4. etcd restore

Once, on this node only:

```bash
talosctl -e 192.168.2.20 -n 192.168.2.20 bootstrap --recover-from=<snapshot file>
talosctl -e 192.168.2.20 -n 192.168.2.20 etcd members      # exactly one: recovery
talosctl -e 192.168.2.20 -n 192.168.2.20 kubeconfig clusterconfig/kubeconfig --merge=false
kubectl get nodes                                          # still the old ones
```

The sealing keys are the actual reason for the snapshot, no other backup has them:

```bash
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key
```

### 5. Forget the old nodes

```bash
recovery/forget-nodes.sh
```

Scales the workloads to zero, ArgoCD included, and deletes the old Node objects.
Only then does Longhorn know that their replicas are gone.

### 6. Register the node

```bash
talosctl -e 192.168.2.20 -n 192.168.2.20 apply-config --file clusterconfig/recovery-2.yaml
kubectl wait node/recovery --for=create --timeout=60s
kubectl wait node/recovery --for=condition=Ready --timeout=120s
kubectl -n longhorn-system patch nodes.longhorn.io recovery --type=merge \
  -p '{"spec":{"tags":["storage"]}}'
```

Without the tag no volume finds a disk. The webhook refuses the patch while the
disk is still being set up, repeat it until it goes through. Then wait until
every volume is `detached` and `faulted`, about 90 seconds:

```bash
kubectl -n longhorn-system get volumes.longhorn.io
```

**Stop if a volume says `healthy`.** That is the blank volume from step 3.

### 7. Volumes

```bash
REPLICAS=1 ./recover-volumes.sh --all
```

It prints the date of each backup, which has to be last night. Start with single
names instead of `--all` to get something important back first.

Volumes of the StorageClass `longhorn-nobackup` are reported as `no backup on the
target`. They hold metrics and logs and start empty: delete their PVCs, the
workloads create new ones. *Not drilled.*

```bash
kubectl -n longhorn-system get volumes.longhorn.io -o json | jq -r '.items[]
  | select(.status.robustness == "faulted") | .status.kubernetesStatus
  | "kubectl -n \(.namespace) delete pvc \(.pvcName)"'
```

### 8. Workloads

```bash
./workloads.sh up
```

ArgoCD comes up with the rest and brings everything to the state in git.
`readsb` and `tuppr` are bound to `talos-cp-1` and stay Pending until it is back.

### 9. Check

```bash
kubectl get applications -n argocd                    # Synced, Healthy
kubectl get sealedsecrets -A                          # all Synced=True
kubectl -n longhorn-system get volumes.longhorn.io    # attached or detached, none faulted
kubectl get pods -A | grep -vE 'Running|Completed'
```

Then open the applications and look at the data. A green cluster is no proof, an
empty database is healthy as well.

### 10. The other nodes

*Not drilled.* Before a wiped machine joins under its old name, remove what
Longhorn remembers about it. The recorded disk UUID no longer matches the new
disk, which would stay not ready. ArgoCD creates the object again from
`manifests/longhorn/node-config.yaml`.

```bash
kubectl -n longhorn-system patch nodes.longhorn.io <node> --type=merge \
  -p '{"spec":{"allowScheduling":false}}'
kubectl -n longhorn-system delete nodes.longhorn.io <node>
```

Join `prodesk` and `raspi5` as described in the README, then give the volumes
their second replica back:

```bash
for v in $(kubectl -n longhorn-system get volumes.longhorn.io -o name); do
  kubectl -n longhorn-system patch "$v" --type=merge -p '{"spec":{"numberOfReplicas":2}}'
done
```

Once all of them are healthy with two replicas, `recovery` leaves the cluster like
any other node and comes back as `talos-cp-1` with its regular config.

## Why the scripts do what they do

Each of these cost data or time in the drill:

- **Longhorn deletes PV and PVC together with a volume**, and with the reclaim
  policy `Delete` the CSI provisioner then deletes the volume of the same name
  again, which by now is the restored one. A minute after the restore had
  reported success, the volume was gone. `recover-volumes.sh` sets `Retain` first.
- **The snapshot does not know the last backups.** It is older than they are, and
  without a sync of the backup target the restore silently uses the ones from the
  day before.
- **A PVC created with `volumeName`** breaks every later ArgoCD sync, git does not
  have the field and the spec is immutable.
- **`cluster.controlPlane.endpoint` stays `https://192.168.2.29:6443`.** The issuer
  of every restored ServiceAccount token derives from it.
- **DNS:** the nodes ask the two Blocky instances. One runs in the cluster, the
  other one on pve. With both gone no image can be pulled, hence `1.1.1.1` in
  `recovery/1-first-node.yaml`.

## The drill

Same path on a VM that cannot reach anything real. **The restored cluster believes
it is the real one:** it has the credentials for DNS, S3, the NAS and Telegram, and
the CAs of the production nodes. Three layers keep it apart:

1. **Network:** a bridge without uplink. The only neighbour is a container that
   does not forward, with an allowlist proxy for image pulls and a share that
   stands in for the NAS. `isolation-test.sh` proves it, with 28 checks.
2. **Config:** `1-detach.yaml` removes the VIP and the public discovery service,
   `2-attach.yaml` gives the node a name and addresses of its own.
3. **State:** the node registers only after `quiesce.sh` has silenced the restored
   state.

The kubeconfig of the drill has the same CA and context name as the real one. The
drill scripts therefore only take `DR_KUBECONFIG` and check the address of the API
server. **Never merge it into `~/.kube/config`.**

Run it between 05:00 and 24:00, outside the backup window. pve needs 6 GB of free
memory. The scripts need `ssh pve`, so load the key into the agent first.

```bash
mkdir -m 700 ~/dr-probe && cd ~/dr-probe        # clones, keys, snapshot, all deleted later
# steps 1 and 2 of the recovery, in here; the snapshot as ./etcd.snapshot
export DR=$PWD REPO=$PWD/kubernetes-homelab/talos
export DR_KUBECONFIG=$DR/kubeconfig DR_SMB_PASSWORD_FILE=$DR/smb.pass

# VM and helper; the output ends with "helper ready on <ip>"
(cd homelab-terraform/proxmox && terraform init && terraform apply -var dr_probe=true)
ssh pve bash -s < $REPO/dr-probe/isolation-test.sh      # must end with "isolated, 28 checks"
ssh -f -N -o ExitOnForwardFailure=yes -L 127.0.0.1:50000:<helper ip>:50000 \
  -L 127.0.0.1:6443:<helper ip>:6443 pve

# machine configs
cd $REPO/clusterconfig
talosctl machineconfig patch homelab-talos-cp-1.yaml --patch @../dr-probe/1-detach.yaml -o a.yaml
talosctl machineconfig patch a.yaml --patch @../dr-probe/2-attach.yaml -o dr-probe-1.yaml
talosctl machineconfig patch dr-probe-1.yaml --patch @../dr-probe/3-register.yaml -o dr-probe-2.yaml
cp talosconfig $DR/talosconfig && cd $DR && export TALOSCONFIG=$DR/talosconfig
talosctl config endpoint 127.0.0.1 && talosctl config node 10.99.0.10

# restore; maintenance mode does not proxy, hence the other -n for the first call
talosctl apply-config --insecure -n 127.0.0.1 --file $REPO/clusterconfig/dr-probe-1.yaml
talosctl bootstrap --recover-from=etcd.snapshot
talosctl kubeconfig $DR_KUBECONFIG --merge=false
kubectl --kubeconfig $DR_KUBECONFIG config set-cluster homelab --server=https://127.0.0.1:6443

# password of the share, backups of the volumes to be tested, silence, register
(umask 077; openssl rand -hex 16 | tr -d '\n' > smb.pass)
(cat smb.pass; echo; cat smb.pass; echo) | ssh pve 'pct exec 901 -- smbpasswd -s -a probe'
$REPO/dr-probe/copy-backups.sh mealie-data mealie-postgresql-data
$REPO/dr-probe/quiesce.sh                               # must end with "quiet"
talosctl apply-config --file $REPO/clusterconfig/dr-probe-2.yaml
```

From here on it is step 6 with the node name `dr-probe`, and step 7 with volume
names and `KUBECONFIG=$DR_KUBECONFIG`. Then one of two ways to bring Mealie back:

```bash
k() { kubectl --kubeconfig "$DR_KUBECONFIG" "$@"; }
k -n mealie delete quota dr-probe-freeze

# a) the restored state, as in a real recovery
KUBECONFIG=$DR_KUBECONFIG $REPO/workloads.sh up mealie

# b) from git, through ArgoCD
k -n argocd set env deploy/argocd-repo-server HTTPS_PROXY=http://10.99.0.1:3128 \
  NO_PROXY=argocd-redis,.svc,.cluster.local,10.42.0.0/16,10.43.0.0/16
k -n argocd scale deploy/argocd-redis deploy/argocd-repo-server --replicas=1
k -n argocd scale sts/argocd-application-controller --replicas=1
kustomize build --load-restrictor LoadRestrictionsNone $REPO/dr-probe/apps | k apply -f -
```

Compare rows and content with production, not just pod states. An image that does
not pull is usually a new CDN host, `/var/log/tinyproxy/tinyproxy.log` on the
helper names it and `homelab-terraform/proxmox/dr-probe/allowlist` takes it.

**Tear down.** The plan must destroy exactly four resources, all named `dr_probe`:

```bash
(cd $DR/homelab-terraform/proxmox && terraform apply)
pkill -f 127.0.0.1:50000:
rm -rf ~/dr-probe                                       # CAs, age key, snapshot
```

## Not covered

- Reinstalling `prodesk` and `raspi5` on metal and joining them to a restored
  cluster.
- `recover-volumes.sh --all` in one run. The largest volume with a backup is Home
  Assistant, about 4 GB of data.
- A loss that includes the NAS. Then the dumps in S3 are left for Home Assistant,
  Paperless, TeslaMate and Mealie, and the volumes start empty.
- A loss of the age key. Then the etcd snapshots are unreadable, and every
  SealedSecret has to be created again.
