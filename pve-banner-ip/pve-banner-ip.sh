#!/usr/bin/env bash
#
# Proxmox VE helper script: keep the console welcome banner's IP address current.
#
#   bash pve-banner-ip.sh [install|uninstall|status] [options]
#
# Options:
#   -i, --interface IF   management interface (default: the one with the default route)
#   -y, --yes            do not ask for confirmation
#       --force          allow installation on a cluster member (see below)
#   -h, --help           show this help
#
# What it does: when the host gets a new DHCP address, a DHCP client hook
# updates this host's own entry in /etc/hosts, then regenerates /etc/issue with
# pvebanner and redraws the login prompt. Manual edits to /etc/hosts refresh the
# banner too.
#
# How the pieces fit together:
#
#   DHCP client gets a lease
#     -> hook (dhclient or dhcpcd) runs /usr/local/sbin/pve-banner-ip
#        -> /etc/hosts is updated, only if the address changed
#           -> pvebanner.service rewrites /etc/issue
#              -> agetty --reload redraws the prompt on the console
#
#   /etc/hosts edited by hand
#     -> pvebanner.path notices -> pvebanner.service, as above
#
# /etc/hosts is the file to change because pvebanner does not look at the
# network interfaces: it prints whatever address the hostname resolves to.
#
# Cluster members are refused by default: corosync and the other nodes need
# fixed addresses, so give those hosts a static IP or a DHCP reservation.
#
# SPDX-License-Identifier: MIT

set -euo pipefail

# --- Files this script manages ------------------------------------------------

NAME=pve-banner-ip
UPDATER=/usr/local/sbin/$NAME
# Holds the interface name chosen at install time; the updater reads it.
CONFIG=/etc/default/$NAME
# Backups made during installation. Uninstall leaves them in place.
STATE_DIR=/var/lib/$NAME
# Proxmox VE configures DHCP through ISC dhclient. dhcpcd, the Debian 13
# default, is covered as well for hosts that were switched to it.
DHCLIENT_DIR=/etc/dhcp/dhclient-exit-hooks.d
DHCPCD_DIR=/usr/lib/dhcpcd/dhcpcd-hooks
DHCLIENT_HOOK=$DHCLIENT_DIR/$NAME
DHCPCD_HOOK=$DHCPCD_DIR/99-$NAME
# systemd pairs units by name: pvebanner.path triggers pvebanner.service.
PATH_UNIT=/usr/local/lib/systemd/system/pvebanner.path
# A drop-in changes the packaged service without editing it, so upgrades are safe.
DROPIN=/etc/systemd/system/pvebanner.service.d/$NAME.conf
# Hook name used by the manual version of this setup; it would fight with ours.
MANUAL_HOOK=$DHCLIENT_DIR/update-pve-hosts

# --- Output and prompts --------------------------------------------------------

# Use colors only when writing to a terminal.
if [[ -t 1 ]]; then
  RD=$'\033[01;31m' YW=$'\033[33m' GN=$'\033[1;92m' CL=$'\033[m'
else
  RD='' YW='' GN='' CL=''
fi
msg_ok() { echo " ${GN}✓ $*${CL}"; }
msg_warn() { echo " ${YW}! $*${CL}" >&2; }
die() {
  echo " ${RD}✗ $*${CL}" >&2
  exit 1
}

usage() {
  cat <<EOF
Keep the Proxmox VE console banner's IP address current.

Usage: pve-banner-ip.sh [install|uninstall|status] [options]

  -i, --interface IF   management interface (default: the one with the default route)
  -y, --yes            do not ask for confirmation
      --force          allow installation on a cluster member
  -h, --help           show this help
EOF
}

# Ask before changing anything. Reads from /dev/tty rather than stdin so that it
# also works when the script itself is piped into bash.
confirm() {
  [[ $ASSUME_YES == 1 ]] && return
  local answer
  (: </dev/tty) 2>/dev/null || die "No terminal to ask on. Re-run with --yes."
  read -rp " $1 [y/N] " answer </dev/tty
  [[ $answer =~ ^[Yy] ]] || die "Cancelled, nothing was changed."
}

# Print the address currently shown in the banner (empty if there is none).
banner_ip() { sed -n 's|^ *https://\(.*\):8006/.*|\1|p' /etc/issue 2>/dev/null | head -n1; }

# --- Installed files -----------------------------------------------------------

# The updater does the actual work each time a lease arrives. The quoted 'EOF'
# keeps its variables literal, so they are expanded when it runs, not now.
write_updater() {
  cat >"$UPDATER" <<'EOF'
#!/bin/bash
# Installed by pve-banner-ip.sh. Points this host's /etc/hosts entry at the
# current IPv4 address of the management interface, then refreshes the banner.
# Usage: pve-banner-ip [INTERFACE]   (does nothing if INTERFACE is not the managed one)
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

# Defaults, overridden by the config file.
IFACE='' ALLOW_CLUSTER=0
# shellcheck source=/dev/null
. /etc/default/pve-banner-ip

log() { logger -t pve-banner-ip -- "$*" || true; }

# The hook passes the interface that got the lease. Ignore other interfaces, so
# a lease on a storage or guest network never replaces the management address.
[[ -z ${1:-} || $1 == "$IFACE" ]] || exit 0

# Checked on every run because the host may have joined a cluster since install.
if [[ -e /etc/pve/corosync.conf && $ALLOW_CLUSTER != 1 ]]; then
  log "this host is a cluster member, leaving /etc/hosts alone"
  exit 0
fi

# Hooks can overlap; the lock lets only one run edit /etc/hosts at a time.
exec 9>/run/pve-banner-ip.lock
flock -w 30 9

# Prefer the leased (dynamic) address if the interface has several.
addrs=$(ip -4 -o addr show dev "$IFACE" scope global)
ip=$(awk '{ split($4, a, "/"); if (!first) first = a[1]
            if (/ dynamic /) { print a[1]; found = 1; exit } }
          END { if (!found) print first }' <<<"$addrs")
if [[ -z $ip ]]; then
  log "no IPv4 address on $IFACE, leaving /etc/hosts alone"
  exit 0
fi

# Work out the names before editing, since "hostname -f" reads /etc/hosts. Accept
# the full name only if it starts with our hostname: with a line such as
# "127.0.0.1 localhost pve" it would return "localhost".
short=$(uname -n)
short=${short%%.*}
fqdn=$(hostname -f 2>/dev/null || true)
[[ $fqdn == "$short".* ]] || fqdn=

# Build the new file next to the old one, so that the final mv is atomic and
# nothing ever reads a half-written /etc/hosts.
hosts=$(readlink -f /etc/hosts)
tmp=$(mktemp "$hosts.XXXXXX")
trap 'rm -f "$tmp"' EXIT

# Names are compared as whole words, so "pve" never matches "pve2" or "pve-nas".
# The first IPv4 line naming this host gets the new address. The name is dropped
# from any other IPv4 line, because it would make the lookup ambiguous.
awk -v ip="$ip" -v short="$short" -v fqdn="$fqdn" '
  {
    # Set a trailing comment aside so names inside it are not matched.
    body = $0; comment = ""
    if (i = index(body, "#")) { comment = substr(body, i); body = substr(body, 1, i - 1) }
    n = split(body, f, " ")
    has_short = has_fqdn = 0
    for (j = 2; j <= n; j++) {
      if (f[j] == short) has_short = 1
      if (f[j] == fqdn) has_fqdn = 1
    }
    # Not about this host, or an IPv6 entry: keep the line exactly as it is.
    if (!has_short || f[1] ~ /:/) { print; next }

    # Main entry: swap only the address, keeping spacing, aliases and comment.
    if (!done && f[1] !~ /^127\./) {
      done = 1
      match(body, /^[ \t]*/)
      rest = substr(body, RLENGTH + length(f[1]) + 1)
      if (fqdn != "" && !has_fqdn) rest = " " fqdn rest
      print ip rest comment
      next
    }

    # Loopback or duplicate entry: keep its other names, or drop it if none remain.
    out = ""
    for (j = 2; j <= n; j++) if (f[j] != short && f[j] != fqdn) out = out " " f[j]
    if (out != "") print f[1] out (comment != "" ? " " comment : "")
  }
  # No usable entry found: add one.
  END { if (!done) print ip (fqdn != "" ? " " fqdn : "") " " short }
' "$hosts" >"$tmp"

# Most renewals keep the same address. Stop here so nothing is rewritten.
cmp -s "$tmp" "$hosts" && exit 0

# mktemp creates private files; restore the original mode and owner.
chmod --reference="$hosts" "$tmp"
chown --reference="$hosts" "$tmp"
mv -f "$tmp" "$hosts"
log "set $short to $ip in /etc/hosts"

# The path unit also notices this, but it may not be running yet early in boot.
# --no-block avoids waiting on systemd while systemd is waiting for the network.
systemctl --no-block restart pvebanner.service
EOF
  chmod 755 "$UPDATER"
}

# Write the DHCP client hook to the path in $1. The same code suits both clients.
write_hook() {
  # DHCP clients source these files, so they must not call exit or set variables.
  cat >"$1" <<'EOF'
# Installed by pve-banner-ip.sh
# REBOOT is sent when a saved lease is reused at boot, TIMEOUT when the DHCP
# server is unreachable but the saved lease still works.
case "$reason" in
  BOUND | RENEW | REBIND | REBOOT | TIMEOUT)
    /usr/local/sbin/pve-banner-ip "$interface" || true
    ;;
esac
EOF
  chmod 644 "$1"
}

# Write the systemd path unit and the drop-in for pvebanner.service.
write_units() {
  mkdir -p "${PATH_UNIT%/*}" "${DROPIN%/*}"
  cat >"$PATH_UNIT" <<'EOF'
# Installed by pve-banner-ip.sh
[Unit]
Description=Refresh the Proxmox VE login banner when /etc/hosts changes

[Path]
PathModified=/etc/hosts

[Install]
WantedBy=multi-user.target
EOF
  cat >"$DROPIN" <<'EOF'
# Installed by pve-banner-ip.sh
[Unit]
# Several quick edits to /etc/hosts must not trip the restart limit.
StartLimitIntervalSec=0

[Service]
# The packaged unit stays "active" after its run at boot, and a path unit cannot
# start a service that is already active.
RemainAfterExit=no
# Redraw login prompts that are already on screen.
ExecStartPost=-/sbin/agetty --reload
EOF
}

# --- Actions -------------------------------------------------------------------

do_install() {
  [[ -x /usr/bin/pvebanner ]] || die "/usr/bin/pvebanner not found. Run this on a Proxmox VE host, not in a guest."
  if [[ -e /etc/pve/corosync.conf && $FORCE != 1 ]]; then
    die "This host is in a cluster, which needs fixed IPs. Use --force only if you know this is safe."
  fi

  # Pick the interface once and store it, so later route changes cannot move it.
  if [[ -z $IFACE ]]; then
    IFACE=$(ip -4 route show default | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
    [[ -n $IFACE ]] || die "No default route found. Name the interface with --interface, e.g. vmbr0."
  fi
  ip link show dev "$IFACE" &>/dev/null || die "Interface $IFACE does not exist."

  # Install a hook for every supported DHCP client present on this host.
  local hooks=()
  [[ -d ${DHCLIENT_DIR%/*} ]] && hooks+=("$DHCLIENT_HOOK")
  [[ -d $DHCPCD_DIR ]] && hooks+=("$DHCPCD_HOOK")
  ((${#hooks[@]})) || die "No supported DHCP client found. Install one with: apt install isc-dhcp-client"

  echo " Interface:  $IFACE"
  echo " Banner now: $(banner_ip)"
  confirm "Keep /etc/hosts and the console banner in step with $IFACE?"

  if [[ $(ip -4 -o addr show dev "$IFACE") != *" dynamic "* ]]; then
    msg_warn "$IFACE has no DHCP lease right now. Updates only happen once it uses DHCP."
  fi

  # Keep the first backup: on a reinstall /etc/hosts has already been modified.
  mkdir -p "$STATE_DIR"
  [[ -e $STATE_DIR/hosts.orig ]] || cp -p /etc/hosts "$STATE_DIR/hosts.orig"
  if [[ -e $MANUAL_HOOK ]]; then
    mv "$MANUAL_HOOK" "$STATE_DIR/"
    msg_warn "Moved the older hook $MANUAL_HOOK to $STATE_DIR/"
  fi

  cat >"$CONFIG" <<EOF
# Management interface whose IPv4 address goes into /etc/hosts and the banner.
IFACE=$IFACE
# Set to 1 to keep updating /etc/hosts on a cluster member.
ALLOW_CLUSTER=$FORCE
EOF
  write_updater
  local hook
  for hook in "${hooks[@]}"; do
    mkdir -p "${hook%/*}"
    write_hook "$hook"
  done
  write_units
  msg_ok "Installed the updater and DHCP hook"

  systemctl daemon-reload
  systemctl enable --quiet pvebanner.path
  systemctl restart pvebanner.path
  # Apply the current address now instead of waiting for the next lease.
  "$UPDATER"
  systemctl restart pvebanner.service
  msg_ok "Banner now shows: https://$(banner_ip):8006/"
  echo " Original /etc/hosts saved as $STATE_DIR/hosts.orig"
}

do_uninstall() {
  confirm "Remove the dynamic banner setup?"
  systemctl disable --quiet --now pvebanner.path 2>/dev/null || true
  rm -f "$UPDATER" "$CONFIG" "$DHCLIENT_HOOK" "$DHCPCD_HOOK" "$PATH_UNIT" "$DROPIN"
  rmdir "${DROPIN%/*}" 2>/dev/null || true
  systemctl daemon-reload
  systemctl restart pvebanner.service
  msg_ok "Removed. /etc/hosts keeps its current contents."
  [[ ! -d $STATE_DIR ]] || echo " Backups are still in $STATE_DIR"
}

do_status() {
  [[ -r $CONFIG ]] || die "Not installed."
  # shellcheck source=/dev/null
  . "$CONFIG"
  echo " Interface:    $IFACE ($(ip -4 -o addr show dev "$IFACE" scope global | awk '{print $4}' | xargs))"
  echo " Banner:       $(banner_ip)"
  echo " Path watcher: $(systemctl is-active pvebanner.path || true)"
  echo " Recent updates:"
  journalctl -t "$NAME" -n 5 --no-pager -q 2>/dev/null | sed 's/^/   /' || true
}

# --- Command line --------------------------------------------------------------

ACTION=install IFACE='' ASSUME_YES=0 FORCE=0
while (($#)); do
  case $1 in
  install | uninstall | status) ACTION=$1 ;;
  -i | --interface)
    [[ -n ${2:-} ]] || die "$1 needs an interface name."
    IFACE=$2
    shift
    ;;
  -y | --yes) ASSUME_YES=1 ;;
  --force) FORCE=1 ;;
  -h | --help)
    usage
    exit 0
    ;;
  *) die "Unknown argument: $1 (try --help)" ;;
  esac
  shift
done

[[ $EUID == 0 ]] || die "Run this as root."
# ACTION is one of install, uninstall or status, as checked above.
"do_$ACTION"
