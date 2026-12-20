# macmini host files

Copies of what runs on the macmini outside the cluster. No ArgoCD Application
points here, they all point into `manifests/`. They are in the repo so a
reinstall does not have to rebuild them from memory; the running copy is the one
on the host.

| File | Belongs in |
| --- | --- |
| `plex-collector.sh`, `softwareupdate-collector.sh` | `/usr/local/bin/`, mode 755 |
| `com.speters.*.plist` | `~/Library/LaunchAgents/` |

Both write node_exporter textfile metrics into
`/usr/local/var/lib/node_exporter/textfile_collector/`. That directory only gets
read because `/usr/local/etc/node_exporter.args` carries
`--collector.textfile.directory=...`; brew's plist sources that file, so the
argument survives a `brew upgrade`.

```bash
launchctl bootstrap gui/501 ~/Library/LaunchAgents/com.speters.plex-collector.plist
launchctl kickstart -k gui/501/com.speters.plex-collector   # force a run
launchctl print gui/501/com.speters.plex-collector          # runs, last exit code
```

The alerts reading these metrics are in the `host-updates` group of
`manifests/kube-prometheus-stack/prometheus-rules.yaml`.

## Content cache

Apple content caching (System Settings > General > Sharing) also serves the
isolated guest VLANs, which takes four non-default settings. The plist belongs
to `_assetcache`, so write it as that user, not as root:

```bash
P=/Library/Preferences/com.apple.AssetCache.plist
sudo -u _assetcache defaults write $P LocalSubnetsOnly -bool false  # not only 192.168.2.0/24
sudo -u _assetcache defaults write $P Port -int 8484                # fixed, the UniFi rule needs it
sudo -u _assetcache defaults write $P LogClientIdentity -bool true  # client IPs in the log
sudo -u _assetcache defaults write $P CacheLimit -int 400000000000  # the SSD holds only the cache
sudo AssetCacheManagerUtil reloadSettings
```

The matching UniFi policy is `Apple Content Cache`: the guest VLANs to the IP
object `Macmini (Plex)`, TCP 8484. Check with `AssetCacheManagerUtil status`
and `/usr/bin/log show --info --predicate 'subsystem == "com.apple.AssetCache"'`.
Plain `log` is a zsh builtin on the macmini.
