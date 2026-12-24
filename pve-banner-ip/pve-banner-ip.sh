#!/usr/bin/env bash
#
# Proxmox VE helper script: keep the console welcome banner's IP address current.
#
#   bash pve-banner-ip.sh [install|uninstall|status] [options]
#
# Options:
#   -i, --interface IF   management interface (default: the one with the default route)
#       --keep-dhcp      put DHCP back if a network edit in the GUI drops it (off by default)
#       --no-keep-dhcp   turn that protection off again
#   -y, --yes            do not ask for confirmation
#       --force          allow installation on a cluster member (see below)
#   -h, --help           show this help
#
# What it does: when the address of the management interface changes, whether by
# DHCP, a GUI edit or by hand, it updates this host's own entry in /etc/hosts,
# then regenerates /etc/issue with pvebanner and redraws the login prompt.
# Manual edits to /etc/hosts refresh the banner too.
#
# How the pieces fit together:
#
#   DHCP client gets a lease
#     -> hook (dhclient or dhcpcd) runs /usr/local/sbin/pve-banner-ip
#        -> /etc/hosts is updated, only if the address changed
#           -> pvebanner.service rewrites /etc/issue
#              -> agetty --reload redraws the prompt on the console
#
#   Any other address change, such as a new static IP
#     -> pve-banner-ip.service notices -> pve-banner-ip, as above
#
#   /etc/hosts edited by hand
#     -> pvebanner.path notices -> pvebanner.service, as above
#
# /etc/hosts is the file to change because pvebanner does not look at the
# network interfaces: it prints whatever address the hostname resolves to.
#
# With --keep-dhcp, pve-banner-ip.service also watches the network config. The
# Proxmox GUI can only save "static" or "manual", so editing an interface that
# uses DHCP turns DHCP off. See pve-dhcp-guard below for what is done about it.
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
# Watches for address changes that do not come from a DHCP client.
WATCHER=/usr/local/sbin/$NAME-watch
WATCH_UNIT=/usr/local/lib/systemd/system/$NAME.service
# DHCP protection, only installed with --keep-dhcp.
GUARD=/usr/local/sbin/pve-dhcp-guard
LOGIN_NOTICE=/etc/profile.d/pve-dhcp-guard.sh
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
      --keep-dhcp      put DHCP back if a network edit in the GUI drops it
      --no-keep-dhcp   turn that protection off again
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

# The DHCP hook passes the interface that got the lease. Ignore other interfaces, so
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

# Work out the names before editing, since "hostname -f" reads /etc/hosts. Accept
# the full name only if it starts with our hostname: with a line such as
# "127.0.0.1 localhost pve" it would return "localhost".
short=$(uname -n)
short=${short%%.*}
fqdn=$(hostname -f 2>/dev/null || true)
[[ $fqdn == "$short".* ]] || fqdn=

hosts=$(readlink -f /etc/hosts)

# If the interface has several addresses, prefer the leased (dynamic) one, then
# the one already in /etc/hosts, then the first.
current=$(awk -v short="$short" '
  { sub(/#.*/, "") }
  $1 !~ /^127\.|:/ { for (j = 2; j <= NF; j++) if ($j == short) { print $1; exit } }
' "$hosts")
addrs=$(ip -4 -o addr show dev "$IFACE" scope global)
ip=$(awk -v current="$current" '
  { split($4, a, "/"); if (NR == 1 || a[1] == current) pick = a[1] }
  / dynamic / { pick = a[1]; exit }
  END { print pick }
' <<<"$addrs")
if [[ -z $ip ]]; then
  log "no IPv4 address on $IFACE, leaving /etc/hosts alone"
  exit 0
fi

# Build the new file next to the old one, so that the final mv is atomic and
# nothing ever reads a half-written /etc/hosts.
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

# The watcher covers what the DHCP hook cannot see: static addresses, and (with
# --keep-dhcp) edits to the network config.
write_watcher() {
  cat >"$WATCHER" <<'EOF'
#!/bin/bash
# Installed by pve-banner-ip.sh, run by pve-banner-ip.service.
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

IFACE='' KEEP_DHCP=0
# shellcheck source=/dev/null
. /etc/default/pve-banner-ip

# Wait for address events, but wake up regularly to look at the config files if
# they matter. Polling cannot miss an edit made while a check is running, which
# a systemd path unit can.
wait_opts=()
[[ $KEEP_DHCP == 1 ]] && wait_opts=(-t 2)
fingerprint() { stat -c '%n %i %.Y %s' /etc/network/interfaces /etc/network/interfaces.new 2>/dev/null; }

# Listen before the first check, so that no change can fall in between.
exec 3< <(exec ip -4 -o monitor address)

seen=none
while :; do
  if [[ $KEEP_DHCP == 1 ]]; then
    # Remember the state from before the check: a later edit then looks new.
    now=$(fingerprint)
    if [[ $now != "$seen" ]]; then
      # Editors such as nano write the file in place. Wait until it is complete.
      until sleep 0.5 && [[ $now == "$(fingerprint)" ]]; do now=$(fingerprint); done
      seen=$now
      /usr/local/sbin/pve-dhcp-guard check 3<&-
    fi
  fi

  if read -r "${wait_opts[@]}" -u 3 event; then
    [[ $event == *" $IFACE "* ]] || continue
    # Replacing an address gives several events. Let them settle, then act once.
    sleep 1
    while read -r -t 0.1 -u 3 event; do :; done
    /usr/local/sbin/pve-banner-ip
    seen=none
  elif (($? <= 128)); then
    # Not a timeout: "ip monitor" ended. systemd starts us again.
    exit 1
  fi
done
EOF
  chmod 755 "$WATCHER"

  mkdir -p "${WATCH_UNIT%/*}"
  cat >"$WATCH_UNIT" <<'EOF'
# Installed by pve-banner-ip.sh
[Unit]
Description=Keep /etc/hosts and the Proxmox VE login banner on the current IP
After=networking.service
# pve-cluster looks up the hostname when it starts, so correct /etc/hosts first.
Before=pve-cluster.service

[Service]
ExecStartPre=-/usr/local/sbin/pve-banner-ip
ExecStart=/usr/local/sbin/pve-banner-ip-watch
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

# The guard compares the network config with a saved copy from when the
# interface last worked, to know that DHCP was in use and has been dropped.
write_guard() {
  cat >"$GUARD" <<'EOF'
#!/bin/bash
# Installed by pve-banner-ip.sh --keep-dhcp. Protects the DHCP setting of the
# management interface. Only that interface's IPv4 settings are ever changed.
#
#   pve-dhcp-guard accept    keep the current setting (for example, static)
#   pve-dhcp-guard restore   switch back to DHCP; undone if no lease arrives
#   pve-dhcp-guard check     run by pve-banner-ip.service after each change
#
# What check does when the saved copy says DHCP and the config says:
#   no IPv4 address   put DHCP back; an unreachable host is hardly ever intended
#   static address    leave it, and show a notice at the next root login
#   DHCP              all is well: refresh the saved copy
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

IFACE='' ALLOW_CLUSTER=0
# shellcheck source=/dev/null
. /etc/default/pve-banner-ip

LIVE=/etc/network/interfaces
# The GUI saves here. Proxmox VE moves it over LIVE on "Apply" or at boot.
PENDING=/etc/network/interfaces.new
STATE_DIR=/var/lib/pve-banner-ip
SAVED=$STATE_DIR/interfaces.saved
NOTICE_STATIC=$STATE_DIR/notice-static
NOTICE_RESTORED=$STATE_DIR/notice-restored

log() { logger -t pve-banner-ip -- "$*" || true; }
die() {
  echo "$*" >&2
  exit 1
}

has_address() { [[ -n $(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null) ]]; }
has_lease() { [[ $(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null) == *" dynamic "* ]]; }

# Print how file $1 configures IPv4 on the interface: dhcp, static, manual (no
# address), or other (not defined there, or in a form the GUI does not write).
method_of() {
  awk -v iface="$IFACE" '
    $1 == "iface" && $2 == iface {
      if ($3 == "inet") found[$4] = 1
      if ($3 == "inet" || $3 == "inet6") known = 1; else odd = 1
    }
    END {
      if (found["dhcp"]) print "dhcp"
      else if (found["static"]) print "static"
      else if (known && !odd) print "manual"
      else print "other"
    }' "$1"
}

# Switch the interface to DHCP in file $1, leaving everything else as it is.
set_dhcp() {
  local file=$1 tmp
  tmp=$(mktemp "$file.XXXXXX")
  # The file is read twice. With only an IPv6 address set, the GUI writes no
  # "inet" section at all, so the second pass has to know whether to add one.
  awk -v iface="$IFACE" '
    NR == FNR { if ($1 == "iface" && $2 == iface && $3 == "inet") has_inet = 1; next }
    $1 ~ /^(iface|auto|mapping|source|source-directory|allow-.*)$/ { inside = 0 }
    $1 == "iface" && $2 == iface && !done {
      if ($3 == "inet") { print "iface " iface " inet dhcp"; done = inside = 1; next }
      if (!has_inet) { print "iface " iface " inet dhcp\n"; done = 1 }
    }
    inside && $1 ~ /^(address|netmask|broadcast|gateway)$/ { next }
    { print }
  ' "$file" "$file" >"$tmp"
  # Never install a result that is not what we meant to write. The file must
  # also still be there: "Apply" may have moved the pending one away.
  if [[ $(method_of "$tmp") != dhcp || ! -e $file ]]; then
    rm -f "$tmp"
    return 1
  fi
  chmod --reference="$file" "$tmp"
  chown --reference="$file" "$tmp"
  mv -f "$tmp" "$file"
}

# Put DHCP back in file $1 if it is gone. Fails if there was nothing to do.
repair() {
  (
    # Proxmox VE holds this lock while it reads, changes and writes the file.
    # "set -e" has no effect here, because callers test the result.
    flock -w 10 8 || exit 1
    [[ -e $1 && $(method_of "$1") == manual ]] || exit 1
    cp -p "$1" "$STATE_DIR/interfaces.before-repair" || exit 1
    set_dhcp "$1"
  ) 8>>/etc/network/.pve-interfaces.lock
}

# Run ifreload in its own scope. dhclient stays running afterwards, and would
# otherwise be killed together with the service that called us. Our lock is
# closed for the same reason: dhclient would keep holding it. Arguments are
# passed on to systemd-run.
reload_network() {
  systemd-run --scope --quiet --collect "$@" ifreload -a 9>&- >/dev/null 2>&1 ||
    log "ifreload did not finish cleanly"
}

save_if_working() {
  has_address || return 0
  cmp -s "$LIVE" "$SAVED" || cp -p "$LIVE" "$SAVED"
}

notice_restored() {
  log "a network edit removed DHCP from $IFACE, put it back"
  cat >"$NOTICE_RESTORED" <<MSG

  A network edit removed DHCP from $IFACE, so DHCP was put back.
    Hide this notice:      pve-dhcp-guard accept
    Turn this feature off: bash pve-banner-ip.sh install --no-keep-dhcp

MSG
}

do_check() {
  if [[ -e /etc/pve/corosync.conf && $ALLOW_CLUSTER != 1 ]]; then
    return
  fi
  [[ -e $SAVED ]] || save_if_working
  [[ -e $SAVED ]] || return 0
  if [[ $(method_of "$SAVED") != dhcp ]]; then
    # Not using DHCP, so there is nothing to protect yet.
    save_if_working
    return
  fi

  # An edit that has not been applied yet: fix it before it can do any harm.
  if [[ -e $PENDING ]] && repair "$PENDING"; then
    notice_restored
    # If restoring DHCP undid the only change, there is nothing left to apply.
    if cmp -s "$PENDING" "$LIVE"; then rm -f "$PENDING"; fi
  fi

  case $(method_of "$LIVE") in
  dhcp)
    rm -f "$NOTICE_STATIC"
    save_if_working
    ;;
  manual)
    # Applied before we saw it, or edited by hand.
    repair "$LIVE" || return 0
    notice_restored
    # An ifreload that started before the repair may still take the address
    # down. One that starts later reads the repaired file.
    local i
    for ((i = 0; i < 120; i++)); do
      pgrep -f 'ifreload -a' >/dev/null || break
      sleep 1
    done
    has_address || reload_network
    ;;
  static)
    [[ -e $NOTICE_STATIC ]] && return
    log "$IFACE changed from DHCP to static"
    cat >"$NOTICE_STATIC" <<MSG

  $IFACE changed from DHCP to a static IP address.
    Keep it static:      pve-dhcp-guard accept
    Switch back to DHCP: pve-dhcp-guard restore

MSG
    ;;
  esac
}

do_accept() {
  has_address || die "$IFACE has no IPv4 address right now, so this setting was not saved."
  cp -p "$LIVE" "$SAVED"
  rm -f "$NOTICE_STATIC" "$NOTICE_RESTORED"
  log "accepted the current setting of $IFACE: $(method_of "$LIVE")"
  echo "Accepted. $IFACE is set to: $(method_of "$LIVE")"
}

do_restore() {
  [[ ! -e $PENDING ]] || die "The GUI has network changes waiting. Apply or revert them first."
  case $(method_of "$LIVE") in
  static) ;;
  dhcp) die "$IFACE already uses DHCP." ;;
  *) die "$IFACE has no static address in $LIVE, nothing to switch." ;;
  esac
  # Run detached: the address may change, which cuts off an SSH session.
  systemd-run --quiet --collect --unit=pve-dhcp-restore /usr/local/sbin/pve-dhcp-guard restore-now
  echo "Switching $IFACE to DHCP. The address may change; the console banner shows the new one."
  echo "If no lease arrives, the static address comes back. Progress: journalctl -t pve-banner-ip"
}

do_restore_now() {
  local backup=$STATE_DIR/interfaces.before-restore scope=pve-dhcp-reload-$$ i
  cp -p "$LIVE" "$backup"
  set_dhcp "$LIVE"
  # In the background, because ifreload keeps trying for minutes without a lease.
  reload_network --unit="$scope" &
  for ((i = 0; i < 45; i++)); do
    if has_lease; then
      cp -p "$LIVE" "$SAVED"
      rm -f "$NOTICE_STATIC" "$NOTICE_RESTORED"
      log "switched $IFACE back to DHCP"
      return
    fi
    sleep 1
  done
  log "no DHCP lease on $IFACE, going back to the static address"
  # Stops ifreload and the dhclient it started.
  systemctl stop "$scope.scope" 2>/dev/null || true
  wait
  cp -p "$backup" "$LIVE"
  reload_network
}

[[ $EUID == 0 ]] || die "Run this as root."
mkdir -p "$STATE_DIR"
case ${1:-} in
check | accept | restore-now)
  # One at a time, so that check does not react to a half-finished restore.
  exec 9>/run/pve-dhcp-guard.lock
  flock 9
  "do_${1//-/_}"
  ;;
restore) do_restore ;;
*) die "Usage: pve-dhcp-guard accept|restore" ;;
esac
EOF
  chmod 755 "$GUARD"

  # Login shells source this file. Only interactive root sessions see notices.
  cat >"$LOGIN_NOTICE" <<'EOF'
# Installed by pve-banner-ip.sh
if [ -n "${PS1:-}" ] && [ "$(id -u)" = 0 ]; then
  cat /var/lib/pve-banner-ip/notice-* 2>/dev/null || true
fi
EOF
  chmod 644 "$LOGIN_NOTICE"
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

  # A reinstall keeps the earlier choices unless told otherwise.
  local old_iface='' old_keep=0
  if [[ -r $CONFIG ]]; then
    old_iface=$(sed -n 's/^IFACE=//p' "$CONFIG")
    old_keep=$(sed -n 's/^KEEP_DHCP=//p' "$CONFIG")
  fi
  IFACE=${IFACE:-$old_iface}
  KEEP_DHCP=${KEEP_DHCP:-${old_keep:-0}}

  # Pick the interface once and store it, so later route changes cannot move it.
  if [[ -z $IFACE ]]; then
    IFACE=$(ip -4 route show default | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
    [[ -n $IFACE ]] || die "No default route found. Name the interface with --interface, e.g. vmbr0."
  fi
  ip link show dev "$IFACE" &>/dev/null || die "Interface $IFACE does not exist."

  # Install a hook for every supported DHCP client present on this host. The
  # watcher would notice a new lease too, but the hook runs as part of getting
  # the lease, so /etc/hosts is right before other services start at boot.
  local hooks=()
  [[ -d ${DHCLIENT_DIR%/*} ]] && hooks+=("$DHCLIENT_HOOK")
  [[ -d $DHCPCD_DIR ]] && hooks+=("$DHCPCD_HOOK")

  echo " Interface:  $IFACE"
  echo " Banner now: $(banner_ip)"
  echo " Keep DHCP:  $([[ $KEEP_DHCP == 1 ]] && echo "on" || echo "off (turn on with --keep-dhcp)")"
  confirm "Keep /etc/hosts and the console banner in step with $IFACE?"

  # Keep the first backup: on a reinstall /etc/hosts has already been modified.
  mkdir -p "$STATE_DIR"
  [[ -e $STATE_DIR/hosts.orig ]] || cp -p /etc/hosts "$STATE_DIR/hosts.orig"
  if [[ -e $MANUAL_HOOK ]]; then
    mv "$MANUAL_HOOK" "$STATE_DIR/"
    msg_warn "Moved the older hook $MANUAL_HOOK to $STATE_DIR/"
  fi

  # A copy saved for another interface says nothing about this one.
  [[ $IFACE == "$old_iface" ]] || rm -f "$STATE_DIR/interfaces.saved" "$STATE_DIR"/notice-*

  cat >"$CONFIG" <<EOF
# Management interface whose IPv4 address goes into /etc/hosts and the banner.
IFACE=$IFACE
# Set to 1 to keep updating /etc/hosts on a cluster member.
ALLOW_CLUSTER=$FORCE
# 1 if DHCP protection is on. Change it with: pve-banner-ip.sh install --[no-]keep-dhcp
KEEP_DHCP=$KEEP_DHCP
EOF
  write_updater
  local hook
  for hook in "${hooks[@]}"; do
    mkdir -p "${hook%/*}"
    write_hook "$hook"
  done
  write_units
  write_watcher
  if [[ $KEEP_DHCP == 1 ]]; then
    write_guard
  else
    remove_guard
  fi
  msg_ok "Installed"

  systemctl daemon-reload
  systemctl enable --quiet pvebanner.path "$NAME.service"
  systemctl restart pvebanner.path "$NAME.service"
  # Apply the current address now instead of waiting for the next lease.
  "$UPDATER"
  systemctl restart pvebanner.service
  msg_ok "Banner now shows: https://$(banner_ip):8006/"
  echo " Original /etc/hosts saved as $STATE_DIR/hosts.orig"

  if [[ $KEEP_DHCP == 1 ]]; then
    if grep -Eq "^[[:space:]]*iface[[:space:]]+${IFACE}[[:space:]]+inet[[:space:]]+dhcp" /etc/network/interfaces; then
      msg_ok "DHCP protection is on for $IFACE"
    else
      msg_warn "$IFACE does not use DHCP in /etc/network/interfaces. Protection starts once it does."
    fi
  fi
}

# The saved copy goes too: if protection is turned on again later, it should
# start from the config of that moment.
remove_guard() {
  rm -f "$GUARD" "$LOGIN_NOTICE" "$STATE_DIR/interfaces.saved" "$STATE_DIR"/notice-*
}

do_uninstall() {
  confirm "Remove the dynamic banner setup?"
  systemctl disable --quiet --now pvebanner.path "$NAME.service" 2>/dev/null || true
  remove_guard
  rm -f "$WATCHER" "$WATCH_UNIT" "$UPDATER" "$CONFIG" "$DHCLIENT_HOOK" "$DHCPCD_HOOK" "$PATH_UNIT" "$DROPIN"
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
  echo " Hosts watch:  $(systemctl is-active pvebanner.path || true)"
  echo " IP watch:     $(systemctl is-active "$NAME.service" || true)"
  echo " Keep DHCP:    $([[ ${KEEP_DHCP:-0} == 1 ]] && echo on || echo off)"
  cat "$STATE_DIR"/notice-* 2>/dev/null || true
  echo " Recent updates:"
  journalctl -t "$NAME" -n 5 --no-pager -q 2>/dev/null | sed 's/^/   /' || true
}

# --- Command line --------------------------------------------------------------

# KEEP_DHCP stays empty unless an option sets it, so a reinstall can keep it.
ACTION=install IFACE='' KEEP_DHCP='' ASSUME_YES=0 FORCE=0
while (($#)); do
  case $1 in
  install | uninstall | status) ACTION=$1 ;;
  -i | --interface)
    [[ -n ${2:-} ]] || die "$1 needs an interface name."
    IFACE=$2
    shift
    ;;
  --keep-dhcp) KEEP_DHCP=1 ;;
  --no-keep-dhcp) KEEP_DHCP=0 ;;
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
