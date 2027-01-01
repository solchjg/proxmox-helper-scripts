# CLAUDE.md

Small, self-contained scripts for Proxmox VE hosts, one folder each with its own README (installation, usage, removal). The root README's table lists them.

## Rules

- The scripts run as root on a live Proxmox VE host. They show what they will change and ask first, are safe to run again, and can be uninstalled.
- Never run them on a real host without the user's yes. Anything that touches `/etc/network/interfaces` or `/etc/hosts` can cut off access: the user does those tests, with the console open.
- Each script stays one file that works when downloaded alone.
- When behaviour changes, update that folder's README in the same change.
- This repository is public: example addresses only.

## Checks

There is no CI.

```bash
for f in */*.sh; do bash -n "$f"; done
shellcheck */*.sh
```
