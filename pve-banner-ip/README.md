# pve-banner-ip

Keeps the address in the Proxmox VE console banner correct when the host's IP comes from DHCP:

```
Welcome to the Proxmox Virtual Environment. Please use your web browser to
configure this server - connect to:

  https://192.168.1.50:8006/
```

Proxmox VE writes this banner once at boot, using whatever address the hostname has in `/etc/hosts`. The installer sets that address and nothing updates it, so after a DHCP change the banner shows an old IP. This script updates `/etc/hosts` on each address change and refreshes the banner, including a login prompt that is already on screen.

## Requirements

- A Proxmox VE host, with root access. Do not run it inside a guest.
- A management interface that already uses DHCP (`iface vmbr0 inet dhcp` in `/etc/network/interfaces`). The script does not switch a static host to DHCP.
- `dhclient` or `dhcpcd`. A fresh Proxmox VE 9 install may have no working DHCP client for the host; if so, run `apt install isc-dhcp-client`.
- A standalone host. See [Limitations](#limitations).

## Install

Run as root on the host:

```bash
curl -fsSLO https://raw.githubusercontent.com/solchjg/proxmox-helper-scripts/main/pve-banner-ip/pve-banner-ip.sh
bash pve-banner-ip.sh
```

It shows the interface it will follow and asks before changing anything. Running it again is safe, and is also how you change the interface or update to a newer version.

## Usage

```
pve-banner-ip.sh [install|uninstall|status] [options]
```

| Option | Meaning |
| --- | --- |
| `-i`, `--interface IF` | Management interface to follow. Default: the one with the default route, usually `vmbr0` |
| `-y`, `--yes` | Do not ask for confirmation |
| `--force` | Allow installation on a cluster member |
| `-h`, `--help` | Show help |

`status` shows the interface and its address, the address in the banner, and the most recent updates.

## How it works

1. The DHCP client gets a lease and runs the hook.
2. The hook runs `/usr/local/sbin/pve-banner-ip`, which ignores every interface except the chosen one.
3. If the address changed, the updater changes this host's entry in `/etc/hosts` and restarts `pvebanner.service`.
4. The service rewrites `/etc/issue`, and `agetty --reload` redraws the prompt.

A systemd path unit also watches `/etc/hosts`, so the banner follows manual edits too.

### Changes to `/etc/hosts`

- Names are matched as whole words. On a host called `pve`, entries for `pve2` or `pve-nas` are not touched.
- The first IPv4 entry for this host gets the new address. Its aliases and comment are kept.
- The hostname is removed from any other IPv4 entry, including `127.0.1.1`, because duplicates make the lookup ambiguous.
- If there is no entry for this host, one is added.
- If the address is unchanged, the file is not rewritten.

### Installed files

| Path | Purpose |
| --- | --- |
| `/usr/local/sbin/pve-banner-ip` | Updater |
| `/etc/default/pve-banner-ip` | Settings: interface and cluster override |
| `/etc/dhcp/dhclient-exit-hooks.d/pve-banner-ip` | Hook for `dhclient`, if `/etc/dhcp` exists |
| `/usr/lib/dhcpcd/dhcpcd-hooks/99-pve-banner-ip` | Hook for `dhcpcd`, if installed |
| `/usr/local/lib/systemd/system/pvebanner.path` | Watches `/etc/hosts` |
| `/etc/systemd/system/pvebanner.service.d/pve-banner-ip.conf` | Lets the service run more than once and redraw the prompt |
| `/var/lib/pve-banner-ip/` | Backups, including `hosts.orig` |

An existing `/etc/dhcp/dhclient-exit-hooks.d/update-pve-hosts` hook is moved to the backup folder, because both would edit `/etc/hosts`.

## Uninstall

```bash
bash pve-banner-ip.sh uninstall
```

This removes everything above except the backups. `/etc/hosts` keeps its current contents. To restore the original:

```bash
cp /var/lib/pve-banner-ip/hosts.orig /etc/hosts
systemctl restart pvebanner.service
```

## Limitations

- **Clusters:** installation is refused on a cluster member, because corosync and the other nodes expect fixed addresses. Use a static IP or a DHCP reservation there. If the host joins a cluster later, updates stop unless it was installed with `--force`.
- **IPv4 only:** IPv6 entries are left alone. If the hostname also has an IPv6 entry, the banner may show that address instead.
- **DHCP only:** changing a static IP in the web interface does not trigger an update. Run `/usr/local/sbin/pve-banner-ip` afterwards.

## Troubleshooting

```bash
bash pve-banner-ip.sh status        # current state and recent updates
journalctl -t pve-banner-ip         # every address change
systemctl status pvebanner.path pvebanner.service
/usr/local/sbin/pve-banner-ip       # update now, without waiting for a lease
```

If the address changes but nothing is logged, check that the interface in `/etc/default/pve-banner-ip` is the one that uses DHCP.

## Testing

Tested in an Ubuntu 24.04 sandbox with systemd, real `dhclient` and `dhcpcd` lease changes, and a stand-in for `pvebanner`. Also installed once on a real Proxmox VE host without errors, with one basic test passing; wider testing on real hosts is still limited.
