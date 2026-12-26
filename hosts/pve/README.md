# pve host files

Copies of what is configured by hand on the Proxmox host. The VMs and containers
on it are managed in the `homelab-terraform` repo.

| File | Belongs in |
| --- | --- |
| `cpu-power.conf` | `/etc/tmpfiles.d/`, mode 644 |

## CPU power

The Proxmox kernel starts with the `performance` governor. `cpu-power.conf`
switches `amd-pstate-epp` to `powersave` with `balance_performance`, which takes
the CPU package from about 14 W to 10 W at the usual load. The more frugal EPP
levels save next to nothing on top.

```bash
systemd-tmpfiles --create /etc/tmpfiles.d/cpu-power.conf   # apply without a reboot
cat /sys/devices/system/cpu/cpu0/cpufreq/{scaling_governor,energy_performance_preference}
```
