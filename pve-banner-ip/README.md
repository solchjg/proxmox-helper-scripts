# pve-banner-ip

Keeps the address in the Proxmox VE console banner correct when the host's IP changes, whether it is static or comes from DHCP:

```
Welcome to the Proxmox Virtual Environment. Please use your web browser to
configure this server - connect to:

  https://192.168.1.50:8006/
```

Proxmox VE writes this banner once at boot, using whatever address the hostname has in `/etc/hosts`. The installer sets that address and nothing updates it, so after an address change the banner shows an old IP. This script updates `/etc/hosts` on each change and refreshes the banner, including a login prompt that is already on screen.

It can also [protect the DHCP setting](#keep-dhcp-after-gui-edits), which Proxmox VE drops when you edit the interface in the GUI. This is off by default.

## Requirements

- A Proxmox VE host, with root access. Do not run it inside a guest.
- For DHCP hosts, a working DHCP client (`dhclient` or `dhcpcd`). The script does not switch a static host to DHCP. A fresh Proxmox VE 9 install may have no working DHCP client for the host; if so, run `apt install isc-dhcp-client`.
- A standalone host. See [Limitations](#limitations).

## Install

Run as root on the host:

```bash
curl -fsSLO https://raw.githubusercontent.com/solchjg/proxmox-helper-scripts/main/pve-banner-ip/pve-banner-ip.sh
bash pve-banner-ip.sh
```

It shows the interface it will follow and asks before changing anything. Running it again is safe, and is also how you change an option or update to a newer version. Earlier choices are kept unless you pass a new one, except `--force`, which is needed each time.

## Usage

```
pve-banner-ip.sh [install|uninstall|status] [options]
```

| Option | Meaning |
| --- | --- |
| `-i`, `--interface IF` | Management interface to follow. Default: the one with the default route, usually `vmbr0` |
| `--keep-dhcp` | Put DHCP back if a network edit drops it. See [below](#keep-dhcp-after-gui-edits) |
| `--no-keep-dhcp` | Turn that protection off again |
| `-y`, `--yes` | Do not ask for confirmation |
| `--force` | Allow installation on a cluster member |
| `-h`, `--help` | Show help |

`status` shows the interface and its address, the address in the banner, whether the watchers are running, any open DHCP notice, and the most recent updates.

## Keep DHCP after GUI edits

The Proxmox VE GUI has no DHCP option for the host. When you edit an interface that uses DHCP, even just its comment, it is saved as static or, with the address left blank, as having no address at all. Turn on protection with:

```bash
bash pve-banner-ip.sh --keep-dhcp
```

The script then saves a copy of `/etc/network/interfaces` whenever the management interface works, and compares each edit with it. If the interface used DHCP before:

| The edit leaves the interface with | What happens |
| --- | --- |
| No IPv4 address | DHCP is put back, and a notice says so at the next root login |
| A static address | The static address stays, and a notice asks you to confirm it at the next root login |
| DHCP | Nothing; the saved copy is updated |

Answer a notice with one of these:

```bash
pve-dhcp-guard accept     # keep the current setting
pve-dhcp-guard restore    # switch from static back to DHCP
```

`restore` can change the host's address, so an SSH session may drop. If no lease arrives within 45 seconds, the static address comes back.

Good to know:

- Only the IPv4 setting of the management interface is changed. Other edits made at the same time are kept.
- A GUI edit is normally corrected within a few seconds, before you click **Apply Configuration**. If you apply sooner, or reboot, it is corrected right afterwards and the connection drops briefly.
- Edits made with `nano` or another editor are treated the same way. If the file changes while you have it open, reload it before saving again.
- If you remove the interface from the file altogether, nothing is put back.
- To run the interface without an IPv4 address on purpose, turn protection off first.

## How it works

1. The DHCP client gets a lease and runs the hook.
2. The hook runs `/usr/local/sbin/pve-banner-ip`, which ignores every interface except the chosen one.
3. If the address changed, the updater changes this host's entry in `/etc/hosts` and restarts `pvebanner.service`.
4. The service rewrites `/etc/issue`, and `agetty --reload` redraws the prompt.

Static addresses do not involve a DHCP client. For those, `pve-banner-ip.service` listens for address changes on the interface and runs the same updater. It also runs the updater at boot, before `pve-cluster` starts, and does the DHCP protection checks if they are on.

A systemd path unit also watches `/etc/hosts`, so the banner follows manual edits too.

If the interface has several IPv4 addresses, a DHCP address is preferred, then the one already in `/etc/hosts`, then the first.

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
| `/usr/local/sbin/pve-banner-ip-watch` | Watches for address and config changes |
| `/usr/local/lib/systemd/system/pve-banner-ip.service` | Runs the watcher |
| `/etc/default/pve-banner-ip` | Settings: interface, DHCP protection and cluster override |
| `/etc/dhcp/dhclient-exit-hooks.d/pve-banner-ip` | Hook for `dhclient`, if `/etc/dhcp` exists |
| `/usr/lib/dhcpcd/dhcpcd-hooks/99-pve-banner-ip` | Hook for `dhcpcd`, if installed |
| `/usr/local/lib/systemd/system/pvebanner.path` | Watches `/etc/hosts` |
| `/etc/systemd/system/pvebanner.service.d/pve-banner-ip.conf` | Lets the service run more than once and redraw the prompt |
| `/usr/local/sbin/pve-dhcp-guard` | DHCP protection, only with `--keep-dhcp` |
| `/etc/profile.d/pve-dhcp-guard.sh` | Shows notices at root login, only with `--keep-dhcp` |
| `/var/lib/pve-banner-ip/` | Backups, including `hosts.orig`, and the saved network config |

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
- **Main config file only:** DHCP protection covers `/etc/network/interfaces`, not files included from `interfaces.d`.

## Troubleshooting

```bash
bash pve-banner-ip.sh status        # current state and recent updates
journalctl -t pve-banner-ip         # every address change
systemctl status pve-banner-ip.service pvebanner.path pvebanner.service
/usr/local/sbin/pve-banner-ip       # update now, without waiting for a lease
```

If the address changes but nothing is logged, check that `/etc/default/pve-banner-ip` names the right interface.

### Recover from the console

If the host is unreachable after a network change, log in as root on the physical or IPMI console. Before DHCP protection changes a network file, it saves the previous version in `/var/lib/pve-banner-ip/` as `interfaces.before-repair` or `interfaces.before-restore`.

```bash
systemctl stop pve-banner-ip.service        # stop automatic changes
rm -f /etc/network/interfaces.new           # drop unapplied GUI edits
nano /etc/network/interfaces                # fix it, or copy a backup over it
ifreload -a
ip -4 addr show vmbr0                       # check the address
systemctl start pve-banner-ip.service
```

## Testing

On a real Proxmox VE host: one clean install, and the banner followed an IP change. This was before static address support and DHCP protection were added.

In an Ubuntu 24.04 sandbox, with systemd, `dhclient`, a DHCP server, upstream ifupdown2, Proxmox VE's own code for reading and writing the network config, and a stand-in for `pvebanner`: static and DHCP changes, GUI-style and in-place edits, applying before the check runs, reboots with edits pending, `accept`, `restore` with and without a DHCP server, upgrade and uninstall. `dhcpcd` lease changes were tested with the first version.
