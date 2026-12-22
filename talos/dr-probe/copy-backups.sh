#!/usr/bin/env bash
#
# Copies the Longhorn backups of the given volumes from the NAS to the helper,
# where the drill cluster restores them from. DRILL ONLY.
#
#   ./copy-backups.sh mealie-data mealie-postgresql-data
#
# The NAS is mounted read-only on pve and only for the time of the copy. The
# credentials come from the restored cluster and pass through a tmpfs.

cd "$(dirname "$0")"
. ./lib.sh
assert_drill
[ $# -gt 0 ] || { echo "which volumes?" >&2; exit 1; }

k -n longhorn-system get secret longhorn-nas-cifs-secret -o json |
  jq -r '.data | map_values(@base64d) | "username=\(.CIFS_USERNAME)\npassword=\(.CIFS_PASSWORD)"' |
  ssh pve 'umask 077; cat > /run/dr-nas.cred'

ssh pve bash -s -- "$@" <<'REMOTE'
set -euo pipefail
nas=/run/dr-nas
trap 'cd /; umount $nas 2>/dev/null; rmdir $nas 2>/dev/null; rm -f /run/dr-nas.cred' EXIT
mkdir -p $nas
mount -t cifs -o ro,vers=3.0,credentials=/run/dr-nas.cred //192.168.2.6/longhorn_backup $nas
rm -f /run/dr-nas.cred
cd $nas

copy() {
  local dir=$1 source target
  tar cf - "$dir" | pct exec 901 -- tar xf - -C /srv/longhorn_backup
  source=$(find "$dir" -type f | wc -l)
  target=$(pct exec 901 -- find "/srv/longhorn_backup/$dir" -type f | wc -l)
  echo "${dir##*/}: $source files on the NAS, $target copied"
  [ "$source" = "$target" ]
}

pids=
for volume in "$@"; do
  dir=$(find backupstore/volumes -mindepth 3 -maxdepth 3 -type d -name "$volume")
  [ -n "$dir" ] || { echo "$volume: no backup on the NAS" >&2; exit 1; }
  copy "$dir" &
  pids="$pids $!"
done
for pid in $pids; do wait "$pid"; done
pct exec 901 -- chown -R probe:probe /srv/longhorn_backup
REMOTE
