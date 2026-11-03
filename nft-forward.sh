#!/usr/bin/env bash
set -Eeuo pipefail

# nft-forward.sh
# Simple dual-stack TCP+UDP port-forward manager using nftables DNAT + MASQUERADE.
# IPv4 ingress -> IPv4 target; IPv6 ingress -> IPv6 target.
#
# Commands:
#   install
#   add <listen_port> <target_ip> [target_port]
#   add-dual <listen_port> <target_ipv4> <target_ipv6> [target_port]
#   del <listen_port> [4|6|all]
#   list
#   apply
#   flush        # remove live nftables tables, keep saved config
#   clear        # remove all saved forwards and live nftables tables
#   status
#   help

PROGRAM="nft-forward"
VERSION="1.0.0"
SELF_INSTALL="/usr/local/sbin/${PROGRAM}"
CONFIG_FILE="/etc/${PROGRAM}.conf"
SERVICE_FILE="/etc/systemd/system/${PROGRAM}.service"
TABLE4="nft_forward4"
TABLE6="nft_forward6"

log()  { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
nft-forward - nftables TCP+UDP dual-stack port forwarding

Usage:
  nft-forward install
  nft-forward add <listen_port> <target_ip> [target_port]
  nft-forward add-dual <listen_port> <target_ipv4> <target_ipv6> [target_port]
  nft-forward del <listen_port> [4|6|all]
  nft-forward list
  nft-forward apply
  nft-forward flush
  nft-forward clear
  nft-forward status
  nft-forward help

Examples:
  # IPv4, TCP + UDP, same destination port
  nft-forward add 443 203.0.113.20

  # IPv4, listen 8443 -> target 443
  nft-forward add 8443 203.0.113.20 443

  # Add IPv6 for the same listening port
  nft-forward add 8443 2001:db8::20 443

  # Configure IPv4 + IPv6 in one command
  nft-forward add-dual 8443 203.0.113.20 2001:db8::20 443

  # Delete both families on listen port 8443
  nft-forward del 8443

Notes:
  * Every entry forwards BOTH TCP and UDP.
  * IPv4 ingress is DNATed to an IPv4 target; IPv6 ingress to an IPv6 target.
  * MASQUERADE is applied only to this manager's DNAT targets, so the target
    server sees this relay machine's egress address and replies through it.
  * Existing host firewalls (ufw/firewalld/custom nftables) can still block
    forwarded packets. This script deliberately does not flush or override them.
USAGE
}

need_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Please run as root."
}

validate_port() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]+$ ]] || die "Invalid port: $p"
  (( p >= 1 && p <= 65535 )) || die "Port out of range: $p"
}

ipv4_valid() {
  local ip="$1" a b c d
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  IFS=. read -r a b c d <<< "$ip"
  (( a <= 255 && b <= 255 && c <= 255 && d <= 255 ))
}

ip_family() {
  local ip="$1"
  if ipv4_valid "$ip"; then
    printf '4\n'
  elif [[ "$ip" == *:* && "$ip" != *' '* && "$ip" != *$'\t'* && "$ip" != *'%'* ]]; then
    # nft will perform the final IPv6 syntax validation when rules are loaded.
    printf '6\n'
  else
    die "Invalid IP literal: $ip"
  fi
}

ensure_config() {
  install -d -m 0755 "$(dirname "$CONFIG_FILE")"
  touch "$CONFIG_FILE"
  chmod 0600 "$CONFIG_FILE"
}

install_nftables() {
  if command -v nft >/dev/null 2>&1; then
    return
  fi

  log "Installing nftables..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y nftables
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y nftables
  elif command -v yum >/dev/null 2>&1; then
    yum install -y nftables
  elif command -v apk >/dev/null 2>&1; then
    apk add nftables
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm nftables
  else
    die "nft command not found and no supported package manager detected."
  fi
}

# Enabling IPv6 forwarding changes the kernel's normal RA behavior.
# Preserve interfaces that currently accept RAs by changing accept_ra 1 -> 2
# BEFORE enabling forwarding. Value 2 means accept RA even while forwarding.
enable_forwarding() {
  if [[ -w /proc/sys/net/ipv4/ip_forward ]]; then
    printf '1\n' > /proc/sys/net/ipv4/ip_forward
  fi

  if [[ -d /proc/sys/net/ipv6/conf ]]; then
    local f v
    for f in /proc/sys/net/ipv6/conf/*/accept_ra; do
      [[ -r "$f" && -w "$f" ]] || continue
      v="$(cat "$f" 2>/dev/null || true)"
      if [[ "$v" == "1" ]]; then
        printf '2\n' > "$f" 2>/dev/null || true
      fi
    done

    [[ -w /proc/sys/net/ipv6/conf/all/forwarding ]] && \
      printf '1\n' > /proc/sys/net/ipv6/conf/all/forwarding
    [[ -w /proc/sys/net/ipv6/conf/default/forwarding ]] && \
      printf '1\n' > /proc/sys/net/ipv6/conf/default/forwarding
  fi
}

# Build our own isolated nftables tables. We never flush the global ruleset.
create_table4() {
  nft delete table ip "$TABLE4" 2>/dev/null || true
  nft -f - <<EOF4
table ip $TABLE4 {
    map forwards {
        type inet_service : ipv4_addr . inet_service
    }

    set targets {
        type ipv4_addr . inet_service
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local meta l4proto tcp dnat ip to tcp dport map @forwards
        fib daddr type local meta l4proto udp dnat ip to udp dport map @forwards
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ct status dnat meta l4proto tcp ip daddr . tcp dport @targets masquerade
        ct status dnat meta l4proto udp ip daddr . udp dport @targets masquerade
    }
}
EOF4
}

create_table6() {
  nft delete table ip6 "$TABLE6" 2>/dev/null || true
  nft -f - <<EOF6
table ip6 $TABLE6 {
    map forwards {
        type inet_service : ipv6_addr . inet_service
    }

    set targets {
        type ipv6_addr . inet_service
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local meta l4proto tcp dnat ip6 to tcp dport map @forwards
        fib daddr type local meta l4proto udp dnat ip6 to udp dport map @forwards
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ct status dnat meta l4proto tcp ip6 daddr . tcp dport @targets masquerade
        ct status dnat meta l4proto udp ip6 daddr . udp dport @targets masquerade
    }
}
EOF6
}

apply_family() {
  local family="$1" table="$2" nft_family="$3"
  local -a map_elems=() target_elems=()
  local f lp ip tp

  while IFS=$'\t' read -r f lp ip tp; do
    [[ -n "${f:-}" ]] || continue
    [[ "$f" == \#* ]] && continue
    [[ "$f" == "$family" ]] || continue
    map_elems+=("$lp : $ip . $tp")
    target_elems+=("$ip . $tp")
  done < "$CONFIG_FILE"

  if ((${#map_elems[@]})); then
    local joined_map joined_targets
    joined_map="$(IFS=', '; echo "${map_elems[*]}")"
    # Remove duplicate target tuples before loading the set.
    joined_targets="$(printf '%s\n' "${target_elems[@]}" | awk '!seen[$0]++' | paste -sd ',' - | sed 's/,/, /g')"

    nft "add element $nft_family $table forwards { $joined_map }"
    nft "add element $nft_family $table targets { $joined_targets }"
  fi
}

apply_rules() {
  need_root
  install_nftables
  ensure_config
  enable_forwarding

  create_table4
  create_table6
  apply_family 4 "$TABLE4" ip
  apply_family 6 "$TABLE6" ip6

  log "Rules applied."
}

flush_live() {
  need_root
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip "$TABLE4" 2>/dev/null || true
    nft delete table ip6 "$TABLE6" 2>/dev/null || true
  fi
  log "Live nftables forwarding rules removed; saved config kept."
}

add_entry_raw() {
  local lp="$1" ip="$2" tp="$3" fam tmp
  fam="$(ip_family "$ip")"
  validate_port "$lp"
  validate_port "$tp"

  ensure_config
  tmp="$(mktemp)"
  # One target per address family per listening port. Replace existing mapping.
  awk -F '\t' -v fam="$fam" -v lp="$lp" \
      'NF && !($1 == fam && $2 == lp) { print }' "$CONFIG_FILE" > "$tmp"
  printf '%s\t%s\t%s\t%s\n' "$fam" "$lp" "$ip" "$tp" >> "$tmp"
  install -m 0600 "$tmp" "$CONFIG_FILE"
  rm -f "$tmp"
}

cmd_add() {
  need_root
  [[ $# -ge 2 && $# -le 3 ]] || die "Usage: $PROGRAM add <listen_port> <target_ip> [target_port]"
  local lp="$1" ip="$2" tp="${3:-$1}"
  add_entry_raw "$lp" "$ip" "$tp"
  apply_rules
  log "Added: :$lp (TCP+UDP) -> $ip:$tp"
}

cmd_add_dual() {
  need_root
  [[ $# -ge 3 && $# -le 4 ]] || die "Usage: $PROGRAM add-dual <listen_port> <target_ipv4> <target_ipv6> [target_port]"
  local lp="$1" ip4="$2" ip6="$3" tp="${4:-$1}"
  validate_port "$lp"
  validate_port "$tp"
  [[ "$(ip_family "$ip4")" == 4 ]] || die "Expected IPv4 target: $ip4"
  [[ "$(ip_family "$ip6")" == 6 ]] || die "Expected IPv6 target: $ip6"
  add_entry_raw "$lp" "$ip4" "$tp"
  add_entry_raw "$lp" "$ip6" "$tp"
  apply_rules
  log "Added dual-stack :$lp (TCP+UDP) -> $ip4:$tp / [$ip6]:$tp"
}

cmd_del() {
  need_root
  [[ $# -ge 1 && $# -le 2 ]] || die "Usage: $PROGRAM del <listen_port> [4|6|all]"
  local lp="$1" fam="${2:-all}" tmp
  validate_port "$lp"
  [[ "$fam" == 4 || "$fam" == 6 || "$fam" == all ]] || die "Family must be 4, 6, or all."

  ensure_config
  tmp="$(mktemp)"
  if [[ "$fam" == all ]]; then
    awk -F '\t' -v lp="$lp" 'NF && $2 != lp { print }' "$CONFIG_FILE" > "$tmp"
  else
    awk -F '\t' -v fam="$fam" -v lp="$lp" \
        'NF && !($1 == fam && $2 == lp) { print }' "$CONFIG_FILE" > "$tmp"
  fi
  install -m 0600 "$tmp" "$CONFIG_FILE"
  rm -f "$tmp"
  apply_rules
  log "Deleted listen port $lp, family=$fam."
}

cmd_list() {
  need_root
  ensure_config
  printf '%-7s %-12s %-42s %-12s %s\n' 'FAMILY' 'LISTEN' 'TARGET' 'TARGET-PORT' 'PROTO'
  printf '%-7s %-12s %-42s %-12s %s\n' '------' '------' '------' '-----------' '-----'
  local f lp ip tp any=0
  while IFS=$'\t' read -r f lp ip tp; do
    [[ -n "${f:-}" ]] || continue
    [[ "$f" == \#* ]] && continue
    printf '%-7s %-12s %-42s %-12s %s\n' "IPv$f" "$lp" "$ip" "$tp" 'TCP+UDP'
    any=1
  done < "$CONFIG_FILE"
  (( any )) || printf '(no forwarding entries)\n'
}

cmd_clear() {
  need_root
  ensure_config
  : > "$CONFIG_FILE"
  chmod 0600 "$CONFIG_FILE"
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip "$TABLE4" 2>/dev/null || true
    nft delete table ip6 "$TABLE6" 2>/dev/null || true
  fi
  log "All saved forwarding entries and live rules cleared."
}

cmd_status() {
  need_root
  printf '%s %s\n' "$PROGRAM" "$VERSION"
  printf 'IPv4 forwarding: %s\n' "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unavailable)"
  printf 'IPv6 forwarding: %s\n' "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo unavailable)"

  if command -v systemctl >/dev/null 2>&1; then
    printf 'Service enabled: %s\n' "$(systemctl is-enabled "$PROGRAM.service" 2>/dev/null || true)"
    printf 'Service active : %s\n' "$(systemctl is-active "$PROGRAM.service" 2>/dev/null || true)"
  fi

  echo
  cmd_list
  echo

  if command -v nft >/dev/null 2>&1; then
    nft list table ip "$TABLE4" 2>/dev/null || true
    nft list table ip6 "$TABLE6" 2>/dev/null || true

    # A separate firewall can still drop forwarded packets after/before our NAT.
    if nft list ruleset 2>/dev/null | grep -Eq 'hook forward.*policy drop|hook forward.*policy reject'; then
      warn "Detected a FORWARD base chain with a restrictive policy. If forwarding fails, allow these DNAT flows in your existing firewall."
    fi
  fi
}

cmd_install() {
  need_root
  install_nftables
  command -v systemctl >/dev/null 2>&1 || die "systemd is required for the built-in boot service."

  ensure_config

  local src
  src="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
  [[ -r "$src" ]] || die "Cannot read current script: $src"
  install -m 0755 "$src" "$SELF_INSTALL"

  cat > "$SERVICE_FILE" <<EOF_SERVICE
[Unit]
Description=nftables TCP/UDP dual-stack port forwarding
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF_INSTALL apply
ExecReload=$SELF_INSTALL apply
ExecStop=$SELF_INSTALL flush
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF_SERVICE

  systemctl daemon-reload
  systemctl enable "$PROGRAM.service" >/dev/null
  systemctl restart "$PROGRAM.service"

  log "Installed $SELF_INSTALL"
  log "Boot service enabled: $PROGRAM.service"
  log "Config file: $CONFIG_FILE"
}

main() {
  local cmd="${1:-help}"
  shift || true
  case "$cmd" in
    install)  cmd_install "$@" ;;
    add)      cmd_add "$@" ;;
    add-dual) cmd_add_dual "$@" ;;
    del|delete|rm) cmd_del "$@" ;;
    list|ls)  cmd_list "$@" ;;
    apply|reload) apply_rules "$@" ;;
    flush)    flush_live "$@" ;;
    clear)    cmd_clear "$@" ;;
    status)   cmd_status "$@" ;;
    help|-h|--help) usage ;;
    version|--version) echo "$PROGRAM $VERSION" ;;
    *) usage; die "Unknown command: $cmd" ;;
  esac
}

main "$@"
