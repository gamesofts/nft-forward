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
VERSION="1.3.0"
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
nft-forward - nftables TCP/UDP 双栈端口转发管理工具

用法：
  nft-forward                  # 进入中文交互菜单
  nft-forward menu             # 进入中文交互菜单
  nft-forward install
  nft-forward add <监听端口> <目标IP> [目标端口]
  nft-forward add-dual <监听端口> <目标IPv4> <目标IPv6> [目标端口]
  nft-forward del <监听端口> [4|6|all]
  nft-forward list
  nft-forward apply
  nft-forward flush            # 清除当前 nftables 转发规则，保留配置
  nft-forward clear            # 清空配置并删除当前转发规则
  nft-forward start|stop|restart
  nft-forward enable|disable
  nft-forward status
  nft-forward logs [行数]
  nft-forward uninstall [--keep-config]
  nft-forward help

示例：
  nft-forward add 443 203.0.113.20
  nft-forward add 8443 203.0.113.20 443
  nft-forward add 8443 2001:db8::20 443
  nft-forward add-dual 8443 203.0.113.20 2001:db8::20 443
  nft-forward del 8443

说明：
  * 每条规则同时转发 TCP 和 UDP。
  * IPv4 入站只转发到 IPv4 目标；IPv6 入站只转发到 IPv6 目标。
  * 仅对本工具创建的 DNAT 目标执行 MASQUERADE。
  * 自动启用高乱序 NAT 防护：设置 nf_conntrack_tcp_be_liberal=1、
    nf_conntrack_tcp_ignore_invalid_rst=1（内核支持时），并在 prerouting 丢弃无效 TCP/UDP 包。
  * 自动对转发的 TCP 连接（SYN/SYN+ACK）按路径 MTU 钳制 MSS，避免 MTU 黑洞导致卡顿/断流。
  * 不会清空或覆盖 ufw、firewalld 或其他自定义 nftables 规则。
  * 卸载时不会自动卸载 nftables 软件包，也不会强制修改系统 IP 转发或 conntrack 内核参数，
    以免影响其他依赖 nftables/路由转发的服务。
USAGE
}

need_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "请使用 root 权限运行。"
}

validate_port() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]+$ ]] || die "无效端口: $p"
  (( p >= 1 && p <= 65535 )) || die "端口超出范围: $p"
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
    die "无效 IP 地址: $ip"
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

  log "正在安装 nftables..."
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
    die "未找到 nft 命令，也未检测到受支持的软件包管理器。"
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

# High-reordering NAT forwarding conntrack tuning:
# - nf_conntrack_tcp_be_liberal=1: avoid marking out-of-window TCP packets INVALID
# - nf_conntrack_tcp_ignore_invalid_rst=1: ignore out-of-window RSTs in conntrack (Linux 5.15+)
tune_conntrack() {
  if [[ ! -e /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal ]] && command -v modprobe >/dev/null 2>&1; then
    modprobe nf_conntrack 2>/dev/null || true
  fi

  if [[ -w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal ]]; then
    printf '1\n' > /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || true
  fi

  if [[ -w /proc/sys/net/netfilter/nf_conntrack_tcp_ignore_invalid_rst ]]; then
    printf '1\n' > /proc/sys/net/netfilter/nf_conntrack_tcp_ignore_invalid_rst 2>/dev/null || true
  fi
}

# Build our own isolated nftables tables. We never flush the global ruleset.
# - Drop ct state invalid TCP/UDP packets in prerouting (after conntrack -200,
#   before dstnat -100 and routing) so un-NAT'd invalid packets cannot hit the
#   local stack (triggering spurious RSTs) or leak un-masqueraded, while leaving
#   loopback and ICMP/ICMPv6 (e.g. IPv6 NDP) untouched.
# - Clamp TCP MSS to outgoing route MTU on SYN/SYN+ACK for DNAT'd flows in
#   forward to prevent PMTUD blackholes on tunnels/PPPoE/cross-border links.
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

    chain prerouting_filter {
        type filter hook prerouting priority mangle; policy accept;
        ct state invalid iifname != "lo" meta l4proto { tcp, udp } drop
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local meta l4proto tcp dnat ip to tcp dport map @forwards
        fib daddr type local meta l4proto udp dnat ip to udp dport map @forwards
    }

    chain forward {
        type filter hook forward priority mangle; policy accept;
        tcp flags & (syn | rst) == syn ct status dnat tcp option maxseg size set rt mtu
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

    chain prerouting_filter {
        type filter hook prerouting priority mangle; policy accept;
        ct state invalid iifname != "lo" meta l4proto { tcp, udp } drop
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local meta l4proto tcp dnat ip6 to tcp dport map @forwards
        fib daddr type local meta l4proto udp dnat ip6 to udp dport map @forwards
    }

    chain forward {
        type filter hook forward priority mangle; policy accept;
        tcp flags & (syn | rst) == syn ct status dnat tcp option maxseg size set rt mtu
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
  tune_conntrack

  create_table4
  create_table6
  apply_family 4 "$TABLE4" ip
  apply_family 6 "$TABLE6" ip6
  # Re-apply in case nf_conntrack was only auto-loaded when nftables tables were created.
  tune_conntrack

  log "转发规则已应用。"
}

flush_live() {
  need_root
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip "$TABLE4" 2>/dev/null || true
    nft delete table ip6 "$TABLE6" 2>/dev/null || true
  fi
  log "当前 nftables 转发规则已清除，已保留配置文件。"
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
  [[ $# -ge 2 && $# -le 3 ]] || die "用法: $PROGRAM add <监听端口> <目标IP> [目标端口]"
  local lp="$1" ip="$2" tp="${3:-$1}"
  add_entry_raw "$lp" "$ip" "$tp"
  apply_rules
  log "已添加: :$lp (TCP+UDP) -> $ip:$tp"
}

cmd_add_dual() {
  need_root
  [[ $# -ge 3 && $# -le 4 ]] || die "用法: $PROGRAM add-dual <监听端口> <目标IPv4> <目标IPv6> [目标端口]"
  local lp="$1" ip4="$2" ip6="$3" tp="${4:-$1}"
  validate_port "$lp"
  validate_port "$tp"
  [[ "$(ip_family "$ip4")" == 4 ]] || die "目标必须是 IPv4 地址: $ip4"
  [[ "$(ip_family "$ip6")" == 6 ]] || die "目标必须是 IPv6 地址: $ip6"
  add_entry_raw "$lp" "$ip4" "$tp"
  add_entry_raw "$lp" "$ip6" "$tp"
  apply_rules
  log "已添加双栈规则: :$lp (TCP+UDP) -> $ip4:$tp / [$ip6]:$tp"
}

cmd_del() {
  need_root
  [[ $# -ge 1 && $# -le 2 ]] || die "用法: $PROGRAM del <监听端口> [4|6|all]"
  local lp="$1" fam="${2:-all}" tmp
  validate_port "$lp"
  [[ "$fam" == 4 || "$fam" == 6 || "$fam" == all ]] || die "地址族只能是 4、6 或 all。"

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
  log "已删除监听端口 $lp，地址族=$fam。"
}

cmd_list() {
  need_root
  ensure_config
  printf '%-7s %-12s %-42s %-12s %s\n' 'FAMILY' '监听端口' '目标地址' '目标端口' '协议'
  printf '%-7s %-12s %-42s %-12s %s\n' '------' '------' '------' '-----------' '-----'
  local f lp ip tp any=0
  while IFS=$'\t' read -r f lp ip tp; do
    [[ -n "${f:-}" ]] || continue
    [[ "$f" == \#* ]] && continue
    printf '%-7s %-12s %-42s %-12s %s\n' "IPv$f" "$lp" "$ip" "$tp" 'TCP+UDP'
    any=1
  done < "$CONFIG_FILE"
  (( any )) || printf '(暂无转发规则)\n'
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
  log "全部转发配置和当前规则已清空。"
}

cmd_status() {
  need_root
  printf '%s 版本: %s\n' "$PROGRAM" "$VERSION"
  printf 'IPv4 转发: %s\n' "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unavailable)"
  printf 'IPv6 转发: %s\n' "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo unavailable)"
  printf 'conntrack tcp_be_liberal: %s\n' "$(cat /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || echo unavailable)"
  printf 'conntrack tcp_ignore_invalid_rst: %s\n' "$(cat /proc/sys/net/netfilter/nf_conntrack_tcp_ignore_invalid_rst 2>/dev/null || echo unavailable)"

  if command -v systemctl >/dev/null 2>&1; then
    printf '开机自启: %s\n' "$(systemctl is-enabled "$PROGRAM.service" 2>/dev/null || true)"
    printf '运行状态: %s\n' "$(systemctl is-active "$PROGRAM.service" 2>/dev/null || true)"
  fi

  echo
  cmd_list
  echo

  if command -v nft >/dev/null 2>&1; then
    nft list table ip "$TABLE4" 2>/dev/null || true
    nft list table ip6 "$TABLE6" 2>/dev/null || true

    if nft list ruleset 2>/dev/null | grep -Eq 'hook forward.*policy drop|hook forward.*policy reject'; then
      warn "检测到 FORWARD 基础链使用限制性策略；若转发失败，请在现有防火墙中放行对应 DNAT 流量。"
    fi
  fi
}

cmd_install() {
  need_root
  install_nftables
  command -v systemctl >/dev/null 2>&1 || die "开机自启功能需要 systemd。"

  ensure_config

  local src
  src="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
  [[ -r "$src" ]] || die "无法读取当前脚本: $src"
  if [[ "$src" != "$SELF_INSTALL" ]]; then
    install -m 0755 "$src" "$SELF_INSTALL"
  fi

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

  log "已安装管理脚本: $SELF_INSTALL"
  log "已开启开机自启: $PROGRAM.service"
  log "配置文件: $CONFIG_FILE"
}


rules_count() {
  [[ -f "$CONFIG_FILE" ]] || { printf '0\n'; return; }
  awk -F '\t' 'NF >= 4 && $1 !~ /^#/ { n++ } END { print n+0 }' "$CONFIG_FILE"
}

service_active() {
  command -v systemctl >/dev/null 2>&1 &&
    systemctl is-active --quiet "$PROGRAM.service" 2>/dev/null
}

service_enabled() {
  command -v systemctl >/dev/null 2>&1 &&
    systemctl is-enabled --quiet "$PROGRAM.service" 2>/dev/null
}

cmd_start() {
  need_root
  command -v systemctl >/dev/null 2>&1 || die "当前系统不支持 systemd。"
  [[ -f "$SERVICE_FILE" ]] || die "nft-forward 尚未安装，请先执行安装。"
  systemctl start "$PROGRAM.service"
  log "nft-forward 已启动并应用转发规则。"
}

cmd_stop() {
  need_root
  command -v systemctl >/dev/null 2>&1 || die "当前系统不支持 systemd。"
  [[ -f "$SERVICE_FILE" ]] || die "nft-forward 尚未安装。"
  systemctl stop "$PROGRAM.service"
  log "nft-forward 已停止，当前转发规则已清除。"
}

cmd_restart() {
  need_root
  command -v systemctl >/dev/null 2>&1 || die "当前系统不支持 systemd。"
  [[ -f "$SERVICE_FILE" ]] || die "nft-forward 尚未安装，请先执行安装。"
  systemctl restart "$PROGRAM.service"
  log "nft-forward 已重启并重新应用转发规则。"
}

cmd_enable() {
  need_root
  command -v systemctl >/dev/null 2>&1 || die "当前系统不支持 systemd。"
  [[ -f "$SERVICE_FILE" ]] || die "nft-forward 尚未安装，请先执行安装。"
  systemctl enable "$PROGRAM.service" >/dev/null
  log "已开启开机自启。"
}

cmd_disable() {
  need_root
  command -v systemctl >/dev/null 2>&1 || die "当前系统不支持 systemd。"
  [[ -f "$SERVICE_FILE" ]] || die "nft-forward 尚未安装。"
  systemctl disable "$PROGRAM.service" >/dev/null
  log "已关闭开机自启；当前运行状态不变。"
}

cmd_logs() {
  need_root
  command -v journalctl >/dev/null 2>&1 || die "未找到 journalctl。"
  local lines="${1:-100}"
  [[ "$lines" =~ ^[0-9]+$ ]] || die "日志行数必须是数字。"
  journalctl -u "$PROGRAM.service" -n "$lines" --no-pager
}

cmd_uninstall() {
  need_root
  local keep="${1:-}"
  [[ -z "$keep" || "$keep" == "--keep-config" ]] ||
    die "用法: $PROGRAM uninstall [--keep-config]"

  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now "$PROGRAM.service" >/dev/null 2>&1 || true
  fi

  if command -v nft >/dev/null 2>&1; then
    nft delete table ip "$TABLE4" 2>/dev/null || true
    nft delete table ip6 "$TABLE6" 2>/dev/null || true
  fi

  rm -f "$SERVICE_FILE"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
    systemctl reset-failed >/dev/null 2>&1 || true
  fi

  if [[ "$keep" == "--keep-config" ]]; then
    log "已保留配置文件: $CONFIG_FILE"
  else
    rm -f "$CONFIG_FILE"
    log "配置文件已删除。"
  fi

  rm -f "$SELF_INSTALL"
  log "nft-forward 已卸载。"
  log "nftables 软件包和系统 IP 转发/conntrack 内核参数未被修改。"
}

pause_menu() {
  printf '\n按 Enter 返回菜单...'
  read -r _
}

menu_header() {
  clear 2>/dev/null || true

  local blue='' green='' red='' reset=''
  local installed service_state autostart_state rule_count

  if [[ -t 1 ]]; then
    blue=$'\033[1;34m'
    green=$'\033[1;32m'
    red=$'\033[1;31m'
    reset=$'\033[0m'
  fi

  if [[ -x "$SELF_INSTALL" && -f "$SERVICE_FILE" ]]; then
    installed="已安装"
  else
    installed="未安装"
  fi

  service_state="$(systemctl is-active "$PROGRAM.service" 2>/dev/null || true)"
  autostart_state="$(systemctl is-enabled "$PROGRAM.service" 2>/dev/null || true)"
  rule_count="$(rules_count)"

  printf '========================================\n'
  printf '        nft-forward 转发管理工具\n'
  printf '========================================\n'
  printf '版本         : %s%s%s\n' "$blue" "$VERSION" "$reset"

  if [[ "$installed" == "已安装" ]]; then
    printf '安装状态     : %s%s%s\n' "$green" "$installed" "$reset"
  else
    printf '安装状态     : %s%s%s\n' "$red" "$installed" "$reset"
  fi

  if [[ "$service_state" == "active" ]]; then
    printf '运行状态     : %s运行中%s\n' "$green" "$reset"
  else
    printf '运行状态     : %s未运行%s\n' "$red" "$reset"
  fi

  if [[ "$autostart_state" == "enabled" ]]; then
    printf '开机自启     : %s已开启%s\n' "$green" "$reset"
  else
    printf '开机自启     : %s未开启%s\n' "$red" "$reset"
  fi

  printf '转发规则数量 : %s%s%s\n' "$blue" "$rule_count" "$reset"
  printf '%s\n' '----------------------------------------'
}

interactive_install_update() {
  cmd_install
}

interactive_add() {
  local lp ip tp
  printf '请输入监听端口: '
  read -r lp
  printf '请输入目标 IP（IPv4 或 IPv6）: '
  read -r ip
  printf '请输入目标端口 [默认与监听端口相同]: '
  read -r tp
  [[ -n "$tp" ]] || tp="$lp"
  cmd_add "$lp" "$ip" "$tp"
}

interactive_add_dual() {
  local lp ip4 ip6 tp
  printf '请输入监听端口: '
  read -r lp
  printf '请输入目标 IPv4 地址: '
  read -r ip4
  printf '请输入目标 IPv6 地址: '
  read -r ip6
  printf '请输入目标端口 [默认与监听端口相同]: '
  read -r tp
  [[ -n "$tp" ]] || tp="$lp"
  cmd_add_dual "$lp" "$ip4" "$ip6" "$tp"
}

interactive_del() {
  local lp fam
  cmd_list
  printf '\n请输入要删除的监听端口: '
  read -r lp
  printf '删除哪个地址族？[all/4/6，默认 all]: '
  read -r fam
  [[ -n "$fam" ]] || fam="all"
  cmd_del "$lp" "$fam"
}

interactive_clear() {
  local confirm
  printf '确认清空全部转发配置和当前规则？[y/N]: '
  read -r confirm
  case "$confirm" in
    y|Y|yes|YES) cmd_clear ;;
    *) log "已取消。" ;;
  esac
}

interactive_flush() {
  local confirm
  printf '确认仅清除当前 nftables 转发规则并保留配置？[y/N]: '
  read -r confirm
  case "$confirm" in
    y|Y|yes|YES) flush_live ;;
    *) log "已取消。" ;;
  esac
}

interactive_logs() {
  local lines
  printf '查看最近多少行日志？[100]: '
  read -r lines
  [[ -n "$lines" ]] || lines=100
  cmd_logs "$lines"
}

interactive_uninstall() {
  local confirm keep
  printf '确认卸载 nft-forward？[y/N]: '
  read -r confirm
  case "$confirm" in
    y|Y|yes|YES)
      printf '是否保留配置文件 %s？[y/N]: ' "$CONFIG_FILE"
      read -r keep
      case "$keep" in
        y|Y|yes|YES) cmd_uninstall --keep-config ;;
        *) cmd_uninstall ;;
      esac
      ;;
    *) log "已取消。" ;;
  esac
}

interactive_menu() {
  need_root
  command -v systemctl >/dev/null 2>&1 || die "交互管理模式需要 systemd。"
  ensure_config

  while true; do
    menu_header

    cat <<'EOF_MENU'
  1) 安装 / 更新 nft-forward

  2) 查看转发规则
  3) 添加 / 修改单地址规则
  4) 添加 / 修改双栈规则
  5) 删除转发规则
  6) 清空全部转发规则

  7) 应用 / 重载转发规则
  8) 启动 nft-forward
  9) 停止 nft-forward
 10) 重启 nft-forward
 11) 查看详细状态
 12) 查看运行日志

 13) 开启开机自启
 14) 关闭开机自启
 15) 临时清除当前规则（保留配置）

 16) 卸载 nft-forward
  0) 退出
EOF_MENU

    printf '\n请选择 [0-16]: '
    local choice
    read -r choice
    printf '\n'

    case "$choice" in
      1) interactive_install_update; pause_menu ;;
      2) cmd_list; pause_menu ;;
      3) interactive_add; pause_menu ;;
      4) interactive_add_dual; pause_menu ;;
      5) interactive_del; pause_menu ;;
      6) interactive_clear; pause_menu ;;
      7) apply_rules; pause_menu ;;
      8) cmd_start; pause_menu ;;
      9) cmd_stop; pause_menu ;;
      10) cmd_restart; pause_menu ;;
      11) cmd_status; pause_menu ;;
      12) interactive_logs; pause_menu ;;
      13) cmd_enable; pause_menu ;;
      14) cmd_disable; pause_menu ;;
      15) interactive_flush; pause_menu ;;
      16) interactive_uninstall; return 0 ;;
      0|q|Q) return 0 ;;
      *) warn "无效选择: $choice"; pause_menu ;;
    esac
  done
}

main() {
  if [[ $# -eq 0 ]]; then
    interactive_menu
    exit 0
  fi

  local cmd="$1"
  shift || true

  case "$cmd" in
    menu)     interactive_menu ;;
    install)  cmd_install "$@" ;;
    add)      cmd_add "$@" ;;
    add-dual) cmd_add_dual "$@" ;;
    del|delete|rm) cmd_del "$@" ;;
    list|ls)  cmd_list "$@" ;;
    apply|reload) apply_rules "$@" ;;
    flush)    flush_live "$@" ;;
    clear)    cmd_clear "$@" ;;
    start)    cmd_start "$@" ;;
    stop)     cmd_stop "$@" ;;
    restart)  cmd_restart "$@" ;;
    enable)   cmd_enable "$@" ;;
    disable)  cmd_disable "$@" ;;
    status)   cmd_status "$@" ;;
    logs|log) cmd_logs "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help|-h|--help) usage ;;
    version|--version) echo "$PROGRAM $VERSION" ;;
    *)
      warn "未知参数: $cmd"
      printf '\n'
      interactive_menu
      ;;
  esac
}

main "$@"
