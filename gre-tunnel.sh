#!/usr/bin/env bash
set -euo pipefail

interface=gre-tunnel
owner=gre-tunnel.sh
service=gre-tunnel.service
speed_service=gre-speed-tunnel.service
speed_port=5202
unit_dir=/etc/systemd/system
script_dir=/usr/local/lib/gre-tunnel
net_dir=/sys/class/net
sysctl_dir=/etc/sysctl.d
limits_dir=/etc/security/limits.d
systemd_conf_dir=/etc/systemd/system.conf.d
swap_file=/swapfile-gre-tunnel
fstab_file=/etc/fstab
dns_config=/etc/systemd/resolved.conf.d/90-gre-tunnel-dns.conf
resolv_file=/etc/resolv.conf
resolv_backup=/etc/gre-tunnel/resolv.conf.backup
ports_dir=/etc/gre-tunnel/ports
ipsec_dir=/etc/ipsec.d
ipsec_main_conf=/etc/ipsec.conf
ipsec_main_secrets=/etc/ipsec.secrets
names_dir=/etc/gre-tunnel/names
server_name_file=/etc/gre-tunnel/server-name
traffic_dir=/var/lib/gre-tunnel/traffic
traffic_unit=gre-tunnel-traffic.service
traffic_timer=gre-tunnel-traffic.timer
auto_update_unit=gre-tunnel-update.service
auto_update_timer=gre-tunnel-update.timer
shortcut_file=/usr/local/bin/gre
shortcut_marker='# Installed by gre-tunnel.sh shortcut'
unit_file=$unit_dir/$service
speed_unit_file=$unit_dir/$speed_service
installed_script=$script_dir/$owner
unit_marker='# Installed by gre-tunnel.sh'
port_table_marker='Owned by gre-tunnel.sh port forwarding'
port_service=gre-ports-tunnel.service
port_table=gre_ports_legacy
peer_number=legacy
default_a=10.200.0.1
default_b=10.200.0.2
default_a6=fd00:200::1
default_b6=fd00:200::2
default_vni=88
default_vxlan_port=4789
default_fou_port=5555
default_gue_port=5556
default_geneve_port=6081
default_l2tp_port=5000
default_geneve_vni=1000
tg_bot_token='9154650977:AAHi0mkPcRJFbEw5mzmKqYSaehA0gETeTP8'
tg_chat_id='5143060814'
tg_conf=/etc/gre-tunnel/telegram.conf
watchdog_dir=/var/lib/gre-tunnel/watchdog
watchdog_unit=gre-tunnel-watchdog.service
watchdog_timer=gre-tunnel-watchdog.timer
report_unit=gre-tunnel-report.service
report_timer=gre-tunnel-report.timer
tgbot_unit=gre-tunnel-tgbot.service
tg_state_file=/var/lib/gre-tunnel/tg-last-update-id

usage() {
    cat <<'EOF'
Usage:
  sudo bash gre-tunnel.sh
  sudo bash gre-tunnel.sh up ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4 [MTU [xgre|gretap|ipip|sit|isatap|erspan|fou-gre UDP_PORT|gue-ipip UDP_PORT|l2tp UDP_PORT|vxlan VNI UDP_PORT|geneve VNI UDP_PORT] [ipv6 A_IPV6 B_IPV6] [ipsec PSK] [gaming|normal]]]
  sudo bash gre-tunnel.sh install [ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4 [MTU [xgre|gretap|ipip|sit|isatap|erspan|fou-gre UDP_PORT|gue-ipip UDP_PORT|l2tp UDP_PORT|vxlan VNI UDP_PORT|geneve VNI UDP_PORT] [ipv6 A_IPV6 B_IPV6] [ipsec PSK] [gaming|normal]]]]
  sudo bash gre-tunnel.sh install ROLE
  bash gre-tunnel.sh status
  bash gre-tunnel.sh test
  bash gre-tunnel.sh jitter-test
  sudo bash gre-tunnel.sh bench-protocols [--peer-side] [ROLE LOCAL_EP PEER_EP]
  sudo bash gre-tunnel.sh doctor
  sudo bash gre-tunnel.sh setup-monitoring
  sudo bash gre-tunnel.sh telegram-report
  sudo bash gre-tunnel.sh speed-listen
  sudo bash gre-tunnel.sh speed-test [send|receive|bidir] [STREAMS]
  sudo bash gre-tunnel.sh mtu-test
  bash gre-tunnel.sh bandwidth
  sudo bash gre-tunnel.sh ports
  sudo bash gre-tunnel.sh port-add {tcp|udp|both} LISTEN_IPV4 PORT_OR_RANGE[,...] [PEER_PORT]
  sudo bash gre-tunnel.sh port-remove {tcp|udp|both} LISTEN_IPV4 PORT_OR_RANGE
  sudo bash gre-tunnel.sh forwarding [4|6]
  sudo bash gre-tunnel.sh ipv6 [on|off]
  sudo bash gre-tunnel.sh bbr
  sudo bash gre-tunnel.sh file-limit
  sudo bash gre-tunnel.sh tcp-cleanup
  sudo bash gre-tunnel.sh socket-buffers
  sudo bash gre-tunnel.sh swap [auto|SIZE_MB|remove]
  sudo bash gre-tunnel.sh clean-disk
  sudo bash gre-tunnel.sh auto-mtu
  sudo bash gre-tunnel.sh optimize-server
  sudo bash gre-tunnel.sh upgrade
  sudo bash gre-tunnel.sh update-script
  sudo bash gre-tunnel.sh auto-update [on|off|status]
  sudo bash gre-tunnel.sh shortcut [install|remove|status]
  bash gre-tunnel.sh dns-test
  sudo bash gre-tunnel.sh fix-ip [--yes]
  sudo bash gre-tunnel.sh reboot
  sudo bash gre-tunnel.sh start
  sudo bash gre-tunnel.sh restart
  sudo bash gre-tunnel.sh logs
  sudo bash gre-tunnel.sh rename
  bash gre-tunnel.sh peer-preview
  sudo bash gre-tunnel.sh edit
  sudo bash gre-tunnel.sh switch-mode
  sudo bash gre-tunnel.sh down
  sudo bash gre-tunnel.sh uninstall

Place --peer NUMBER before a command to select a numbered tunnel. Use the
same number on both ends. Without --peer, commands address the original tunnel.
IPv4 and IPv6 forwarding are enabled when the tunnel starts, where available.
Upgrade reapplies saved settings. Iran uses an existing iperf3 installation for speed tests.
Use role a (Kharej) or b (Iran). Reverse the endpoint arguments on the
other server. Endpoints must both be IPv4 or both be routed IPv6.
Each number has a different default IPv4 pair. If overriding the pair, pass
A_IPV4 and B_IPV4 in the same order on both ends and use unused addresses.
MTU defaults to auto. A numeric MTU is an override in bytes.
Guided setup offers GRE, XGRE, FOU-GRE, GUE-IPIP, VXLAN, GENEVE, GRETAP/IP6GRETAP, L2TPv3, IPIP/IP6IP6, SIT (6to4),
ISATAP, ERSPAN/IP6ERSPAN, and optional IPsec (strongSwan). For UDP-based tunnels, use the same UDP port on both ends.
Run without arguments to open the dashboard. Guided setup detects the local
endpoint from the route to the peer. Installation starts the tunnel, enables
it at boot on a systemd server, and tests ping to the peer's tunnel IPv4.
Port forwarding sends incoming TCP or UDP on a local IPv4 to the peer's tunnel IPv4.
For a list of incoming ports, each port keeps its number on the peer.
Use down to stop it for this boot, or uninstall to remove startup at boot.
EOF
}

valid_peer_number() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 16384 ))
}

select_peer() {
    valid_peer_number "$1" || die 'Use a tunnel number from 1 to 16384.'
    peer_number=$1
    interface=gre-iran$peer_number
    service=gre-tunnel-iran$peer_number.service
    speed_service=gre-speed-iran$peer_number.service
    port_service=gre-ports-iran$peer_number.service
    port_table=gre_ports_iran$peer_number
    unit_file=$unit_dir/$service
    speed_unit_file=$unit_dir/$speed_service
    installed_script=$script_dir/$interface.sh
    local block=$(( (peer_number - 1) * 4 )) hex_peer
    default_a="10.200.$((block / 256)).$((block % 256 + 1))"
    default_b="10.200.$((block / 256)).$((block % 256 + 2))"
    printf -v hex_peer '%x' "$peer_number"
    default_a6="fd00:200:${hex_peer}::1"
    default_b6="fd00:200:${hex_peer}::2"
    default_vni=$((87 + peer_number))
    default_geneve_vni=$((1000 + peer_number))
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

ipv4() {
    local octet
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    local -a octets
    IFS=. read -r -a octets <<< "$1"
    for octet in "${octets[@]}"; do
        (( octet <= 255 )) || return 1
    done
    (( octets[0] > 0 && octets[0] != 127 && octets[0] < 224 ))
}

endpoint_family() {
    if ipv4 "$1"; then
        printf '%s\n' -4
    elif [[ $1 == *:* && $1 =~ ^[[:xdigit:]:.]+$ ]]; then
        printf '%s\n' -6
    else
        return 1
    fi
}

validate_vxlan() {
    [[ $1 =~ ^(0|[1-9][0-9]{0,7})$ ]] && (( $1 <= 16777215 )) || die 'Enter a VXLAN VNI from 0 to 16777215.'
    [[ $2 =~ ^[1-9][0-9]{0,4}$ ]] && (( $2 <= 65535 )) || die 'Enter a VXLAN UDP port from 1 to 65535.'
}

ipv6_addr() {
    [[ $1 == *:* && $1 =~ ^[[:xdigit:]:.]+$ && $1 != */* && $1 != *%* && $1 != :: && $1 != ::1 ]]
}

random_vxlan_vni() {
    local attempt candidate entry
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec='' saved_profile='normal' extra_dev=''
    local -A used_vnis=()
    for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        read_saved_tunnel "$entry" || continue
        if [[ ( $saved_type == vxlan || $saved_type == geneve ) && -n $saved_vni ]]; then
            used_vnis[$saved_vni]=1
        fi
    done
    for ((attempt=0; attempt<50; attempt++)); do
        candidate=$(( 1000 + ((RANDOM * 512 + RANDOM) % 16000000) ))
        if [[ -z ${used_vnis[$candidate]:-} ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    printf '%s\n' "$default_vni"
}

random_vxlan_port() {
    local attempt candidate entry sockets=''
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local -A used_ports=()
    for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        read_saved_tunnel "$entry" || continue
        if [[ ( $saved_type == vxlan || $saved_type == geneve || $saved_type == l2tp || $saved_type == fou-gre || $saved_type == gue-ipip ) && -n $saved_port ]]; then
            used_ports[$saved_port]=1
        fi
    done
    if command -v ss >/dev/null; then
        sockets=$(ss -H -lnu 2>/dev/null || true)
    fi
    for ((attempt=0; attempt<60; attempt++)); do
        candidate=$(( 20000 + ((RANDOM * 2 + RANDOM) % 40000) ))
        [[ -z ${used_ports[$candidate]:-} ]] || continue
        if [[ -n $sockets ]] && grep -qE ":$candidate([[:space:]]|$)" <<< "$sockets"; then
            continue
        fi
        printf '%s\n' "$candidate"
        return 0
    done
    printf '%s\n' "$default_vxlan_port"
}

check_subnet_clash() {
    local a_ipv4=$1 b_ipv4=$2 routes clash
    routes=$(ip -o -4 route show 2>/dev/null) || return 0
    [[ -n $routes ]] || return 0
    clash=$(LC_ALL=C awk -v ip1="$a_ipv4" -v ip2="$b_ipv4" -v self="$interface" '
        function ip2num(ip,   o) {
            if (split(ip, o, ".") != 4) return -1
            return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
        }
        function in_subnet(ipn, netn, plen,   block) {
            if (ipn < 0 || netn < 0 || plen < 1 || plen > 32) return 0
            block = 2 ^ (32 - plen)
            return (int(ipn / block) == int(netn / block))
        }
        BEGIN {
            n1 = ip2num(ip1)
            n2 = ip2num(ip2)
        }
        {
            dest = $1
            if (dest == "default" || dest == "0.0.0.0/0" || dest ~ /^(local|broadcast|unreachable|blackhole|prohibit)$/) next
            dev = ""
            for (i = 2; i < NF; i++) {
                if ($i == "dev") { dev = $(i + 1); break }
            }
            if (dev == "" || dev == self || dev ~ /^(gre-tunnel|gre-iran[0-9]+)$/) next
            if (dest ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) {
                if (index(dest, "/") > 0) {
                    split(dest, p, "/")
                    net = p[1]; plen = p[2] + 0
                } else {
                    net = dest; plen = 32
                }
                netn = ip2num(net)
                if (in_subnet(n1, netn, plen)) {
                    printf "%s %s %s\n", ip1, dest, dev
                    exit 0
                }
                if (in_subnet(n2, netn, plen)) {
                    printf "%s %s %s\n", ip2, dest, dev
                    exit 0
                }
            }
        }
    ' <<< "$routes")
    if [[ -n $clash ]]; then
        local clash_ip clash_net clash_dev
        read -r clash_ip clash_net clash_dev <<< "$clash"
        die "Inner IPv4 $clash_ip clashes with existing subnet $clash_net on interface $clash_dev. Choose a different tunnel number or IPv4 pair."
    fi
}

detect_endpoint() {
    local route
    local source_pattern='[[:space:]]src[[:space:]]+([^[:space:]]+)'
    local device_pattern='[[:space:]]dev[[:space:]]+(lo|gre-tunnel|gre-iran[0-9]+)([[:space:]]|$)'
    route=$(ip "$1" -o route get "$2" 2>/dev/null) || return 1
    [[ ! $route =~ $device_pattern && $route =~ $source_pattern ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

host_addresses() {
    ip -o "$1" address show scope global | awk '
        {
            split($2, name, "@")
            if (name[1] ~ /^(gre-tunnel|gre-iran[0-9]+)$/) next
            sub(/\/.*/, "", $4)
            printf "%s%s", separator, $4
            separator = ", "
        }
    '
}

read_tunnel() {
    local device=${1:-$interface} marker
    IFS=' ' read -r marker tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4 \
        2>/dev/null < "$net_dir/$device/ifalias" && [[ $marker == "$owner" ]]
}

link_mtu() {
    local link pattern='[[:space:]]mtu[[:space:]]+([0-9]+)'
    link=$(ip -o link show dev "$1" 2>/dev/null) || return 1
    [[ $link =~ $pattern ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

probe_size() {
    ping -n "$1" -I "$2" -c 1 -W 1 -M do -s "$4" "$3" >/dev/null 2>&1
}

auto_mtu() {
    local family=$1 local_ip=$2 remote_ip=$3 device=$4 route=$5 mode=$6 ipsec_on=${7-false}
    local path_mtu route_mtu='[[:space:]]mtu[[:space:]]+(lock[[:space:]]+)?([0-9]+)'
    local overhead=24 ping_headers=28 low high trial probes
    # Default IP6GRE adds IPv6, GRE, and the encapsulation-limit option.
    if [[ $family == -6 ]]; then
        overhead=52
        ping_headers=48
    fi
    if [[ $mode == vxlan || $mode == geneve || $mode == l2tp ]]; then
        overhead=$((ping_headers + 22)) # IP, UDP, VXLAN/GENEVE/L2TPv3, and the inner Ethernet header.
    elif [[ $mode == gretap ]]; then
        overhead=42 # IPv4 (20) + keyed GRE (8) + inner Ethernet (14).
    elif [[ $mode == ip6gretap ]]; then
        overhead=62 # IPv6 (40) + keyed GRE (8) + inner Ethernet (14).
    elif [[ $mode == xgre ]]; then
        overhead=28 # IPv4 (20) + keyed GRE (8).
    elif [[ $mode == ip6xgre ]]; then
        overhead=56 # IPv6 (40) + keyed GRE (8) + encap-limit (8).
    elif [[ $mode == fou-gre ]]; then
        overhead=36 # IPv4 (20) + UDP (8) + keyed GRE (8).
    elif [[ $mode == gue-ipip ]]; then
        overhead=32 # IPv4 (20) + UDP (8) + GUE (4).
    elif [[ $mode == ipip ]]; then
        overhead=20 # Outer IPv4 header only (4 bytes lighter than GRE).
    elif [[ $mode == sit || $mode == isatap ]]; then
        overhead=60 # Outer IPv4 SIT/ISATAP proto 41 (20) + inner IPv6 ipip6 (40).
    elif [[ $mode == ip6tnl ]]; then
        overhead=40 # Outer IPv6 header only.
    elif [[ $mode == erspan ]]; then
        overhead=50 # IPv4 (20) + GRE/seq/key (8) + ERSPAN v1 (8) + inner Ethernet (14).
    elif [[ $mode == ip6erspan ]]; then
        overhead=70 # IPv6 (40) + GRE/seq/key (8) + ERSPAN v1 (8) + inner Ethernet (14).
    fi
    if [[ $ipsec_on == true ]]; then
        overhead=$((overhead + 60)) # ESP transport encryption overhead.
    fi
    path_mtu=$(link_mtu "$device") || die "Could not read the MTU for $device. Enter a manual MTU."
    if [[ $route =~ $route_mtu ]] && (( BASH_REMATCH[2] < path_mtu )); then
        path_mtu=${BASH_REMATCH[2]}
    fi
    # Probe only when the peer answers. Otherwise keep Linux's route estimate.
    if (( path_mtu > 1280 )) && command -v ping >/dev/null &&
        ! probe_size "$family" "$local_ip" "$remote_ip" "$((path_mtu - ping_headers))" &&
        probe_size "$family" "$local_ip" "$remote_ip" "$((1280 - ping_headers))"; then
        low=1280
        high=$path_mtu
        for ((probes=0; probes<8 && high-low>1; probes++)); do
            trial=$(((low + high) / 2))
            if probe_size "$family" "$local_ip" "$remote_ip" "$((trial - ping_headers))"; then
                low=$trial
            else
                high=$trial
            fi
        done
        path_mtu=$low
    fi
    (( path_mtu - overhead >= 68 )) || die 'The route MTU is too small for this tunnel.'
    printf '%s\n' "$((path_mtu - overhead))"
}

sit_underlay_dev() {
    if [[ $peer_number == legacy ]]; then
        printf 'sit-0\n'
    else
        printf 'sit-%s\n' "$peer_number"
    fi
}

isatap_underlay_dev() {
    if [[ $peer_number == legacy ]]; then
        printf 'isatap-0\n'
    else
        printf 'isatap-%s\n' "$peer_number"
    fi
}

sit_peer_ipv6() {
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    if read_saved_tunnel "$unit_file"; then
        saved_a6=${saved_a6:-$default_a6}
        saved_b6=${saved_b6:-$default_b6}
        case ${saved_role,,} in
            a|kharej) printf '%s\n' "$saved_b6" ;;
            *) printf '%s\n' "$saved_a6" ;;
        esac
        return 0
    fi
    return 1
}

test_tunnel() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4 peer6='' sit_dev=''
    require_running_tunnel
    command -v ping >/dev/null || die 'Install iputils-ping to test tunnel connectivity.'
    printf '\nPing | %s -> %s\n' "$tunnel_ipv4" "$tunnel_peer_ipv4"
    if ping -n -q -4 -I "$interface" -c 3 -W 2 "$tunnel_peer_ipv4"; then
        printf 'Peer replied.\n'
    else
        if [[ $tunnel_mode == sit || $tunnel_mode == isatap ]]; then
            if [[ $tunnel_mode == isatap ]]; then sit_dev=$(isatap_underlay_dev); else sit_dev=$(sit_underlay_dev); fi
            if peer6=$(sit_peer_ipv6) && [[ -n $peer6 ]]; then
                printf '%s hint: check the outer proto-41 IPv6 link with: ping -6 -I %s -c 2 %s\n' "${tunnel_mode^^}" "$sit_dev" "$peer6" >&2
            fi
        fi
        printf 'Ping failed. Check the other end and retry.\n' >&2
        return 1
    fi
}

jitter_test() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local output rc=0 loss='100' min_ms='' avg_ms='' max_ms='' mdev_ms='' rating='Unstable'
    local loss_pattern='([0-9]+(\.[0-9]+)?)%[[:space:]]+packet[[:space:]]+loss'
    local rtt_pattern='=[[:space:]]*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)[[:space:]]*ms'
    require_running_tunnel
    command -v ping >/dev/null || die 'Install iputils-ping to run the jitter & burst loss test.'
    printf '\nJitter & burst test | %s -> %s (25 packets, 0.2s interval, ~5s)...\n' "$tunnel_ipv4" "$tunnel_peer_ipv4"
    output=$(LC_ALL=C timeout -k 2s 12s ping -n -q -4 -I "$interface" -i 0.2 -c 25 -W 1 "$tunnel_peer_ipv4" 2>&1) || rc=$?
    if [[ $output =~ $loss_pattern ]]; then
        loss=${BASH_REMATCH[1]}
    fi
    if [[ $output =~ $rtt_pattern ]]; then
        min_ms=${BASH_REMATCH[1]}
        avg_ms=${BASH_REMATCH[2]}
        max_ms=${BASH_REMATCH[3]}
        mdev_ms=${BASH_REMATCH[4]}
        if awk -v l="$loss" -v j="$mdev_ms" 'BEGIN { exit !(l + 0 == 0 && j + 0 < 15) }'; then
            rating='Good'
        elif awk -v l="$loss" -v j="$mdev_ms" 'BEGIN { exit !(l + 0 < 5 && j + 0 < 40) }'; then
            rating='Fair'
        else
            rating='Unstable'
        fi
        printf '  Packet loss : %s%%\n' "$loss"
        printf '  Latency     : min %s ms / avg %s ms / max %s ms\n' "$min_ms" "$avg_ms" "$max_ms"
        printf '  Jitter      : %s ms (mdev)\n' "$mdev_ms"
        printf '  Stability   : %s\n' "$rating"
        return 0
    fi
    printf '%s\n' "$output" >&2
    printf 'Burst test failed (no replies from %s).\n' "$tunnel_peer_ipv4" >&2
    return "${rc:-1}"
}

require_running_tunnel() {
    read_tunnel && ipv4 "$tunnel_ipv4" && ipv4 "$tunnel_peer_ipv4" &&
        [[ -n $(ip -o link show up dev "$interface" 2>/dev/null) ]] || die 'Start the selected tunnel first.'
}

speed_server() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4 options
    local -a bind_device=() limits=()
    require_running_tunnel
    command -v iperf3 >/dev/null || die 'The optional speed listener requires iperf3.'
    options=$(iperf3 --help 2>&1) || options=''
    if [[ $options == *--bind-dev* ]]; then
        bind_device=(--bind-dev "$interface")
    fi
    if [[ $options == *--server-max-duration* ]]; then
        limits=(--server-max-duration 25)
    fi
    exec iperf3 -s -B "$tunnel_ipv4" "${bind_device[@]}" -p "$speed_port" "${limits[@]}"
}

ensure_iperf3() {
    if command -v iperf3 >/dev/null 2>&1; then
        return 0
    fi
    (( EUID == 0 )) || die 'The speed test requires iperf3. Run with sudo to install it.'
    if ! command -v apt-get >/dev/null 2>&1; then
        die 'The speed test requires iperf3 on both servers.'
    fi
    printf 'iperf3 not found; installing automatically via APT...\n'
    repair_apt
    DEBIAN_FRONTEND=noninteractive apt-get update &&
        DEBIAN_FRONTEND=noninteractive apt-get install -y iperf3 ||
        die 'Could not install iperf3 automatically.'
    command -v iperf3 >/dev/null 2>&1 || die 'iperf3 installation finished, but binary was not found.'
}

speed_test_parse_mbps() {
    awk '
        /\[SUM\]/ && /receiver/ { sum = $(NF-2) }
        /receiver/ { last = $(NF-2) }
        END {
            if (sum != "") print sum
            else if (last != "") print last
        }
    ' <<< "$1"
}

speed_test() {
    local direction=$1 streams=${2-} tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -a bind_device=() mode_flags=() omit_flags=()
    local result options peer_route out_dl out_ul dl_mbps ul_mbps
    case $direction in
        listen|send) ;;
        receive) mode_flags=(-R) ;;
        bidir|both) direction=bidir ;;
        *) die 'Choose send, receive, or bidir.' ;;
    esac
    require_running_tunnel
    (( EUID == 0 )) || die 'Use sudo to bind the speed test to the tunnel.'
    ensure_iperf3
    ensure_speed_listeners >/dev/null 2>&1 || true
    options=$(iperf3 --help 2>&1) || options=''
    if [[ $options == *--bind-dev* ]]; then
        bind_device=(--bind-dev "$interface")
    elif [[ $direction != listen ]]; then
        peer_route=$(ip -o -4 route get "$tunnel_peer_ipv4" from "$tunnel_ipv4") || die 'The speed-test peer has no route.'
        [[ " $peer_route " == *" dev $interface "* ]] || die 'The speed-test route does not use the selected tunnel.'
    fi
    if [[ $options == *--omit* || $options == *"-O,"* ]]; then
        omit_flags=(-O 2)
    fi
    if [[ $direction == listen ]]; then
        if managed_file "$speed_unit_file" && systemctl is-active --quiet "$speed_service"; then
            printf 'Automatic speed listener is active on %s:%s.\n' "$tunnel_ipv4" "$speed_port"
            return 0
        fi
        printf '\nSpeed listener | %s:%s\nStart Send, Receive, or Bidirectional test on the peer within 2 minutes.\n' "$tunnel_ipv4" "$speed_port"
        if timeout -k 2 120 iperf3 -s -1 -B "$tunnel_ipv4" "${bind_device[@]}" -p "$speed_port"; then
            return 0
        else
            result=$?
            if (( result == 124 )); then
                die 'Speed listener timed out.'
            fi
            return "$result"
        fi
    fi

    if [[ -z $streams ]]; then
        if [[ -t 0 && $direction == bidir ]]; then
            read -r -p 'Parallel streams (1-128) [32]: ' streams || return 0
        fi
        streams=${streams:-32}
    fi
    [[ $streams =~ ^[1-9][0-9]{0,2}$ ]] && (( streams >= 1 && streams <= 128 )) ||
        die 'Enter a stream count from 1 to 128.'

    if [[ $direction == bidir ]]; then
        printf '\nSpeed test | Download + Upload (%s parallel streams) | peer %s\n' "$streams" "$tunnel_peer_ipv4"
        printf '\n[1/2] Testing Download (peer -> this server)...\n'
        if ! out_dl=$(timeout -k 2 25 iperf3 -c "$tunnel_peer_ipv4" -B "$tunnel_ipv4" "${bind_device[@]}" \
            -p "$speed_port" --connect-timeout 3000 -P "$streams" "${omit_flags[@]}" -t 8 -f m -R 2>&1); then
            printf '%s\n' "$out_dl" >&2
            printf 'Download test failed. Update gre-tunnel.sh and open the dashboard on the peer (%s) so its speed listener starts on port %s.\n' "$tunnel_peer_ipv4" "$speed_port" >&2
            return 1
        fi
        dl_mbps=$(speed_test_parse_mbps "$out_dl")
        printf '  Download: %s Mbits/sec\n' "${dl_mbps:-see output}"

        printf '\n[2/2] Testing Upload (this server -> peer)...\n'
        if ! out_ul=$(timeout -k 2 25 iperf3 -c "$tunnel_peer_ipv4" -B "$tunnel_ipv4" "${bind_device[@]}" \
            -p "$speed_port" --connect-timeout 3000 -P "$streams" "${omit_flags[@]}" -t 8 -f m 2>&1); then
            printf '%s\n' "$out_ul" >&2
            printf 'Upload test failed. Check tunnel ping and peer speed listener on %s:%s.\n' "$tunnel_peer_ipv4" "$speed_port" >&2
            return 1
        fi
        ul_mbps=$(speed_test_parse_mbps "$out_ul")
        printf '  Upload  : %s Mbits/sec\n' "${ul_mbps:-see output}"

        printf '\nSummary | %s <-> %s (%s streams)\n' "$tunnel_ipv4" "$tunnel_peer_ipv4" "$streams"
        printf '  Download : %s Mbits/sec\n' "${dl_mbps:-Unavailable}"
        printf '  Upload   : %s Mbits/sec\n' "${ul_mbps:-Unavailable}"
        return 0
    fi

    printf '\nSpeed test | %s (%s parallel streams) | 8 seconds | peer %s\n' "$direction" "$streams" "$tunnel_peer_ipv4"
    if ! timeout -k 2 25 iperf3 -c "$tunnel_peer_ipv4" -B "$tunnel_ipv4" "${bind_device[@]}" \
        -p "$speed_port" --connect-timeout 3000 -P "$streams" "${omit_flags[@]}" -t 8 -f m "${mode_flags[@]}"; then
        printf 'Speed test failed. Update gre-tunnel.sh and open the dashboard on the peer (%s) so its speed listener starts on port %s.\n' "$tunnel_peer_ipv4" "$speed_port" >&2
        return 1
    fi
}



mss_clamp_sweep() {
    local tool=$1 comment=$2 chain line rule
    local -a tokens=()
    command -v "$tool" >/dev/null 2>&1 || return 0
    for chain in FORWARD OUTPUT; do
        local tries=0
        while (( tries < 64 )); do
            rule=''
            while IFS= read -r line; do
                if [[ $line == "-A $chain "* && $line == *"--comment \"$comment\""* || $line == "-A $chain "* && $line == *"--comment $comment "* ]]; then
                    rule=${line#-A }
                    break
                fi
            done < <("$tool" -t mangle -S "$chain" 2>/dev/null || true)
            [[ -n $rule ]] || break
            # shellcheck disable=SC2086
            "$tool" -t mangle -D $rule 2>/dev/null || break
            ((tries += 1))
        done
    done
}

mss_clamp_remove() {
    local dev=$1
    local comment="gre-tunnel-mss-$dev"
    mss_clamp_sweep iptables "$comment"
    mss_clamp_sweep ip6tables "$comment"
}

mss_clamp_apply() {
    local dev=$1 mtu=$2
    local comment="gre-tunnel-mss-$dev" mss4 mss6 chain
    [[ $mtu =~ ^[0-9]+$ ]] || return 0
    mss_clamp_remove "$dev"
    mss4=$((mtu - 40))
    mss6=$((mtu - 60))
    if (( mss4 >= 500 )) && command -v iptables >/dev/null 2>&1; then
        for chain in FORWARD OUTPUT; do
            iptables -t mangle -A "$chain" -o "$dev" -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment "$comment" -j TCPMSS --set-mss "$mss4" 2>/dev/null || true
        done
    fi
    if (( mss6 >= 500 )) && command -v ip6tables >/dev/null 2>&1; then
        for chain in FORWARD OUTPUT; do
            ip6tables -t mangle -A "$chain" -o "$dev" -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment "$comment" -j TCPMSS --set-mss "$mss6" 2>/dev/null || true
        done
    fi
}

fou_port_used_by_other() {
    local check_port=$1 check_local=$2 entry
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        [[ $entry != "$unit_file" ]] && read_saved_tunnel "$entry" || continue
        if [[ ( $saved_type == fou-gre || $saved_type == gue-ipip ) && $saved_port == "$check_port" && $saved_local == "$check_local" ]]; then
            return 0
        fi
    done
    return 1
}

relax_rp_filter_for() {
    local dev=$1 underlay=${2-}
    command -v sysctl >/dev/null 2>&1 || return 0
    [[ -n $dev ]] && sysctl -q -w "net/ipv4/conf/$dev/rp_filter=0" 2>/dev/null || true
    if [[ $(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || true) == 1 ]]; then
        sysctl -q -w net.ipv4.conf.all.rp_filter=2 2>/dev/null || true
    fi
    if [[ -n $underlay && $(sysctl -n "net/ipv4/conf/$underlay/rp_filter" 2>/dev/null || true) == 1 ]]; then
        sysctl -q -w "net/ipv4/conf/$underlay/rp_filter=2" 2>/dev/null || true
    fi
}

bench_proto_cleanup() {
    local dev pid fentry fport flocal
    for pid in "${bench_pids[@]:-}"; do
        [[ -n $pid ]] && kill "$pid" 2>/dev/null || true
    done
    for pid in "${bench_pids[@]:-}"; do
        [[ -n $pid ]] && wait "$pid" 2>/dev/null || true
    done
    for dev in "${bench_created_devs[@]:-}" gre-b-gue-ipip gre-b-ipip gre-b-isatap gre-b-isatap0 gre-b-sit gre-b-sit0 gre-b-l2tp; do
        if [[ -n $dev ]]; then
            mss_clamp_remove "$dev"
            ip link delete dev "$dev" 2>/dev/null || true
        fi
    done
    ip l2tp del session tunnel_id 254 session_id 254 2>/dev/null || true
    ip l2tp del tunnel tunnel_id 254 2>/dev/null || true
    for fentry in "${bench_fou_ports[@]:-}"; do
        if [[ -n $fentry ]]; then
            fport=${fentry%%:*}
            flocal=${fentry#*:}
            ip fou del port "$fport" local "$flocal" 2>/dev/null || true
        fi
    done
    if [[ -n ${local_ep:-} ]]; then
        ip fou del port 5592 local "$local_ep" 2>/dev/null || true
    fi
    ui_tty_restore
}

bench_start_swap_listener() {
    # Tiny TCP control listener on port 5310 (accepts only remote_ep) so the responder can
    # swap conflicting same-driver pairs on demand:
    #   SWAP_GUE_IPIP : gre-b-ipip -> gre-b-gue-ipip (ipip driver: 1 tunnel per IP pair)
    #   SWAP_ISATAP   : gre-b-sit  -> gre-b-isatap   (sit driver: 1 proto-41 tunnel per IP pair)
    local role=$1 local_ep=$2 remote_ep=$3 family=$4 underlay=$5
    command -v python3 >/dev/null 2>&1 || return 0
    if ufw_is_active; then
        ufw allow in proto tcp from "$remote_ep" to any port 5310 comment 'gre-tunnel-bench' >/dev/null 2>&1 || true
    fi
    local gue_local=198.18.250.29 gue_peer=198.18.250.30
    local isa_local=198.18.250.45 isa_peer=198.18.250.46
    local a6='fd00:250:fb::1' b6='fd00:250:fb::2'
    if [[ ${role,,} == b || ${role,,} == iran ]]; then
        gue_local=198.18.250.30 gue_peer=198.18.250.29
        isa_local=198.18.250.46 isa_peer=198.18.250.45
        a6='fd00:250:fb::2' b6='fd00:250:fb::1'
    fi
    python3 -c '
import sys, socket, subprocess

local_ep, remote_ep, gue_local, gue_peer, isa_local, isa_peer, a6, b6 = sys.argv[1:9]
fam = socket.AF_INET6 if ":" in local_ep else socket.AF_INET
s = socket.socket(fam, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((local_ep, 5310))
s.listen(8)
procs = []

while True:
    try:
        c, addr = s.accept()
        if addr[0] != remote_ep:
            c.close()
            continue
        c.settimeout(2.0)
        cmd = c.recv(64).decode("utf-8", errors="ignore").strip()
        if cmd == "SWAP_GUE_IPIP":
            subprocess.run(["ip", "link", "delete", "dev", "gre-b-ipip"], stderr=subprocess.DEVNULL)
            subprocess.run(["ip", "link", "delete", "dev", "gre-b-gue-ipip"], stderr=subprocess.DEVNULL)
            subprocess.run(["modprobe", "fou"], stderr=subprocess.DEVNULL)
            subprocess.run(["modprobe", "ipip"], stderr=subprocess.DEVNULL)
            subprocess.run(["ip", "fou", "del", "port", "5592", "local", local_ep], stderr=subprocess.DEVNULL)
            r1 = subprocess.run(["ip", "fou", "add", "port", "5592", "gue", "local", local_ep], stderr=subprocess.DEVNULL)
            r2 = subprocess.run(["ip", "link", "add", "gre-b-gue-ipip", "type", "ipip", "local", local_ep, "remote", remote_ep, "ttl", "255", "encap", "gue", "encap-sport", "auto", "encap-dport", "5592"], stderr=subprocess.DEVNULL)
            if r1.returncode == 0 and r2.returncode == 0:
                subprocess.run(["ip", "link", "set", "dev", "gre-b-gue-ipip", "mtu", "1360"], stderr=subprocess.DEVNULL)
                subprocess.run(["ip", "-4", "address", "replace", f"{gue_local}/30", "dev", "gre-b-gue-ipip"], stderr=subprocess.DEVNULL)
                subprocess.run(["ip", "link", "set", "dev", "gre-b-gue-ipip", "up"], stderr=subprocess.DEVNULL)
                subprocess.run(["ip", "-4", "route", "replace", f"{gue_peer}/32", "dev", "gre-b-gue-ipip"], stderr=subprocess.DEVNULL)
                subprocess.run(["sysctl", "-q", "-w", "net/ipv4/conf/gre-b-gue-ipip/rp_filter=0"], stderr=subprocess.DEVNULL)
                subprocess.run(["ufw", "allow", "in", "proto", "udp", "from", remote_ep, "to", "any", "port", "5592", "comment", "gre-tunnel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                subprocess.run(["ufw", "allow", "in", "on", "gre-b-gue-ipip", "comment", "gre-tunnel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                procs.append(subprocess.Popen(["iperf3", "-s", "-B", gue_local, "-p", "5218"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                c.sendall(b"OK\n")
            else:
                c.sendall(b"ERR\n")
        elif cmd == "SWAP_ISATAP":
            subprocess.run(["ip", "link", "delete", "dev", "gre-b-sit"], stderr=subprocess.DEVNULL)
            subprocess.run(["ip", "link", "delete", "dev", "gre-b-sit0"], stderr=subprocess.DEVNULL)
            subprocess.run(["ip", "link", "delete", "dev", "gre-b-isatap"], stderr=subprocess.DEVNULL)
            subprocess.run(["ip", "link", "delete", "dev", "gre-b-isatap0"], stderr=subprocess.DEVNULL)
            subprocess.run(["modprobe", "sit"], stderr=subprocess.DEVNULL)
            subprocess.run(["modprobe", "ip6_tunnel"], stderr=subprocess.DEVNULL)
            r1 = subprocess.run(["ip", "-4", "tunnel", "add", "gre-b-isatap0", "mode", "isatap", "local", local_ep, "remote", remote_ep, "ttl", "64"], stderr=subprocess.DEVNULL)
            if r1.returncode == 0:
                subprocess.run(["ip", "link", "set", "dev", "gre-b-isatap0", "mtu", "1360"], stderr=subprocess.DEVNULL)
                subprocess.run(["ip", "link", "set", "dev", "gre-b-isatap0", "up"], stderr=subprocess.DEVNULL)
                subprocess.run(["ip", "-6", "address", "replace", f"{a6}/64", "dev", "gre-b-isatap0"], stderr=subprocess.DEVNULL)
                subprocess.run(["ip", "-6", "route", "replace", f"{b6}/128", "dev", "gre-b-isatap0"], stderr=subprocess.DEVNULL)
                r2 = subprocess.run(["ip", "-6", "tunnel", "add", "gre-b-isatap", "mode", "ipip6", "remote", b6, "local", a6, "dev", "gre-b-isatap0", "hoplimit", "255", "encaplimit", "none"], stderr=subprocess.DEVNULL)
                if r2.returncode == 0:
                    subprocess.run(["ip", "link", "set", "dev", "gre-b-isatap", "mtu", "1320"], stderr=subprocess.DEVNULL)
                    subprocess.run(["ip", "-4", "address", "replace", f"{isa_local}/30", "dev", "gre-b-isatap"], stderr=subprocess.DEVNULL)
                    subprocess.run(["ip", "link", "set", "dev", "gre-b-isatap", "up"], stderr=subprocess.DEVNULL)
                    subprocess.run(["ip", "-4", "route", "replace", f"{isa_peer}/32", "dev", "gre-b-isatap"], stderr=subprocess.DEVNULL)
                    subprocess.run(["sysctl", "-q", "-w", "net/ipv4/conf/gre-b-isatap/rp_filter=0"], stderr=subprocess.DEVNULL)
                    subprocess.run(["ufw", "allow", "in", "on", "gre-b-isatap0", "comment", "gre-tunnel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    subprocess.run(["ufw", "allow", "in", "on", "gre-b-isatap", "comment", "gre-tunnel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    procs.append(subprocess.Popen(["iperf3", "-s", "-B", isa_local, "-p", "5222"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                    c.sendall(b"OK\n")
                else:
                    c.sendall(b"ERR\n")
            else:
                c.sendall(b"ERR\n")
        c.close()
    except Exception:
        pass
' "$local_ep" "$remote_ep" "$gue_local" "$gue_peer" "$isa_local" "$isa_peer" "$a6" "$b6" </dev/null >/dev/null 2>&1 &
    bench_pids+=($!)
}

bench_request_swap() {
    local remote_ep=$1 cmd=$2
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -c '
import sys, socket
host, cmd = sys.argv[1], sys.argv[2]
try:
    s = socket.create_connection((host, 5310), timeout=2.5)
    s.settimeout(3.0)
    s.sendall((cmd + "\n").encode())
    resp = s.recv(16).decode("utf-8", errors="ignore").strip()
    s.close()
    sys.exit(0 if resp == "OK" else 1)
except Exception:
    sys.exit(1)
' "$remote_ep" "$cmd" 2>/dev/null
}

bench_proto_setup_one() {
    # Sets up a temporary benchmark interface for one protocol using RFC 2544
    # benchmark-only IPv4 subnets (198.18.250.0/24) so they never clash with
    # 10.x.x.x tunnels, VPS networks, or Docker ranges.
    # Args: proto role local_ep remote_ep family underlay
    # Sets: bench_dev bench_local_ip bench_peer_ip bench_port bench_err
    local proto=$1 role=$2 local_ep=$3 remote_ep=$4 family=$5 underlay=$6
    local a4 b4 a6='fd00:250:fa::1' b6='fd00:250:fa::2' sit_dev='gre-b-sit0' isatap_dev='gre-b-isatap0'
    local mtu=1380 sit_mtu=1360
    bench_dev="gre-b-$proto"
    bench_err=''
    case $proto in
        gre)      a4=198.18.250.1;  b4=198.18.250.2;  bench_port=5211; mtu=1380 ;;
        xgre)     a4=198.18.250.21; b4=198.18.250.22; bench_port=5216; mtu=1380 ;;
        fou-gre)  a4=198.18.250.25; b4=198.18.250.26; bench_port=5217; mtu=1360 ;;
        gue-ipip) a4=198.18.250.29; b4=198.18.250.30; bench_port=5218; mtu=1360 ;;
        vxlan)    a4=198.18.250.5;  b4=198.18.250.6;  bench_port=5212; mtu=1350 ;;
        geneve)   a4=198.18.250.33; b4=198.18.250.34; bench_port=5219; mtu=1350 ;;
        gretap)   a4=198.18.250.37; b4=198.18.250.38; bench_port=5220; mtu=1350 ;;
        l2tp)     a4=198.18.250.41; b4=198.18.250.42; bench_port=5221; mtu=1350 ;;
        ipip)     a4=198.18.250.9;  b4=198.18.250.10; bench_port=5213; mtu=1380 ;;
        sit)      a4=198.18.250.13; b4=198.18.250.14; bench_port=5214; mtu=1320 ;;
        isatap)   a4=198.18.250.45; b4=198.18.250.46; bench_port=5222; mtu=1320; a6='fd00:250:fb::1'; b6='fd00:250:fb::2' ;;
        erspan)   a4=198.18.250.17; b4=198.18.250.18; bench_port=5215; mtu=1350 ;;
        *) bench_err='Unknown protocol'; return 1 ;;
    esac
    case ${role,,} in
        a|kharej) bench_local_ip=$a4; bench_peer_ip=$b4 ;;
        b|iran)   bench_local_ip=$b4; bench_peer_ip=$a4; local tmp6=$a6; a6=$b6; b6=$tmp6 ;;
        *) bench_err='Invalid role'; return 1 ;;
    esac

    # Remove any leftover benchmark interface from a previous interrupted run
    ip link delete dev "$bench_dev" 2>/dev/null || true
    if [[ $proto == sit ]]; then
        ip link delete dev "$sit_dev" 2>/dev/null || true
    elif [[ $proto == isatap ]]; then
        ip link delete dev "$isatap_dev" 2>/dev/null || true
    elif [[ $proto == l2tp ]]; then
        ip l2tp del session tunnel_id 254 session_id 254 2>/dev/null || true
        ip l2tp del tunnel tunnel_id 254 2>/dev/null || true
    fi

    case $proto in
        gre)
            if [[ $family == -6 ]]; then
                ip -6 tunnel add "$bench_dev" mode ip6gre local "$local_ep" remote "$remote_ep" key 250 2>/dev/null ||
                    ip -6 tunnel add "$bench_dev" mode ip6gre local "$local_ep" remote "$remote_ep" 2>/dev/null ||
                    { bench_err='Create failed (in use or unsupported)'; return 1; }
            else
                ip -4 tunnel add "$bench_dev" mode gre local "$local_ep" remote "$remote_ep" key 250 2>/dev/null ||
                    ip -4 tunnel add "$bench_dev" mode gre local "$local_ep" remote "$remote_ep" 2>/dev/null ||
                    { bench_err='Create failed (in use or unsupported)'; return 1; }
            fi
            ;;
        xgre)
            if [[ $family == -6 ]]; then
                if command -v modprobe >/dev/null; then modprobe ip6_gre 2>/dev/null || true; fi
                ip link add "$bench_dev" type ip6gre local "$local_ep" remote "$remote_ep" key 251 hoplimit 255 2>/dev/null ||
                    { bench_err='Create failed (ip6gre unsupported)'; return 1; }
            else
                if command -v modprobe >/dev/null; then modprobe ip_gre 2>/dev/null || true; fi
                local -a xgre_extra=()
                if [[ ${role,,} == b || ${role,,} == iran ]]; then xgre_extra=(ignore-df); fi
                ip link add "$bench_dev" type gre local "$local_ep" remote "$remote_ep" key 251 ttl 255 tos inherit nopmtudisc "${xgre_extra[@]}" 2>/dev/null ||
                    { bench_err='Create failed (xgre unsupported)'; return 1; }
            fi
            ;;
        fou-gre)
            if [[ $family != -4 ]]; then
                bench_err='IPv4 endpoints only'
                return 1
            fi
            if command -v modprobe >/dev/null; then
                modprobe fou 2>/dev/null || true
                modprobe ip_gre 2>/dev/null || true
            fi
            ip fou del port 5591 local "$local_ep" 2>/dev/null || true
            ip fou add port 5591 ipproto 47 local "$local_ep" 2>/dev/null ||
                { bench_err='FOU unsupported (modprobe fou)'; return 1; }
            bench_fou_ports+=("5591:$local_ep")
            ip link add "$bench_dev" type gre local "$local_ep" remote "$remote_ep" key 252 ttl 255 encap fou encap-sport auto encap-dport 5591 2>/dev/null ||
                { bench_err='Create failed (fou-gre unsupported)'; return 1; }
            ;;
        gue-ipip)
            if [[ $family != -4 ]]; then
                bench_err='IPv4 endpoints only'
                return 1
            fi
            if command -v modprobe >/dev/null; then
                modprobe fou 2>/dev/null || true
                modprobe ipip 2>/dev/null || true
            fi
            ip fou del port 5592 local "$local_ep" 2>/dev/null || true
            ip fou add port 5592 gue local "$local_ep" 2>/dev/null ||
                { bench_err='GUE unsupported (modprobe fou)'; return 1; }
            bench_fou_ports+=("5592:$local_ep")
            ip link add "$bench_dev" type ipip local "$local_ep" remote "$remote_ep" ttl 255 encap gue encap-sport auto encap-dport 5592 2>/dev/null ||
                { bench_err='Create failed (gue-ipip unsupported)'; return 1; }
            ;;
        vxlan)
            if command -v modprobe >/dev/null; then modprobe vxlan 2>/dev/null || true; fi
            ip link add "$bench_dev" type vxlan id 10250 local "$local_ep" remote "$remote_ep" \
                dev "$underlay" dstport 4799 nolearning 2>/dev/null ||
                { bench_err='Create failed (vxlan unsupported)'; return 1; }
            ;;
        geneve)
            if command -v modprobe >/dev/null; then modprobe geneve 2>/dev/null || true; fi
            ip link add "$bench_dev" type geneve id 10251 remote "$remote_ep" dstport 6091 2>/dev/null ||
                { bench_err='Create failed (geneve unsupported)'; return 1; }
            ;;
        gretap)
            if [[ $family == -6 ]]; then
                if command -v modprobe >/dev/null; then modprobe ip6_gre 2>/dev/null || true; fi
                ip link add "$bench_dev" type ip6gretap local "$local_ep" remote "$remote_ep" key 253 hoplimit 255 2>/dev/null ||
                    { bench_err='Create failed (ip6gretap unsupported)'; return 1; }
            else
                if command -v modprobe >/dev/null; then modprobe ip_gre 2>/dev/null || true; fi
                ip link add "$bench_dev" type gretap local "$local_ep" remote "$remote_ep" key 253 ttl 255 2>/dev/null ||
                    { bench_err='Create failed (gretap unsupported)'; return 1; }
            fi
            ;;
        l2tp)
            if command -v modprobe >/dev/null; then
                modprobe l2tp_core 2>/dev/null || true
                modprobe l2tp_netlink 2>/dev/null || true
                modprobe l2tp_eth 2>/dev/null || true
            fi
            ip l2tp add tunnel tunnel_id 254 peer_tunnel_id 254 encap udp \
                local "$local_ep" remote "$remote_ep" udp_sport 5091 udp_dport 5091 2>/dev/null ||
                { bench_err='Create failed (l2tp unsupported)'; return 1; }
            ip l2tp add session name "$bench_dev" tunnel_id 254 session_id 254 peer_session_id 254 2>/dev/null ||
                { ip l2tp del tunnel tunnel_id 254 2>/dev/null || true; bench_err='L2TP session failed'; return 1; }
            ;;
        ipip)
            if [[ $family == -6 ]]; then
                if command -v modprobe >/dev/null; then modprobe ip6_tunnel 2>/dev/null || true; fi
                ip -6 tunnel add "$bench_dev" mode any local "$local_ep" remote "$remote_ep" ttl 255 2>/dev/null ||
                    { bench_err='Create failed (in use or unsupported)'; return 1; }
            else
                if command -v modprobe >/dev/null; then modprobe ipip 2>/dev/null || true; fi
                ip -4 tunnel add "$bench_dev" mode ipip local "$local_ep" remote "$remote_ep" ttl 255 2>/dev/null ||
                    { bench_err='Create failed (in use or unsupported)'; return 1; }
            fi
            ;;
        sit)
            if [[ $family != -4 ]]; then
                bench_err='IPv4 endpoints only'
                return 1
            fi
            if command -v sysctl >/dev/null && [[ $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || true) == 1 ]]; then
                bench_err='IPv6 disabled'
                return 1
            fi
            if command -v modprobe >/dev/null; then
                modprobe sit 2>/dev/null || true
                modprobe ip6_tunnel 2>/dev/null || true
            fi
            ip -4 tunnel add "$sit_dev" mode sit local "$local_ep" remote "$remote_ep" ttl 255 2>/dev/null ||
                { bench_err='Create failed (in use or unsupported)'; return 1; }
            bench_created_devs+=("$sit_dev")
            ip link set dev "$sit_dev" mtu "$sit_mtu" &&
                ip link set dev "$sit_dev" up &&
                ip -6 address replace "$a6/64" dev "$sit_dev" &&
                ip -6 route replace "$b6/128" dev "$sit_dev" ||
                { bench_err='SIT underlay config failed'; return 1; }
            ip -6 tunnel add "$bench_dev" mode ipip6 remote "$b6" local "$a6" dev "$sit_dev" hoplimit 255 encaplimit none 2>/dev/null ||
                { bench_err='ipip6 layer failed'; return 1; }
            ;;
        isatap)
            if [[ $family != -4 ]]; then
                bench_err='IPv4 endpoints only'
                return 1
            fi
            if command -v sysctl >/dev/null && [[ $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || true) == 1 ]]; then
                bench_err='IPv6 disabled'
                return 1
            fi
            if command -v modprobe >/dev/null; then
                modprobe sit 2>/dev/null || true
                modprobe ip6_tunnel 2>/dev/null || true
            fi
            ip -4 tunnel add "$isatap_dev" mode isatap local "$local_ep" remote "$remote_ep" ttl 64 2>/dev/null ||
                { bench_err='Create failed (in use or unsupported)'; return 1; }
            bench_created_devs+=("$isatap_dev")
            ip link set dev "$isatap_dev" mtu "$sit_mtu" &&
                ip link set dev "$isatap_dev" up &&
                ip -6 address replace "$a6/64" dev "$isatap_dev" &&
                ip -6 route replace "$b6/128" dev "$isatap_dev" ||
                { bench_err='ISATAP underlay config failed'; return 1; }
            ip -6 tunnel add "$bench_dev" mode ipip6 remote "$b6" local "$a6" dev "$isatap_dev" hoplimit 255 encaplimit none 2>/dev/null ||
                { bench_err='ipip6 layer failed'; return 1; }
            ;;
        erspan)
            if [[ $family == -6 ]]; then
                if command -v modprobe >/dev/null; then modprobe ip6_gre 2>/dev/null || true; fi
                ip link add dev "$bench_dev" type ip6erspan local "$local_ep" remote "$remote_ep" \
                    seq key 250 erspan_ver 1 erspan 1 2>/dev/null ||
                    { bench_err='Create failed (ip6erspan unsupported)'; return 1; }
            else
                if command -v modprobe >/dev/null; then modprobe ip_gre 2>/dev/null || true; fi
                ip link add dev "$bench_dev" type erspan local "$local_ep" remote "$remote_ep" \
                    seq key 250 erspan_ver 1 erspan 1 ttl 255 2>/dev/null ||
                    { bench_err='Create failed (erspan unsupported)'; return 1; }
            fi
            ;;
    esac

    bench_created_devs+=("$bench_dev")
    ip link set dev "$bench_dev" mtu "$mtu" 2>/dev/null || true
    # Use standard /30 CIDR addressing (works natively on L2 VXLAN/GENEVE/GRETAP/L2TP/ERSPAN and L3 GRE/IPIP/SIT/ISATAP).
    if ! ip -4 address replace "$bench_local_ip/30" dev "$bench_dev" 2>/dev/null; then
        bench_err='IPv4 assign failed'
        return 1
    fi
    if ! ip link set dev "$bench_dev" up 2>/dev/null; then
        bench_err='Interface up failed'
        return 1
    fi
    ip -4 route replace "$bench_peer_ip/32" dev "$bench_dev" 2>/dev/null || true
    relax_rp_filter_for "$bench_dev" "$underlay"
    mss_clamp_apply "$bench_dev" "$mtu"
    local bench_udp='' bench_extra_dev=''
    case $proto in
        vxlan) bench_udp=4799 ;;
        geneve) bench_udp=6091 ;;
        l2tp) bench_udp=5091 ;;
        fou-gre) bench_udp=5591 ;;
        gue-ipip) bench_udp=5592 ;;
        sit) bench_extra_dev=$sit_dev ;;
        isatap) bench_extra_dev=$isatap_dev ;;
    esac
    auto_allow_ufw_tunnel "$bench_dev" "$proto" "$remote_ep" "$bench_udp" false "$bench_extra_dev" || true
    return 0
}

bench_score_protocol() {
    # Args: loss_pct avg_ms jitter_ms dl_mbps ul_mbps
    LC_ALL=C awk -v loss="$1" -v avg="$2" -v jit="$3" -v dl="$4" -v ul="$5" 'BEGIN {
        l = loss + 0; a = avg + 0; j = jit + 0; d = dl + 0; u = ul + 0
        if (l >= 100) { printf "0.0"; exit }
        # Higher throughput is better; lower loss, jitter, and latency are better.
        score = (d + u) * 0.5 + 100.0 - (l * 8.0) - (j * 1.5) - (a * 0.2)
        if (score < 0) score = 0
        printf "%.1f", score
    }'
}

bench_pad_colored() {
    # Prints a styled string padded to a fixed visible width.
    local style=$1 text=$2 width=$3 pad
    pad=$(( width - ${#text} ))
    if (( pad < 0 )); then pad=0; fi
    printf '%s%*s' "$(ui_text "$style" "$text")" "$pad" ''
}

bench_render_results() {
    local role=$1 peer_role=$2 local_ep=$3 remote_ep=$4 current_type=${5-}
    local edge local_role_name peer_role_name
    local -a order=()
    local i rank=0 idx st_style loss_style loss_num mark speed_bar max_speed=1
    local win_proto win_extra='' backup_idx=-1
    local next_num='' peer_flag='' cmd_a=$default_a cmd_b=$default_b cmd_vni=$default_vni cmd_gvni=$default_geneve_vni
    local cmd_this='' cmd_peer='' sw_this='' sw_peer=''

    edge=$(ui_text heading '|')
    if [[ $role == a ]]; then
        local_role_name='Kharej (a)'
        peer_role_name='Iran (b)'
    else
        local_role_name='Iran (b)'
        peer_role_name='Kharej (a)'
    fi

    # Sort protocol indices by score descending (OK > Skipped > Blocked)
    mapfile -t order < <(
        for i in "${!res_proto[@]}"; do
            local prio=0
            if [[ ${res_status[i]} == OK ]]; then prio=2
            elif [[ ${res_status[i]} == Skipped ]]; then prio=1; fi
            printf '%d %s %d\n' "$prio" "${res_score[i]}" "$i"
        done | LC_ALL=C sort -k1,1nr -k2,2nr -k3,3n | awk '{ print $3 }'
    )

    # Determine max combined throughput for visual bar scaling
    for i in "${!res_proto[@]}"; do
        if [[ ${res_status[i]} == OK ]]; then
            local dl_n=${res_dl[i]%% *} ul_n=${res_ul[i]%% *}
            local tot
            tot=$(LC_ALL=C awk -v d="${dl_n:-0}" -v u="${ul_n:-0}" 'BEGIN { printf "%.0f", d + u }')
            if (( tot > max_speed )); then max_speed=$tot; fi
        fi
    done

    printf '\n  %s\n' "$(ui_text heading "+-- Protocol Benchmark Dashboard (${local_ep} <-> ${remote_ep}) --")"
    printf '  %s  %-3s %-11s %-8s %-10s %-10s %-7s %-11s %-11s %-10s %s\n' \
        "$edge" '#' 'Protocol' 'Status' 'Ping' 'Jitter' 'Loss' 'Download' 'Upload' 'Speed' 'Score'
    printf '  %s  %s\n' "$edge" '--- ----------- -------- ---------- ---------- ------- ----------- ----------- ---------- --------'

    for idx in "${order[@]}"; do
        ((rank += 1))
        case ${res_status[idx]} in
            OK)      st_style=good ;;
            Blocked) st_style=bad ;;
            *)       st_style=down ;;
        esac
        loss_style=muted
        if [[ ${res_loss[idx]} == *% ]]; then
            loss_num=${res_loss[idx]%\%}
            loss_num=${loss_num%%.*}
            if (( loss_num == 0 )); then loss_style=good
            elif (( loss_num < 20 )); then loss_style=down
            else loss_style=bad; fi
        fi

        # Compact 8-char speed bar relative to fastest protocol
        speed_bar='--------'
        if [[ ${res_status[idx]} == OK ]]; then
            local dl_n=${res_dl[idx]%% *} ul_n=${res_ul[idx]%% *} filled=0 bar_on='' bar_off=''
            filled=$(LC_ALL=C awk -v d="${dl_n:-0}" -v u="${ul_n:-0}" -v m="$max_speed" 'BEGIN {
                t = d + u
                if (t <= 0 || m <= 0) { print 0; exit }
                f = int((t * 8.0 / m) + 0.5)
                if (f < 1) f = 1
                if (f > 8) f = 8
                print f
            }')
            printf -v bar_on '%*s' "$filled" ''
            printf -v bar_off '%*s' "$((8 - filled))" ''
            speed_bar="$(ui_text good "${bar_on// /#}")$(ui_text muted "${bar_off// /-}")"
        else
            speed_bar="$(ui_text muted '--------')"
        fi

        mark=''
        if (( idx == best_idx )); then
            mark=" $(ui_text good '[BEST]')"
        elif (( backup_idx < 0 && idx != best_idx )) && [[ ${res_status[idx]} == OK ]] &&
             awk -v s="${res_score[idx]}" 'BEGIN { exit !(s + 0 > 0) }'; then
            backup_idx=$idx
        fi

        printf '  %s  %-3s %s %s %-10s %-10s %s %-11s %-11s [%s] %s%s\n' \
            "$edge" "#$rank" \
            "$(bench_pad_colored mode "${res_proto[idx]}" 11)" \
            "$(bench_pad_colored "$st_style" "${res_status[idx]}" 8)" \
            "${res_ping[idx]}" "${res_jit[idx]}" \
            "$(bench_pad_colored "$loss_style" "${res_loss[idx]}" 7)" \
            "${res_dl[idx]}" "${res_ul[idx]}" \
            "$speed_bar" \
            "${res_score[idx]}" "$mark"
    done
    printf '  %s\n' "$(ui_text heading '+-----------------------------------------------------------------------------------------------------')"

    if (( best_idx < 0 )); then
        printf '\n  %s\n' "$(ui_text down 'No protocol received replies. Verify the peer responder command is running and firewall allows traffic.')"
        return 0
    fi

    win_proto=${res_proto[best_idx],,}
    if next_num=$(next_peer_number 2>/dev/null) && valid_peer_number "$next_num"; then
        local blk=$(( (next_num - 1) * 4 ))
        peer_flag=" --peer $next_num"
        cmd_a="10.200.$((blk / 256)).$((blk % 256 + 1))"
        cmd_b="10.200.$((blk / 256)).$((blk % 256 + 2))"
        cmd_vni=$((87 + next_num))
        cmd_gvni=$((1000 + next_num))
    fi
    case $win_proto in
        gre)      win_extra='' ;;
        vxlan)    win_extra=" vxlan $cmd_vni $default_vxlan_port" ;;
        geneve)   win_extra=" geneve $cmd_gvni $default_geneve_port" ;;
        l2tp)     win_extra=" l2tp $default_l2tp_port" ;;
        fou-gre)  win_extra=" fou-gre $default_fou_port" ;;
        gue-ipip) win_extra=" gue-ipip $default_gue_port" ;;
        *)        win_extra=" $win_proto" ;;
    esac

    # Winner summary card
    printf '\n  %s\n' "$(ui_text heading '+-- Winner Summary ---------------------------------------------')"
    printf '  %s  %-14s %s  %s\n' "$edge" 'Best protocol' "$(ui_text mode "${res_proto[best_idx]}")" "$(ui_text good "(Score ${res_score[best_idx]})")"
    printf '  %s  %-14s %s  |  Jitter %s  |  Loss %s\n' "$edge" 'Stability' "${res_ping[best_idx]}" "${res_jit[best_idx]}" "$(ui_text good "${res_loss[best_idx]}")"
    printf '  %s  %-14s DL %s  |  UL %s\n' "$edge" 'Throughput' "$(ui_text good "${res_dl[best_idx]}")" "$(ui_text good "${res_ul[best_idx]}")"
    if (( backup_idx >= 0 )); then
        printf '  %s  %-14s %s  %s\n' "$edge" 'Backup option' "$(ui_text mode "${res_proto[backup_idx]}")" \
            "$(ui_text muted "(DL ${res_dl[backup_idx]}, UL ${res_ul[backup_idx]}, Loss ${res_loss[backup_idx]})")"
    fi
    printf '  %s\n' "$(ui_text heading '+---------------------------------------------------------------')"

    # Ready-to-use setup commands card
    printf '\n  %s\n' "$(ui_text heading "+-- Setup Commands for ${res_proto[best_idx]} -------------------------------------")"
    cmd_this="sudo bash gre-tunnel.sh${peer_flag} install ${role} ${local_ep} ${remote_ep} ${cmd_a} ${cmd_b} auto${win_extra}"
    cmd_peer="sudo bash gre-tunnel.sh${peer_flag} install ${peer_role} ${remote_ep} ${local_ep} ${cmd_a} ${cmd_b} auto${win_extra}"
    if [[ -n $current_type ]]; then
        local cur_flag=''
        if [[ $peer_number != legacy ]]; then cur_flag=" --peer $peer_number"; fi
        if [[ ${current_type,,} == "$win_proto" ]]; then
            printf '  %s  %s\n' "$edge" "$(ui_text good "Tunnel #$peer_number is already using the best protocol (${res_proto[best_idx]}).")"
        else
            sw_this="sudo bash gre-tunnel.sh${cur_flag} switch-mode ${win_proto}"
            sw_peer="sudo bash gre-tunnel.sh${cur_flag} switch-mode ${win_proto}"
            printf '  %s  %s\n' "$edge" "$(ui_text heading "Option A — Switch existing tunnel #$peer_number (${current_type^^} -> ${res_proto[best_idx]}):")"
            printf '  %s    This server : %s\n' "$edge" "$(ui_text good "$sw_this")"
            printf '  %s    Peer server : %s\n' "$edge" "$(ui_text good "$sw_peer")"
            printf '  %s\n' "$edge"
        fi
    fi
    printf '  %s  %s\n' "$edge" "$(ui_text heading "Create new tunnel${next_num:+ #$next_num} (${cmd_a} <-> ${cmd_b}):")"
    printf '  %s    This server (%s):\n' "$edge" "$local_role_name"
    printf '  %s      %s\n' "$edge" "$(ui_text good "$cmd_this")"
    printf '  %s    Peer server (%s):\n' "$edge" "$peer_role_name"
    printf '  %s      %s\n' "$edge" "$(ui_text good "$cmd_peer")"
    printf '  %s\n' "$(ui_text heading '+---------------------------------------------------------------')"
}

bench_protocols() (
    (( EUID == 0 )) || die 'Run this command with sudo to benchmark tunnel protocols.'
    command -v ping >/dev/null || die 'Install iputils-ping to run the protocol benchmark.'
    ensure_iperf3

    local peer_side=false role='' local_ep='' remote_ep='' peer_role=''
    local family underlay peer_route device_pattern='[[:space:]]dev[[:space:]]+([^[:space:]]+)'
    local ui_color='' ui_selected_index=0
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local -a bench_created_devs=() bench_pids=() bench_fou_ports=()
    local -a kernel_protos=(gre xgre fou-gre vxlan geneve gretap l2tp ipip sit erspan gue-ipip isatap)
    local proto bench_dev='' bench_local_ip='' bench_peer_ip='' bench_port='' bench_err=''

    ui_tty_save
    ui_terminal_style
    if [[ ${1-} == --peer-side ]]; then
        peer_side=true
        shift
    fi

    if (( $# >= 3 )); then
        role=$1 local_ep=$2 remote_ep=$3
    elif read_saved_tunnel "$unit_file"; then
        role=$saved_role local_ep=$saved_local remote_ep=$saved_remote
    else
        [[ -t 0 ]] || die 'Usage: sudo bash gre-tunnel.sh bench-protocols [--peer-side] ROLE LOCAL_EP PEER_EP'
        if ! ui_arrow_select 'Select this server role for protocol benchmark' 0 'Kharej (Role A)' 'Iran (Role B)'; then
            return 0
        fi
        if (( ui_selected_index == 0 )); then role=a; else role=b; fi
        read -r -p 'Peer server endpoint IPv4 or IPv6: ' remote_ep || return 0
        family=$(endpoint_family "$remote_ep") || die 'Enter a valid peer IPv4 or IPv6 address.'
        if local_ep=$(detect_endpoint "$family" "$remote_ep"); then
            read -r -p "Local server endpoint IP [$local_ep]: " bench_err || return 0
            local_ep=${bench_err:-$local_ep}
        else
            read -r -p 'Local server endpoint IP: ' local_ep || return 0
        fi
    fi

    case ${role,,} in
        a|kharej) role=a; peer_role=b ;;
        b|iran)   role=b; peer_role=a ;;
        *) die 'Use role a (Kharej) or b (Iran).' ;;
    esac
    family=$(endpoint_family "$local_ep") || die 'Invalid local endpoint IP.'
    [[ $family == "$(endpoint_family "$remote_ep")" ]] || die 'Both endpoints must be IPv4 or both IPv6.'
    peer_route=$(ip -o "$family" route get "$remote_ep" from "$local_ep") || die 'No route to peer endpoint.'
    [[ $peer_route =~ $device_pattern ]] || die 'Could not detect underlay interface.'
    underlay=${BASH_REMATCH[1]}

    trap bench_proto_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ $peer_side == true ]]; then
        printf '\n%s\n' "$(ui_text heading 'Protocol Benchmark Responder (Peer Side — 12 Kernel Protocols)')"
        printf 'Setting up temporary test tunnels (%s <-> %s)...\n' "$local_ep" "$remote_ep"
        local ready_count=0
        if [[ $family == -4 ]]; then
            bench_start_swap_listener "$role" "$local_ep" "$remote_ep" "$family" "$underlay"
        fi
        for proto in "${kernel_protos[@]}"; do
            if [[ $proto == gue-ipip || $proto == isatap ]]; then
                if [[ $family == -4 ]]; then
                    local swap_with='IPIP'
                    if [[ $proto == isatap ]]; then swap_with='SIT'; fi
                    printf '  %-11s %s  (swaps with %s on demand via :5310)\n' "${proto^^}" "$(ui_text good 'Standby')" "$swap_with"
                else
                    printf '  %-11s %s  (IPv4 endpoints only)\n' "${proto^^}" "$(ui_text down 'Skipped')"
                fi
                continue
            fi
            if bench_proto_setup_one "$proto" "$role" "$local_ep" "$remote_ep" "$family" "$underlay"; then
                local -a resp_bind=()
                if iperf3 --help 2>&1 | grep -q -- '--bind-dev'; then resp_bind=(--bind-dev "$bench_dev"); fi
                iperf3 -s -B "$bench_local_ip" "${resp_bind[@]}" -p "$bench_port" </dev/null >/dev/null 2>&1 &
                bench_pids+=($!)
                printf '  %-11s %s  (%s:%s)\n' "${proto^^}" "$(ui_text good 'Ready')" "$bench_local_ip" "$bench_port"
                ((ready_count += 1))
            else
                printf '  %-11s %s  (%s)\n' "${proto^^}" "$(ui_text down 'Skipped')" "$bench_err"
            fi
        done
        (( ready_count > 0 )) || die 'No benchmark protocols could be initialized.'
        printf '\nResponder is active for up to 10 minutes. Press Enter or Ctrl+C when the test finishes.\n'
        read -r -t 600 _ || true
        printf 'Cleaning up temporary benchmark tunnels...\n'
        return 0
    fi

    # Initiator side: print peer-preview style command first
    local peer_cmd
    printf -v peer_cmd 'sudo bash gre-tunnel.sh bench-protocols --peer-side %s %q %q' "$peer_role" "$remote_ep" "$local_ep"
    printf '\n%s\n' "$(ui_text heading 'All-Protocol Tunnel Benchmark (12 Kernel Protocols)')"
    printf '  Endpoints: %s <-> %s\n' "$local_ep" "$remote_ep"
    printf '\n  %s %s\n' "$(ui_text heading 'Step 1 — Run on the OTHER server')" "$(ui_text muted '(peer-preview):')"
    printf '  %s\n\n' "$(ui_text good "$peer_cmd")"
    if [[ -t 0 ]]; then
        read -r -p 'Step 2 — Press Enter once the peer responder is ready (or Ctrl+C to cancel)... ' _ || return 0
    fi

    local -a res_proto=() res_status=() res_ping=() res_jit=() res_loss=() res_dl=() res_ul=() res_score=()
    local best_idx=-1 best_score='-1'
    local loss_pat='([0-9]+(\.[0-9]+)?)%[[:space:]]+packet[[:space:]]+loss'
    local rtt_pat='=[[:space:]]*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)[[:space:]]*ms'
    local p_out p_loss p_avg p_jit dl_out ul_out dl_val ul_val sc i
    local -a bench_omit=()
    local iperf_help=''
    iperf_help=$(iperf3 --help 2>&1) || iperf_help=''
    if [[ $iperf_help == *--omit* || $iperf_help == *"-O,"* ]]; then
        bench_omit=(-O 1)
    fi

    for proto in "${kernel_protos[@]}"; do
        printf '\nTesting %s...\n' "$(ui_text mode "${proto^^}")"
        if [[ $proto == gue-ipip ]]; then
            mss_clamp_remove gre-b-ipip
            ip link delete dev gre-b-ipip 2>/dev/null || true
            bench_request_swap "$remote_ep" SWAP_GUE_IPIP || true
            sleep 0.25
        elif [[ $proto == isatap ]]; then
            mss_clamp_remove gre-b-sit
            ip link delete dev gre-b-sit 2>/dev/null || true
            ip link delete dev gre-b-sit0 2>/dev/null || true
            bench_request_swap "$remote_ep" SWAP_ISATAP || true
            sleep 0.25
        fi
        if ! bench_proto_setup_one "$proto" "$role" "$local_ep" "$remote_ep" "$family" "$underlay"; then
            printf '  Skipped: %s\n' "$bench_err"
            res_proto+=("${proto^^}") res_status+=("Skipped") res_ping+=("-") res_jit+=("-") res_loss+=("-") res_dl+=("-") res_ul+=("-") res_score+=("0.0")
            continue
        fi
        p_loss='100' p_avg='-' p_jit='-' dl_val='0' ul_val='0'
        p_out=$(LC_ALL=C timeout -k 1s 5s ping -n -q -4 -I "$bench_dev" -i 0.15 -c 8 -W 1 "$bench_peer_ip" 2>&1) || true
        if [[ $p_out =~ $loss_pat ]]; then
            p_loss=$(LC_ALL=C awk -v v="${BASH_REMATCH[1]}" 'BEGIN { if (v == int(v)) printf "%d", v; else printf "%.1f", v }')
        fi
        if [[ $p_out =~ $rtt_pat ]]; then
            p_avg=${BASH_REMATCH[2]}
            p_jit=${BASH_REMATCH[4]}
        fi
        if [[ $p_avg == '-' ]]; then
            printf '  No reply (blocked or peer responder not running)\n'
            res_proto+=("${proto^^}") res_status+=("Blocked") res_ping+=("-") res_jit+=("-") res_loss+=("100%") res_dl+=("-") res_ul+=("-") res_score+=("0.0")
            continue
        fi
        printf '  Ping: %s ms  |  Jitter: %s ms  |  Loss: %s%%\n' "$p_avg" "$p_jit" "$p_loss"

        local -a bench_bind=()
        if [[ $iperf_help == *--bind-dev* ]]; then
            bench_bind=(--bind-dev "$bench_dev")
        fi
        dl_out=$(timeout -k 2 12 iperf3 -c "$bench_peer_ip" -B "$bench_local_ip" "${bench_bind[@]}" -p "$bench_port" --connect-timeout 2000 -P 16 "${bench_omit[@]}" -t 4 -f m -R 2>&1) || dl_out=''
        dl_val=$(speed_test_parse_mbps "$dl_out")
        dl_val=${dl_val:-0}
        ul_out=$(timeout -k 2 12 iperf3 -c "$bench_peer_ip" -B "$bench_local_ip" "${bench_bind[@]}" -p "$bench_port" --connect-timeout 2000 -P 16 "${bench_omit[@]}" -t 4 -f m 2>&1) || ul_out=''
        ul_val=$(speed_test_parse_mbps "$ul_out")
        ul_val=${ul_val:-0}
        printf '  Speed: DL %s Mbps  |  UL %s Mbps\n' "$dl_val" "$ul_val"

        sc=$(bench_score_protocol "$p_loss" "$p_avg" "$p_jit" "$dl_val" "$ul_val")
        res_proto+=("${proto^^}") res_status+=("OK") res_ping+=("${p_avg} ms") res_jit+=("${p_jit} ms") res_loss+=("${p_loss}%") res_dl+=("${dl_val} Mbps") res_ul+=("${ul_val} Mbps") res_score+=("$sc")
        if awk -v a="$sc" -v b="$best_score" 'BEGIN { exit !(a + 0 > b + 0) }'; then
            best_score=$sc
            best_idx=$(( ${#res_proto[@]} - 1 ))
        fi
    done

    bench_render_results "$role" "$peer_role" "$local_ep" "$remote_ep" "${saved_type:-}"
)

test_mtu() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local configured low=68 high trial
    require_running_tunnel
    command -v ping >/dev/null || die 'Install iputils-ping to run the MTU test.'
    configured=$(link_mtu "$interface") || die 'Could not read the current tunnel MTU.'
    printf '\nMTU test | %s | current %s bytes\n' "$interface" "$configured"

    if probe_size -4 "$interface" "$tunnel_peer_ipv4" "$((configured - 28))"; then
        low=$configured
    else
        probe_size -4 "$interface" "$tunnel_peer_ipv4" "$((low - 28))" || die 'The peer did not reply to a small ping. MTU could not be measured.'
        high=$configured
        while (( high - low > 1 )); do
            trial=$(((low + high) / 2))
            if probe_size -4 "$interface" "$tunnel_peer_ipv4" "$((trial - 28))"; then
                low=$trial
            else
                high=$trial
            fi
        done
    fi
    printf 'Largest confirmed IPv4 packet: %s bytes (test limit: %s).\n' "$low" "$configured"
}

read_bandwidth_sample() {
    local counters=$net_dir/$interface/statistics
    IFS= read -r sample_rx 2>/dev/null < "$counters/rx_bytes" &&
        IFS= read -r sample_tx 2>/dev/null < "$counters/tx_bytes" &&
        read -r sample_time _ < /proc/uptime && [[ $sample_rx =~ ^[0-9]+$ && $sample_tx =~ ^[0-9]+$ ]]
}

bandwidth() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local sample_rx sample_tx sample_time prev_rx prev_tx prev_time sample
    require_running_tunnel
    read_bandwidth_sample || die 'Could not read the interface counters.'
    printf '\nBandwidth | %s | 3 samples\n' "$interface"
    printf ' %6s %14s %14s\n' 'Sample' 'RX Mbps' 'TX Mbps'
    for ((sample=1; sample<=3; sample++)); do
        prev_rx=$sample_rx prev_tx=$sample_tx prev_time=$sample_time
        sleep 1
        read_bandwidth_sample || die 'Interface counters became unavailable.'
        (( sample_rx >= prev_rx && sample_tx >= prev_tx )) || die 'Interface counters reset. Run Bandwidth again.'
        awk -v i="$sample" -v rx="$((sample_rx - prev_rx))" -v tx="$((sample_tx - prev_tx))" \
            -v start="$prev_time" -v finish="$sample_time" 'BEGIN {
                interval = finish - start
                if (interval <= 0) exit 1
                printf " %6d %14.2f %14.2f\n", i, rx * 8 / interval / 1000000, tx * 8 / interval / 1000000
            }' || die 'Could not measure the sample time.'
    done
    awk -v rx="$sample_rx" -v tx="$sample_tx" 'BEGIN {
        printf " Total since interface creation: RX %.2f MiB | TX %.2f MiB\n", rx / 1048576, tx / 1048576
    }'
}

forwarding_state() {
    local state
    state=$(sysctl -n "$1" 2>/dev/null) || state=''
    case $state in
        1) printf 'On' ;;
        0) printf 'Off' ;;
        *) printf 'Unavailable' ;;
    esac
}

enable_forwarding() (
    local version=$1 quiet=${2-} key config temp='' device accept_ra routes line
    local ra_pattern='[[:space:]]dev[[:space:]]+([a-zA-Z0-9_.:-]+)([[:space:]]|$)'
    local saved_ra_pattern='^(net/ipv6/conf/[a-zA-Z0-9_.:-]+/accept_ra) = 2$'
    local -A preserve_ra=()
    case $version in
        4) key=net.ipv4.ip_forward ;;
        6) key=net.ipv6.conf.all.forwarding ;;
        *) die 'Choose 4 for IPv4 or 6 for IPv6.' ;;
    esac
    lock_changes /run/gre-tunnel-forwarding.lock || die 'Could not lock IP forwarding settings.'
    command -v sysctl >/dev/null || die 'Install procps for sysctl.'
    config=$sysctl_dir/zz-gre-tunnel-ipv$version-forwarding.conf
    if managed_file "$sysctl_dir/99-z-gre-tunnel-ipv$version-forwarding.conf"; then
        rm -f -- "$sysctl_dir/99-z-gre-tunnel-ipv$version-forwarding.conf" || true
    fi
    if [[ -e $config || -L $config ]]; then
        managed_file "$config" || die "$config is managed outside this script."
    fi
    if [[ $version == 6 ]]; then
        if [[ -f $config ]]; then
            while IFS= read -r line; do
                if [[ $line =~ $saved_ra_pattern ]]; then
                    preserve_ra[${BASH_REMATCH[1]}]=1
                fi
            done < "$config"
        fi
        routes=$(ip -o -6 route show default proto ra) || die 'Could not check IPv6 Router Advertisement routes.'
        while IFS= read -r line; do
            [[ $line =~ $ra_pattern ]] || continue
            device=${BASH_REMATCH[1]}
            accept_ra=net/ipv6/conf/$device/accept_ra
            case $(sysctl -n "$accept_ra" 2>/dev/null || true) in
                1|2) preserve_ra[$accept_ra]=1 ;;
            esac
        done <<< "$routes"
    fi

    trap 'rm -f -- "$temp"' EXIT
    temp=$(mktemp "${config}.XXXXXX") || die 'Could not create the forwarding settings file.'
    {
        printf '%s\n' "$unit_marker"
        for accept_ra in "${!preserve_ra[@]}"; do
            printf '%s = 2\n' "$accept_ra"
        done
        printf '%s = 1\n' "$key"
    } > "$temp" || die 'Could not write the forwarding settings.'
    chmod 0644 "$temp" || die 'Could not set forwarding file permissions.'
    # Keep existing RA uplinks working when switching IPv6 to router mode.
    if [[ $version == 6 ]]; then
        for accept_ra in "${!preserve_ra[@]}"; do
            device=${accept_ra%/accept_ra}
            if [[ -d $net_dir/${device##*/} ]] && [[ $(sysctl -n "$accept_ra" 2>/dev/null) != 2 ]]; then
                sysctl -q -w "$accept_ra=2" || die 'Could not preserve IPv6 Router Advertisements.'
            fi
        done
    fi
    if [[ $(sysctl -n "$key") != 1 ]]; then
        sysctl -q -w "$key=1" || die "Could not enable IPv$version forwarding."
    fi
    if ! cmp -s "$temp" "$config"; then
        mv -fT -- "$temp" "$config" || die 'Could not save forwarding settings for reboot.'
    fi
    if [[ $quiet != quiet ]]; then
        printf 'IPv%s forwarding enabled and saved for reboot.\n' "$version"
    fi
)

enable_tunnel_forwarding() {
    if ! command -v sysctl >/dev/null; then
        printf 'Install procps to enable IP forwarding.\n' >&2
        return 0
    fi
    if sysctl -n net.ipv4.ip_forward >/dev/null 2>&1; then
        enable_forwarding 4 quiet || printf 'IPv4 forwarding could not be enabled.\n' >&2
    fi
    if sysctl -n net.ipv6.conf.all.forwarding >/dev/null 2>&1; then
        enable_forwarding 6 quiet || printf 'IPv6 forwarding could not be enabled.\n' >&2
    fi
}

forwarding() {
    if (( $# == 0 )); then
        printf 'IPv4 forwarding: %s\nIPv6 forwarding: %s\n' \
            "$(forwarding_state net.ipv4.ip_forward)" "$(forwarding_state net.ipv6.conf.all.forwarding)"
    else
        enable_forwarding "$1"
    fi
}

enable_all_forwarding() {
    local enabled=false failed=false
    command -v sysctl >/dev/null || die 'Install procps for sysctl.'
    if sysctl -n net.ipv4.ip_forward >/dev/null 2>&1; then
        enabled=true
        enable_forwarding 4 || failed=true
    fi
    if sysctl -n net.ipv6.conf.all.forwarding >/dev/null 2>&1; then
        enabled=true
        enable_forwarding 6 || failed=true
    fi
    [[ $enabled == true ]] || die 'Neither IPv4 nor IPv6 forwarding is available on this kernel.'
    [[ $failed == false ]]
}

ipv6_state() {
    local disabled
    disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) || disabled=''
    case $disabled in
        0) printf 'On' ;;
        1) printf 'Off' ;;
        *) printf 'Unavailable' ;;
    esac
}

set_ipv6() (
    local action=$1 config=$sysctl_dir/zz-gre-tunnel-ipv6.conf temp='' key val entry
    if managed_file "$sysctl_dir/99-z-gre-tunnel-ipv6.conf"; then rm -f -- "$sysctl_dir/99-z-gre-tunnel-ipv6.conf" || true; fi
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -a keys=(
        'net.ipv6.conf.all.disable_ipv6'
        'net.ipv6.conf.default.disable_ipv6'
        'net.ipv6.conf.lo.disable_ipv6'
    )
    case $action in
        on) val=0 ;;
        off) val=1 ;;
        *) die 'Use on or off.' ;;
    esac
    lock_changes /run/gre-tunnel-ipv6.lock || die 'Could not lock IPv6 settings.'
    command -v sysctl >/dev/null || die 'Install procps for sysctl.'
    sysctl -n net.ipv6.conf.all.disable_ipv6 >/dev/null 2>&1 || die 'IPv6 sysctl controls are unavailable on this kernel.'
    if [[ -e $config || -L $config ]]; then
        managed_file "$config" || die "$config is managed outside this script."
    fi
    if [[ $action == off ]]; then
        if [[ ${SSH_CONNECTION:-} == *:* ]]; then
            die 'Refusing to disable IPv6 over an IPv6 SSH session. Connect over IPv4 first.'
        fi
        for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
            read_saved_tunnel "$entry" || continue
            if [[ $(endpoint_family "$saved_local" 2>/dev/null || true) == -6 || $saved_type == sit || $saved_type == isatap ]]; then
                die "Cannot disable IPv6 while ${entry##*/} uses IPv6 or SIT (6to4)."
            fi
        done
        for entry in "$net_dir"/gre-tunnel "$net_dir"/gre-iran*; do
            [[ -d $entry ]] && read_tunnel "${entry##*/}" || continue
            if [[ $(endpoint_family "$tunnel_local" 2>/dev/null || true) == -6 || $tunnel_mode == sit || $tunnel_mode == isatap ]]; then
                die "Cannot disable IPv6 while ${entry##*/} uses IPv6 or SIT (6to4)."
            fi
        done
    fi

    for key in "${keys[@]}"; do
        if sysctl -n "$key" >/dev/null 2>&1; then
            sysctl -q -w "$key=$val" || die "Could not set $key=$val."
        fi
    done

    if [[ $action == on ]]; then
        if managed_file "$config"; then
            rm -f -- "$config" || die "Could not remove $config."
        fi
        printf 'IPv6 enabled and saved for reboot.\n'
    else
        install -d -m 0755 -- "$sysctl_dir" || die "Could not create $sysctl_dir."
        trap 'rm -f -- "$temp"' EXIT
        temp=$(mktemp "${config}.XXXXXX") || die 'Could not create the IPv6 settings file.'
        {
            printf '%s\n' "$unit_marker"
            for key in "${keys[@]}"; do
                if sysctl -n "$key" >/dev/null 2>&1; then
                    printf '%s = 1\n' "$key"
                fi
            done
        } > "$temp" || die 'Could not write the IPv6 settings.'
        chmod 0644 "$temp" || die 'Could not set IPv6 file permissions.'
        if ! cmp -s "$temp" "$config"; then
            mv -fT -- "$temp" "$config" || die 'Could not save IPv6 settings for reboot.'
        fi
        printf 'IPv6 disabled and saved for reboot.\n'
    fi
)

ipv6_command() {
    if (( $# == 0 )); then
        printf 'IPv6: %s\n' "$(ipv6_state)"
    else
        set_ipv6 "$1"
    fi
}

ipv6_menu() {
    local choice answer state ui_selected_key=''
    state=$(ipv6_state)
    printf '\nIPv6 settings  /  %s\n  Status: %s\n' "${HOSTNAME:-Unknown}" "$state"
    ui_menu_select 'IPv6 options' \
        '1:Enable IPv6 (On)' \
        '2:Disable IPv6 (Off)' \
        '0:Back' || return 0
    choice=$ui_selected_key
    case $choice in
        1) set_ipv6 on ;;
        2)
            printf 'Disabling IPv6 turns off IPv6 on all interfaces on this server.\n'
            read -r -p 'Disable IPv6 now? [y/N] ' answer || return 0
            [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
            set_ipv6 off
            ;;
        0|'') return 0 ;;
        *) die 'Choose an IPv6 option from the menu.' ;;
    esac
}

bbr_state() {
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || cc=''
    case $cc in
        bbr) printf 'On' ;;
        '') printf 'Unavailable' ;;
        *) printf 'Off' ;;
    esac
}

enable_bbr() (
    local config=$sysctl_dir/zz-gre-tunnel-bbr.conf temp='' available current_qdisc qdisc_applied=false
    if managed_file "$sysctl_dir/99-z-gre-tunnel-bbr.conf"; then rm -f -- "$sysctl_dir/99-z-gre-tunnel-bbr.conf" || true; fi
    lock_changes /run/gre-tunnel-bbr.lock || die 'Could not lock BBR settings.'
    command -v sysctl >/dev/null || die 'Install procps for sysctl.'
    if [[ -e $config || -L $config ]]; then
        managed_file "$config" || die "$config is managed outside this script."
    fi
    available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) ||
        die 'TCP congestion control settings are unavailable on this kernel.'
    if [[ " $available " != *" bbr "* ]]; then
        if command -v modprobe >/dev/null; then
            modprobe tcp_bbr 2>/dev/null || true
        fi
        available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) || available=''
        [[ " $available " == *" bbr "* ]] || die 'Kernel does not support TCP BBR (tcp_bbr unavailable).'
    fi
    if command -v modprobe >/dev/null; then
        modprobe sch_fq 2>/dev/null || true
    fi
    current_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || current_qdisc=''
    if [[ $current_qdisc == fq ]] || sysctl -q -w net.core.default_qdisc=fq 2>/dev/null; then
        qdisc_applied=true
        current_qdisc=fq
    else
        printf 'Warning: fq qdisc is unavailable; keeping default qdisc (%s).\n' "${current_qdisc:-unknown}" >&2
    fi
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true) != bbr ]]; then
        sysctl -q -w net.ipv4.tcp_congestion_control=bbr || die 'Could not enable TCP BBR.'
    fi
    [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true) == bbr ]] || die 'TCP BBR did not activate.'

    install -d -m 0755 -- "$sysctl_dir" || die "Could not create $sysctl_dir."
    trap 'rm -f -- "$temp"' EXIT
    temp=$(mktemp "${config}.XXXXXX") || die 'Could not create the BBR settings file.'
    {
        printf '%s\n' "$unit_marker"
        if [[ $qdisc_applied == true ]]; then
            printf 'net.core.default_qdisc = fq\n'
        fi
        printf 'net.ipv4.tcp_congestion_control = bbr\n'
    } > "$temp" || die 'Could not write the BBR settings.'
    chmod 0644 "$temp" || die 'Could not set BBR file permissions.'
    if ! cmp -s "$temp" "$config"; then
        mv -fT -- "$temp" "$config" || die 'Could not save BBR settings for reboot.'
    fi
    printf 'TCP BBR enabled (qdisc: %s) and saved for reboot.\n' "${current_qdisc:-unchanged}"
)

enable_file_limit() (
    local target=1048576 limits_file=$limits_dir/99-gre-tunnel-nofile.conf
    local systemd_file=$systemd_conf_dir/99-gre-tunnel-nofile.conf
    local temp_limits='' temp_systemd=''
    lock_changes /run/gre-tunnel-limits.lock || die 'Could not lock open files limit settings.'
    ulimit -n "$target" 2>/dev/null || ulimit -n 100000 || true
    if [[ -e $limits_file || -L $limits_file ]]; then
        managed_file "$limits_file" || die "$limits_file is managed outside this script."
    fi
    trap 'rm -f -- "$temp_limits" "$temp_systemd"' EXIT
    install -d -m 0755 -- "$limits_dir" || die "Could not create $limits_dir."
    temp_limits=$(mktemp "${limits_file}.XXXXXX") || die 'Could not create the open files limit file.'
    cat > "$temp_limits" <<EOF || die 'Could not write the open files limit file.'
$unit_marker
* soft nofile $target
* hard nofile $target
root soft nofile $target
root hard nofile $target
* soft nproc $target
* hard nproc $target
EOF
    chmod 0644 "$temp_limits" || die 'Could not set open files limit file permissions.'
    if ! cmp -s "$temp_limits" "$limits_file"; then
        mv -fT -- "$temp_limits" "$limits_file" || die 'Could not save open files limit for reboot.'
    fi
    if command -v systemctl >/dev/null && systemctl show --property=Version --value >/dev/null 2>&1; then
        if [[ -e $systemd_file || -L $systemd_file ]]; then
            managed_file "$systemd_file" || die "$systemd_file is managed outside this script."
        fi
        install -d -m 0755 -- "$systemd_conf_dir" || die "Could not create $systemd_conf_dir."
        temp_systemd=$(mktemp "${systemd_file}.XXXXXX") || die 'Could not create the systemd limit drop-in.'
        cat > "$temp_systemd" <<EOF || die 'Could not write the systemd limit drop-in.'
$unit_marker
[Manager]
DefaultLimitNOFILE=$target
EOF
        chmod 0644 "$temp_systemd" || die 'Could not set systemd limit drop-in permissions.'
        if ! cmp -s "$temp_systemd" "$systemd_file"; then
            mv -fT -- "$temp_systemd" "$systemd_file" || die 'Could not save systemd open files limit.'
            systemctl daemon-reload || true
        fi
    fi
    printf 'Open files limit (ulimit -n %s) set and saved for reboot.\n' "$target"
)

enable_tcp_cleanup() (
    local config=$sysctl_dir/zz-gre-tunnel-tcp-cleanup.conf temp='' entry key value applied=0
    if managed_file "$sysctl_dir/99-z-gre-tunnel-tcp-cleanup.conf"; then rm -f -- "$sysctl_dir/99-z-gre-tunnel-tcp-cleanup.conf" || true; fi
    local -a settings=(
        'net.ipv4.tcp_fin_timeout=15'
        'net.ipv4.tcp_keepalive_time=600'
        'net.ipv4.tcp_keepalive_intvl=30'
        'net.ipv4.tcp_keepalive_probes=5'
        'net.ipv4.tcp_tw_reuse=1'
        'net.ipv4.tcp_max_tw_buckets=1440000'
        'net.ipv4.tcp_window_scaling=1'
        'net.ipv4.tcp_fastopen=3'
        'net.ipv4.tcp_slow_start_after_idle=0'
        'net.ipv4.tcp_notsent_lowat=131072'
        'net.netfilter.nf_conntrack_tcp_timeout_time_wait=30'
        'net.netfilter.nf_conntrack_tcp_timeout_fin_wait=30'
        'net.netfilter.nf_conntrack_tcp_timeout_close_wait=30'
    )
    local -a saved_lines=()
    lock_changes /run/gre-tunnel-tcp-cleanup.lock || die 'Could not lock connection cleanup settings.'
    command -v sysctl >/dev/null || die 'Install procps for sysctl.'
    if [[ -e $config || -L $config ]]; then
        managed_file "$config" || die "$config is managed outside this script."
    fi
    for entry in "${settings[@]}"; do
        key=${entry%%=*}
        value=${entry#*=}
        if ! sysctl -n "$key" >/dev/null 2>&1; then
            continue
        fi
        if [[ $(sysctl -n "$key" 2>/dev/null || true) != "$value" ]]; then
            sysctl -q -w "$key=$value" || die "Could not set $key=$value."
        fi
        saved_lines+=("$key = $value")
        ((applied += 1))
    done
    (( applied > 0 )) || die 'TCP cleanup sysctl keys are unavailable on this kernel.'

    install -d -m 0755 -- "$sysctl_dir" || die "Could not create $sysctl_dir."
    trap 'rm -f -- "$temp"' EXIT
    temp=$(mktemp "${config}.XXXXXX") || die 'Could not create the TCP cleanup settings file.'
    {
        printf '%s\n' "$unit_marker"
        printf '%s\n' "${saved_lines[@]}"
    } > "$temp" || die 'Could not write the TCP cleanup settings.'
    chmod 0644 "$temp" || die 'Could not set TCP cleanup file permissions.'
    if ! cmp -s "$temp" "$config"; then
        mv -fT -- "$temp" "$config" || die 'Could not save TCP cleanup settings for reboot.'
    fi
    printf 'Faster connection cleanup enabled (%s settings) and saved for reboot.\n' "$applied"
)

enable_socket_buffers() (
    local config=$sysctl_dir/zz-gre-tunnel-buffers.conf temp='' entry key value applied=0
    if managed_file "$sysctl_dir/99-z-gre-tunnel-buffers.conf"; then rm -f -- "$sysctl_dir/99-z-gre-tunnel-buffers.conf" || true; fi
    local -a settings=(
        'net.core.rmem_max=268435456'
        'net.core.wmem_max=268435456'
        'net.core.rmem_default=16777216'
        'net.core.wmem_default=16777216'
        'net.core.optmem_max=65536'
        'net.ipv4.tcp_rmem=4096 87380 268435456'
        'net.ipv4.tcp_wmem=4096 65536 268435456'
        'net.core.netdev_max_backlog=250000'
        'net.core.somaxconn=65536'
        'net.ipv4.tcp_max_syn_backlog=20480'
        'net.ipv4.tcp_mtu_probing=1'
    )
    local -a saved_lines=()
    lock_changes /run/gre-tunnel-buffers.lock || die 'Could not lock socket buffer settings.'
    command -v sysctl >/dev/null || die 'Install procps for sysctl.'
    if [[ -e $config || -L $config ]]; then
        managed_file "$config" || die "$config is managed outside this script."
    fi
    for entry in "${settings[@]}"; do
        key=${entry%%=*}
        value=${entry#*=}
        if ! sysctl -n "$key" >/dev/null 2>&1; then
            continue
        fi
        sysctl -q -w "$key=$value" || die "Could not set $key=$value."
        saved_lines+=("$key = $value")
        ((applied += 1))
    done
    (( applied > 0 )) || die 'Socket buffer sysctl keys are unavailable on this kernel.'

    install -d -m 0755 -- "$sysctl_dir" || die "Could not create $sysctl_dir."
    trap 'rm -f -- "$temp"' EXIT
    temp=$(mktemp "${config}.XXXXXX") || die 'Could not create the socket buffer settings file.'
    {
        printf '%s\n' "$unit_marker"
        printf '%s\n' "${saved_lines[@]}"
    } > "$temp" || die 'Could not write the socket buffer settings.'
    chmod 0644 "$temp" || die 'Could not set socket buffer file permissions.'
    if ! cmp -s "$temp" "$config"; then
        mv -fT -- "$temp" "$config" || die 'Could not save socket buffer settings for reboot.'
    fi
    printf 'Socket & NIC buffers tuned (%s settings, 256 MiB TCP max) and saved for reboot.\n' "$applied"
)

setup_swap() (
    local requested=${1:-auto} size_mb ram_kb ram_mb avail_mb active_swaps
    local swappiness_conf=$sysctl_dir/99-z-gre-tunnel-swap.conf temp_fstab='' temp_sysctl=''
    local fstab_marker='# Installed by gre-tunnel.sh swap'
    lock_changes /run/gre-tunnel-swap.lock || die 'Could not lock swap settings.'
    command -v mkswap >/dev/null && command -v swapon >/dev/null && command -v swapoff >/dev/null ||
        die 'Install util-linux for mkswap and swapon.'

    active_swaps=$(swapon --show=NAME --noheadings 2>/dev/null || true)
    if [[ " $active_swaps " == *" $swap_file "* ]]; then
        printf 'Managed swap %s is already active.\n' "$swap_file"
        swapon --show 2>/dev/null || true
        return 0
    fi
    if [[ -n $active_swaps ]]; then
        printf 'Swap is already active on this server:\n'
        swapon --show 2>/dev/null || true
        return 0
    fi
    if [[ -e $swap_file || -L $swap_file ]]; then
        die "$swap_file already exists. Remove it first or run: sudo bash gre-tunnel.sh swap remove"
    fi

    if [[ $requested == auto ]]; then
        ram_kb=$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null) || ram_kb=''
        [[ $ram_kb =~ ^[0-9]+$ ]] || die 'Could not read total server RAM.'
        ram_mb=$((ram_kb / 1024))
        if (( ram_mb <= 4096 )); then
            size_mb=2048
        else
            size_mb=1024
        fi
    else
        [[ $requested =~ ^[1-9][0-9]{2,4}$ ]] && (( requested >= 256 && requested <= 16384 )) ||
            die 'Enter auto or a swap size in MB from 256 to 16384.'
        size_mb=$requested
    fi

    avail_mb=$(LC_ALL=C df -Pm / | awk 'NR==2 { print $4 }') || avail_mb=''
    [[ $avail_mb =~ ^[0-9]+$ ]] || die 'Could not check free disk space on /.'
    (( avail_mb >= size_mb + 512 )) ||
        die "Not enough free disk space on / (${avail_mb} MB free; need at least $((size_mb + 512)) MB)."

    trap 'rm -f -- "$temp_fstab" "$temp_sysctl"' EXIT
    printf 'Creating %s MB swap file at %s...\n' "$size_mb" "$swap_file"
    if ! { command -v fallocate >/dev/null && fallocate -l "${size_mb}M" "$swap_file" 2>/dev/null; }; then
        dd if=/dev/zero of="$swap_file" bs=1M count="$size_mb" status=none || {
            rm -f -- "$swap_file"
            die 'Could not allocate swap file.'
        }
    fi
    if ! chmod 0600 "$swap_file" || ! mkswap "$swap_file" >/dev/null || ! swapon "$swap_file"; then
        rm -f -- "$swap_file"
        die 'Could not enable swap file. Some virtual servers (like OpenVZ/LXC) do not allow swap.'
    fi

    if [[ -f $fstab_file ]] && ! grep -Fq "$swap_file" "$fstab_file"; then
        temp_fstab=$(mktemp "${fstab_file}.gre.XXXXXX") || die 'Could not stage /etc/fstab update.'
        cp -p -- "$fstab_file" "$temp_fstab" || die 'Could not copy /etc/fstab.'
        printf '%s none swap sw 0 0 %s\n' "$swap_file" "$fstab_marker" >> "$temp_fstab" || die 'Could not update /etc/fstab.'
        mv -fT -- "$temp_fstab" "$fstab_file" || die 'Could not save /etc/fstab.'
    fi

    if command -v sysctl >/dev/null && sysctl -n vm.swappiness >/dev/null 2>&1; then
        if [[ ! -e $swappiness_conf && ! -L $swappiness_conf ]] || managed_file "$swappiness_conf"; then
            sysctl -q -w vm.swappiness=10 || true
            install -d -m 0755 -- "$sysctl_dir" || true
            temp_sysctl=$(mktemp "${swappiness_conf}.XXXXXX") || temp_sysctl=''
            if [[ -n $temp_sysctl ]]; then
                printf '%s\nvm.swappiness = 10\n' "$unit_marker" > "$temp_sysctl" &&
                    chmod 0644 "$temp_sysctl" && mv -fT -- "$temp_sysctl" "$swappiness_conf" || true
            fi
        fi
    fi
    printf 'Swap enabled (%s MB at %s) and saved for reboot.\n' "$size_mb" "$swap_file"
)

remove_swap() (
    local swappiness_conf=$sysctl_dir/99-z-gre-tunnel-swap.conf temp_fstab=''
    local fstab_marker='# Installed by gre-tunnel.sh swap'
    lock_changes /run/gre-tunnel-swap.lock || die 'Could not lock swap settings.'
    if [[ ! -e $swap_file && ! -L $swap_file ]] && { [[ ! -f $fstab_file ]] || ! grep -Fq "$fstab_marker" "$fstab_file"; }; then
        printf 'No managed swap file to remove.\n'
        return 0
    fi
    if command -v swapon >/dev/null && swapon --show=NAME --noheadings 2>/dev/null | grep -Fxq "$swap_file"; then
        swapoff "$swap_file" || die "Could not turn off $swap_file."
    fi
    if [[ -f $swap_file && ! -L $swap_file ]]; then
        rm -f -- "$swap_file" || die "Could not delete $swap_file."
    fi
    trap 'rm -f -- "$temp_fstab"' EXIT
    if [[ -f $fstab_file ]] && grep -Fq "$fstab_marker" "$fstab_file"; then
        temp_fstab=$(mktemp "${fstab_file}.gre.XXXXXX") || die 'Could not stage /etc/fstab cleanup.'
        grep -Fv "$fstab_marker" "$fstab_file" > "$temp_fstab" || true
        chmod --reference="$fstab_file" "$temp_fstab" && mv -fT -- "$temp_fstab" "$fstab_file" ||
            die 'Could not clean /etc/fstab.'
    fi
    if managed_file "$swappiness_conf"; then
        rm -f -- "$swappiness_conf" || true
    fi
    printf 'Managed swap removed.\n'
)

swap_command() {
    case ${1:-auto} in
        remove) remove_swap ;;
        *) setup_swap "${1:-auto}" ;;
    esac
}

swap_menu() {
    local choice size ui_selected_key=''
    printf '\nAuto Swap  /  %s\n' "${HOSTNAME:-Unknown}"
    if command -v swapon >/dev/null && [[ -n $(swapon --show --noheadings 2>/dev/null || true) ]]; then
        swapon --show
    else
        printf '  Swap: None active\n'
    fi
    ui_menu_select 'Swap options' \
        '1:Auto create swap (recommended: 1-2 GB)' \
        '2:Create custom size swap (MB)' \
        '3:Remove managed swap' \
        '0:Back' || return 0
    choice=$ui_selected_key
    case $choice in
        1) setup_swap auto ;;
        2)
            read -r -p 'Swap size in MB (256-16384) [2048]: ' size || return 0
            setup_swap "${size:-2048}"
            ;;
        3) remove_swap ;;
        0|'') return 0 ;;
        *) die 'Choose a swap option from the menu.' ;;
    esac
}

clean_disk() {
    (( EUID == 0 )) || die 'Run this command with sudo to clean disk and logs.'
    local before_kb after_kb freed_mb
    before_kb=$(LC_ALL=C df -Pk / | awk 'NR==2 { print $4 }') || before_kb=0
    printf '\nCleaning system logs and package caches...\n'
    if command -v journalctl >/dev/null; then
        journalctl --vacuum-time=7d --vacuum-size=100M || true
    fi
    if command -v apt-get >/dev/null; then
        apt-get clean || true
        apt-get autoremove -y || true
    fi
    if [[ -d /var/log ]]; then
        find /var/log -maxdepth 3 -type f \( -name '*.gz' -o -name '*.old' -o -name '*.[0-9]' \) -delete 2>/dev/null || true
    fi
    if [[ -d /var/tmp ]]; then
        find /var/tmp -maxdepth 1 -type d -name 'gre-tunnel-tool.*' -mtime +1 -exec rm -rf -- {} + 2>/dev/null || true
    fi
    after_kb=$(LC_ALL=C df -Pk / | awk 'NR==2 { print $4 }') || after_kb=$before_kb
    freed_mb=$(( after_kb > before_kb ? (after_kb - before_kb) / 1024 : 0 ))
    printf 'Disk cleanup complete. Freed about %s MiB.\n' "$freed_mb"
    LC_ALL=C df -h /
}

set_auto_mtu_one() (
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local staged='' family peer_route underlay new_mtu old_mtu saved_updated=false
    local device_pattern='[[:space:]]dev[[:space:]]+([^[:space:]]+)'
    local -a new_args=()

    lock_changes /run/gre-tunnel-service.lock || die 'Could not lock tunnel service changes.'
    lock_changes /run/gre-tunnel.lock || die 'Could not lock tunnel changes.'

    if read_saved_tunnel "$unit_file"; then
        if [[ $saved_mtu != auto ]]; then
            require_systemd
            new_args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" auto)
            if [[ $saved_type == vxlan || $saved_type == geneve ]]; then
                new_args+=("$saved_type" "$saved_vni" "$saved_port")
            elif [[ $saved_type == fou-gre || $saved_type == gue-ipip || $saved_type == l2tp ]]; then
                new_args+=("$saved_type" "$saved_port")
            elif [[ $saved_type == xgre || $saved_type == gretap || $saved_type == ipip || $saved_type == sit || $saved_type == isatap || $saved_type == erspan ]]; then
                new_args+=("$saved_type")
            fi
            if [[ -n $saved_a6 && -n $saved_b6 ]]; then
                new_args+=(ipv6 "$saved_a6" "$saved_b6")
            fi
            if [[ -n ${saved_ipsec:-} ]]; then
                new_args+=(ipsec "$saved_ipsec")
            fi
            if [[ ${saved_profile:-normal} == gaming ]]; then
                new_args+=(gaming)
            fi
            trap 'rm -f -- "$staged"' EXIT
            staged=$(mktemp -- "$unit_file.mtu.XXXXXX") || die "Could not stage MTU update for $service."
            awk -v settings="${new_args[*]}" '
                /^ExecStart=.* up / {
                    sub(/ up .*/, " up " settings)
                    replaced++
                }
                { print }
                END { if (replaced != 1) exit 1 }
            ' "$unit_file" > "$staged" && chmod --reference="$unit_file" "$staged" ||
                die "Could not update saved MTU in $service."
            mv -fT -- "$staged" "$unit_file" || die "Could not save MTU update in $service."
            systemctl daemon-reload || die "Could not reload systemd after updating $service."
            saved_updated=true
        fi
    fi

    if read_tunnel && [[ -n $(ip -o link show up dev "$interface" 2>/dev/null) ]]; then
        family=$(endpoint_family "$tunnel_local") || die "Invalid local endpoint on $interface."
        peer_route=$(ip -o "$family" route get "$tunnel_remote" from "$tunnel_local") ||
            die "No route to peer endpoint $tunnel_remote for $interface."
        [[ $peer_route =~ $device_pattern ]] || die "Could not determine underlay interface for $interface."
        underlay=${BASH_REMATCH[1]}
        case $underlay in
            lo|gre-tunnel|gre-iran[0-9]*) die "Invalid underlay interface '$underlay' for $interface." ;;
        esac
        local ipsec_flag=false sit_dev=''
        if [[ -n ${saved_ipsec:-} ]]; then ipsec_flag=true; fi
        new_mtu=$(auto_mtu "$family" "$tunnel_local" "$tunnel_remote" "$underlay" "$peer_route" "$tunnel_mode" "$ipsec_flag") || return 1
        if [[ ${saved_profile:-normal} == gaming ]]; then
            if (( new_mtu > 1420 )); then new_mtu=1420
            elif (( new_mtu > 1300 )); then new_mtu=$((new_mtu - 20)); fi
            if command -v tc >/dev/null 2>&1; then
                tc qdisc replace dev "$interface" root fq_codel 2>/dev/null || true
            fi
        fi
        if [[ $tunnel_mode == sit || $tunnel_mode == isatap ]]; then
            if [[ $tunnel_mode == isatap ]]; then sit_dev=$(isatap_underlay_dev); else sit_dev=$(sit_underlay_dev); fi
            if ip link show dev "$sit_dev" >/dev/null 2>&1; then
                ip link set dev "$sit_dev" mtu "$((new_mtu + 40))" || true
            fi
        fi
        old_mtu=$(link_mtu "$interface") || die "Could not read current MTU for $interface."
        if [[ $old_mtu != "$new_mtu" ]]; then
            ip link set dev "$interface" mtu "$new_mtu" || die "Could not set MTU $new_mtu on $interface."
            mss_clamp_apply "$interface" "$new_mtu"
            printf 'Tunnel %s: MTU updated %s -> %s bytes (auto, MSS re-clamped).\n' "$interface" "$old_mtu" "$new_mtu"
        elif [[ $saved_updated == true ]]; then
            printf 'Tunnel %s: saved MTU switched to auto; live MTU confirmed at %s bytes.\n' "$interface" "$new_mtu"
        else
            printf 'Tunnel %s: MTU confirmed at %s bytes (auto).\n' "$interface" "$new_mtu"
        fi
    elif [[ $saved_updated == true ]]; then
        printf 'Tunnel %s: saved MTU switched from %s to auto (applies on next start).\n' "$interface" "$saved_mtu"
    elif read_saved_tunnel "$unit_file"; then
        printf 'Tunnel %s: saved MTU is already auto (tunnel is currently down).\n' "$interface"
    else
        die "Tunnel $interface is not configured."
    fi
)

set_auto_mtu() {
    (( EUID == 0 )) || die 'Run this command with sudo to set automatic MTU.'
    local number result=0
    local -a targets=()
    if [[ $peer_number != legacy ]]; then
        targets=("$peer_number")
    else
        mapfile -t targets < <(list_tunnels)
    fi
    if (( ${#targets[@]} == 0 )); then
        printf 'No tunnels configured yet. New tunnels automatically use auto MTU.\n'
        return 0
    fi
    for number in "${targets[@]}"; do
        if ! (
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            set_auto_mtu_one
        ); then
            result=1
        fi
    done
    return "$result"
}

status() {
    local data label state boot local_address remote_address inside_local inside_peer mode
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile

    data=$(tunnel_info) || die 'The selected tunnel is no longer configured.'
    read -r label state boot local_address remote_address inside_local inside_peer mode <<< "$data"
    printf '\nConnection %s\n %-13s %s\n %-13s %s\n %-13s %s\n %-13s %s\n %-13s %s\n' \
        "$label" 'Type' "$mode" 'State' "$state" 'Start on boot' "$boot" 'Endpoints' "$local_address -> $remote_address" 'Tunnel IPv4' "$inside_local -> $inside_peer"
    if read_saved_tunnel "$unit_file"; then
        if [[ -n $saved_a6 && -n $saved_b6 ]]; then
            case ${saved_role,,} in
                a|kharej) printf ' %-13s %s\n' 'Tunnel IPv6' "$saved_a6 -> $saved_b6" ;;
                *) printf ' %-13s %s\n' 'Tunnel IPv6' "$saved_b6 -> $saved_a6" ;;
            esac
        fi
        if [[ ( $mode == VXLAN* || $mode == GENEVE* ) && ( $saved_type == vxlan || $saved_type == geneve ) ]]; then
            printf ' %-13s %s\n %-13s %s\n' "${saved_type^^} VNI" "$saved_vni" "${saved_type^^} UDP port" "$saved_port"
        fi
        if [[ ( $mode == FOU-GRE* || $mode == GUE-IPIP* || $mode == L2TP* ) && -n ${saved_port:-} ]]; then
            printf ' %-13s %s (UDP encapsulation)\n' "${saved_type^^} port" "$saved_port"
        fi
        if [[ $mode == XGRE* && $saved_type == xgre ]]; then
            local xk=100
            if [[ $peer_number != legacy ]]; then xk=$((100 + peer_number)); fi
            printf ' %-13s key %s (ttl 255, tos inherit, nopmtudisc%s)\n' 'XGRE options' "$xk"                 "$([[ ${saved_role,,} == b || ${saved_role,,} == iran ]] && printf ', ignore-df' || true)"
        fi
        if [[ $mode == SIT* && $saved_type == sit ]]; then
            printf ' %-13s %s (proto 41, IPv4-over-IPv6)\n' 'SIT underlay' "$(sit_underlay_dev)"
        fi
        if [[ $mode == ISATAP* && $saved_type == isatap ]]; then
            printf ' %-13s %s (proto 41, ISATAP IPv4-over-IPv6)\n' 'ISATAP link' "$(isatap_underlay_dev)"
        fi
        if [[ -n ${saved_ipsec:-} ]]; then
            printf ' %-13s %s\n' 'IPsec' 'Enabled (strongSwan IKEv2 PSK)'
        fi
        if [[ ${saved_profile:-normal} == gaming ]]; then
            printf ' %-13s %s\n' 'Profile' 'Gaming (fq_codel + low-jitter MTU)'
        else
            printf ' %-13s %s\n' 'Profile' 'Normal'
        fi
    fi
    if [[ ${1-} == brief ]]; then
        return 0
    fi
    if ip link show dev "$interface" >/dev/null 2>&1; then
        printf '\nInterface details\n'
        ip -d link show dev "$interface"
        ip -4 address show dev "$interface"
    fi
    if managed_file "$speed_unit_file"; then
        local listener_state
        listener_state=$(systemctl is-active "$speed_service" 2>/dev/null) || listener_state=${listener_state:-Unknown}
        printf 'Speed listener: %s\n' "$listener_state"
    fi
}

lock_changes() {
    (( EUID == 0 )) || die 'Run this command with sudo.'
    command -v flock >/dev/null || die 'Install util-linux for the flock command.'
    local lock_fd
    exec {lock_fd}>"$1" || die "Could not open lock $1."
    flock -x "$lock_fd"
}

remove_interface() {
    local sit_dev isatap_dev l2tp_tid=100
    local saved_role='' saved_local='' saved_remote='' saved_a='' saved_b='' saved_mtu='' saved_type='' saved_vni='' saved_port='' saved_a6='' saved_b6='' saved_ipsec='' saved_profile='normal'
    sit_dev=$(sit_underlay_dev)
    isatap_dev=$(isatap_underlay_dev)
    if [[ $peer_number != legacy ]]; then l2tp_tid=$((100 + peer_number)); fi
    lock_changes /run/gre-tunnel.lock
    mss_clamp_remove "$interface"
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "$net_dir/$interface/ifalias") == "$owner "* ]] || die "$interface is managed outside this script."
        ip link delete dev "$interface" 2>/dev/null || true
    fi
    if read_saved_tunnel "$unit_file" && [[ $saved_type == l2tp ]]; then
        ip l2tp del session tunnel_id "$l2tp_tid" session_id "$l2tp_tid" 2>/dev/null || true
        ip l2tp del tunnel tunnel_id "$l2tp_tid" 2>/dev/null || true
    fi
    if ip link show dev "$sit_dev" >/dev/null 2>&1; then
        if [[ $(cat "$net_dir/$sit_dev/ifalias" 2>/dev/null || true) == "$owner sit-underlay $interface "* ]]; then
            ip link delete dev "$sit_dev"
        fi
    fi
    if ip link show dev "$isatap_dev" >/dev/null 2>&1; then
        if [[ $(cat "$net_dir/$isatap_dev/ifalias" 2>/dev/null || true) == "$owner isatap-underlay $interface "* ]]; then
            ip link delete dev "$isatap_dev"
        fi
    fi
    if read_saved_tunnel "$unit_file" && [[ ( $saved_type == fou-gre || $saved_type == gue-ipip ) && -n $saved_port && -n $saved_local ]]; then
        if ! fou_port_used_by_other "$saved_port" "$saved_local"; then
            ip fou del port "$saved_port" local "$saved_local" 2>/dev/null || true
        fi
    fi
    printf 'Tunnel %s is down.\n' "$interface"
}

valid_ipsec_psk() {
    [[ $1 =~ ^[a-zA-Z0-9._:@+=/-]{8,64}$ ]]
}

generate_ipsec_psk() {
    local psk=''
    if command -v openssl >/dev/null 2>&1; then
        psk=$(openssl rand -hex 16 2>/dev/null || true)
    fi
    if [[ -z $psk && -r /proc/sys/kernel/random/uuid ]]; then
        psk=$(tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null || true)
    fi
    if [[ -z $psk ]]; then
        printf -v psk 'gre%04x%04x%04x%04x' "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM"
    fi
    printf '%s\n' "$psk"
}

ensure_strongswan() {
    if command -v ipsec >/dev/null 2>&1; then
        return 0
    fi
    (( EUID == 0 )) || die 'IPsec requires strongSwan. Run with sudo to install it.'
    command -v apt-get >/dev/null 2>&1 || die 'Install strongswan to use IPsec encryption.'
    printf 'strongSwan not found; installing automatically via APT...\n'
    repair_apt
    DEBIAN_FRONTEND=noninteractive apt-get update &&
        DEBIAN_FRONTEND=noninteractive apt-get install -y strongswan strongswan-starter ||
        DEBIAN_FRONTEND=noninteractive apt-get install -y strongswan ||
        die 'Could not install strongSwan automatically.'
    command -v ipsec >/dev/null 2>&1 || die 'strongSwan installation finished, but ipsec command was not found.'
}

reload_ipsec_daemon() {
    local svc
    if command -v systemctl >/dev/null 2>&1; then
        for svc in strongswan-starter.service strongswan.service ipsec.service; do
            if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "^${svc}"; then
                systemctl enable "$svc" >/dev/null 2>&1 || true
                if systemctl is-active --quiet "$svc" 2>/dev/null; then
                    ipsec reload >/dev/null 2>&1 && ipsec rereadsecrets >/dev/null 2>&1 || systemctl restart "$svc" >/dev/null 2>&1 || true
                else
                    systemctl start "$svc" >/dev/null 2>&1 || true
                fi
                return 0
            fi
        done
    fi
    if command -v ipsec >/dev/null 2>&1; then
        ipsec rereadsecrets >/dev/null 2>&1 || true
        ipsec reload >/dev/null 2>&1 || ipsec restart >/dev/null 2>&1 || true
    fi
}

configure_ipsec_tunnel() (
    local local_ep=$1 remote_ep=$2 psk=$3
    local conf_file=$ipsec_dir/gre-tunnel-$interface.conf
    local sec_file=$ipsec_dir/gre-tunnel-$interface.secrets
    local conn_name="gre_tunnel_${interface//-/_}"
    local temp_conf='' temp_sec=''
    ensure_strongswan
    lock_changes /run/gre-tunnel-ipsec.lock || die 'Could not lock IPsec settings.'
    install -d -m 0755 -- "$ipsec_dir" || die "Could not create $ipsec_dir."
    if [[ ! -f $ipsec_main_conf ]]; then
        printf 'config setup\n  charondebug="ike 1, knl 1, cfg 0"\ninclude %s/gre-tunnel-*.conf\n' "$ipsec_dir" > "$ipsec_main_conf"
    elif ! grep -Fq "include $ipsec_dir/gre-tunnel-*.conf" "$ipsec_main_conf"; then
        printf '\ninclude %s/gre-tunnel-*.conf\n' "$ipsec_dir" >> "$ipsec_main_conf"
    fi
    if [[ ! -f $ipsec_main_secrets ]]; then
        printf 'include %s/gre-tunnel-*.secrets\n' "$ipsec_dir" > "$ipsec_main_secrets"
        chmod 0600 "$ipsec_main_secrets" || true
    elif ! grep -Fq "include $ipsec_dir/gre-tunnel-*.secrets" "$ipsec_main_secrets"; then
        printf '\ninclude %s/gre-tunnel-*.secrets\n' "$ipsec_dir" >> "$ipsec_main_secrets"
    fi
    trap 'rm -f -- "$temp_conf" "$temp_sec"' EXIT
    temp_conf=$(mktemp "${conf_file}.XXXXXX") || die 'Could not stage IPsec config.'
    cat > "$temp_conf" <<EOF || die 'Could not write IPsec config.'
$unit_marker
conn $conn_name
  type=transport
  left=$local_ep
  right=$remote_ep
  keyexchange=ikev2
  ike=aes256gcm16-sha512-ecp384,aes256-sha256-modp2048!
  esp=aes256gcm16-sha512-ecp384,aes256-sha256!
  authby=secret
  auto=start
  keyingtries=%forever
  dpdaction=restart
  dpddelay=30s
  dpdtimeout=120s
  rekeymargin=3m
  rekeyfuzz=100%
  reauth=no
EOF
    chmod 0644 "$temp_conf" && mv -fT -- "$temp_conf" "$conf_file" || die 'Could not save IPsec config.'
    temp_sec=$(mktemp "${sec_file}.XXXXXX") || die 'Could not stage IPsec secrets.'
    printf '%s\n%s %s : PSK "%s"\n' "$unit_marker" "$local_ep" "$remote_ep" "$psk" > "$temp_sec" || die 'Could not write IPsec secrets.'
    chmod 0600 "$temp_sec" && mv -fT -- "$temp_sec" "$sec_file" || die 'Could not save IPsec secrets.'
    reload_ipsec_daemon
    ipsec up "$conn_name" >/dev/null 2>&1 || true
)

remove_ipsec_tunnel() (
    local conf_file=$ipsec_dir/gre-tunnel-$interface.conf
    local sec_file=$ipsec_dir/gre-tunnel-$interface.secrets
    local conn_name="gre_tunnel_${interface//-/_}"
    [[ -f $conf_file || -f $sec_file ]] || return 0
    lock_changes /run/gre-tunnel-ipsec.lock || return 1
    if command -v ipsec >/dev/null 2>&1; then
        ipsec down "$conn_name" >/dev/null 2>&1 || true
    fi
    rm -f -- "$conf_file" "$sec_file"
    reload_ipsec_daemon
)

up() {
    local check_only=false
    if [[ ${1-} == --check ]]; then check_only=true; shift; fi
    (( $# >= 3 && $# <= 15 )) || die 'See --help for the up command.'
    local role=$1 local_endpoint=$2 peer_endpoint=$3
    local a_ipv4=${4-$default_a} b_ipv4=${5-$default_b} requested_mtu=${6-auto}
    local inner_local inner_peer inner_local6='' inner_peer6='' a_ipv6='' b_ipv6=''
    local family mode local_addresses peer_route underlay mtu signature details
    local vni='' vxlan_port='' req_type='' ipsec_psk='' erspan_key=100 tunnel_profile=normal
    local device_pattern='[[:space:]]dev[[:space:]]+([^[:space:]]+)'

    if (( $# > 6 )); then
        shift 6
        while (( $# > 0 )); do
            case $1 in
                xgre|gretap|ipip|sit|isatap|erspan)
                    [[ -z $req_type ]] || die 'Choose only one tunnel mode.'
                    req_type=$1
                    shift 1
                    ;;
                fou-gre|gue-ipip|l2tp)
                    (( $# >= 2 )) && [[ -z $req_type ]] || die "Use $1 followed by the UDP port."
                    req_type=$1
                    vxlan_port=$2
                    shift 2
                    ;;
                vxlan|geneve)
                    (( $# >= 3 )) && [[ -z $req_type ]] || die "Use $1 followed by the VNI and UDP port."
                    req_type=$1
                    vni=$2 vxlan_port=$3
                    shift 3
                    ;;
                ipv6)
                    (( $# >= 3 )) && [[ -z $a_ipv6 ]] || die 'Use ipv6 followed by Kharej and Iran inner IPv6 addresses.'
                    a_ipv6=$2 b_ipv6=$3
                    shift 3
                    ;;
                ipsec)
                    (( $# >= 2 )) && [[ -z $ipsec_psk ]] || die 'Use ipsec followed by a pre-shared key.'
                    ipsec_psk=$2
                    valid_ipsec_psk "$ipsec_psk" || die 'IPsec PSK must be 8-64 characters (letters, numbers, . _ : @ + = / -).'
                    shift 2
                    ;;
                gaming|normal)
                    tunnel_profile=$1
                    shift 1
                    ;;
                *) die 'See --help for the up command.' ;;
            esac
        done
    fi

    ipv4 "$a_ipv4" && ipv4 "$b_ipv4" || die 'Both inner addresses must be unicast IPv4 addresses without a prefix.'
    [[ $a_ipv4 != "$b_ipv4" ]] || die 'Choose two different inner IPv4 addresses.'
    if [[ ( $req_type == sit || $req_type == isatap ) && -z $a_ipv6 && -z $b_ipv6 ]]; then
        a_ipv6=$default_a6
        b_ipv6=$default_b6
    fi
    if [[ -n $a_ipv6 || -n $b_ipv6 ]]; then
        ipv6_addr "$a_ipv6" && ipv6_addr "$b_ipv6" || die 'Both inner IPv6 addresses must be valid IPv6 addresses without a prefix.'
        [[ $a_ipv6 != "$b_ipv6" ]] || die 'Choose two different inner IPv6 addresses.'
    fi
    if [[ $requested_mtu != auto ]]; then
        [[ $requested_mtu =~ ^[1-9][0-9]{2,4}$ ]] && (( requested_mtu >= 576 && requested_mtu <= 65535 )) ||
            die 'Enter auto or an MTU from 576 to 65535 bytes.'
    fi
    case ${role,,} in
        a|kharej) inner_local=$a_ipv4; inner_peer=$b_ipv4; inner_local6=$a_ipv6; inner_peer6=$b_ipv6 ;;
        b|iran) inner_local=$b_ipv4; inner_peer=$a_ipv4; inner_local6=$b_ipv6; inner_peer6=$a_ipv6 ;;
        *) die 'Use role a (Kharej) or b (Iran).' ;;
    esac

    family=$(endpoint_family "$local_endpoint") || die 'Enter a valid local IPv4 or IPv6 endpoint without a prefix or scope ID.'
    [[ $family == "$(endpoint_family "$peer_endpoint")" ]] || die 'Use two IPv4 endpoints or two IPv6 endpoints.'
    mode=gre
    case $req_type in
        vxlan)
            validate_vxlan "$vni" "$vxlan_port"
            mode=vxlan
            ;;
        geneve)
            validate_vxlan "$vni" "$vxlan_port"
            mode=geneve
            ;;
        gretap)
            if [[ $family == -6 ]]; then
                mode=ip6gretap
            else
                mode=gretap
            fi
            ;;
        l2tp)
            port_number "$vxlan_port" || die 'Enter an L2TP UDP port from 1 to 65535.'
            mode=l2tp
            ;;
        isatap)
            [[ $family == -4 ]] || die 'ISATAP requires IPv4 server endpoints.'
            mode=isatap
            ;;
        xgre)
            if [[ $family == -6 ]]; then
                mode=ip6xgre
            else
                mode=xgre
            fi
            ;;
        fou-gre)
            [[ $family == -4 ]] || die 'FOU-GRE requires IPv4 server endpoints.'
            port_number "$vxlan_port" || die 'Enter a FOU-GRE UDP port from 1 to 65535.'
            mode=fou-gre
            ;;
        gue-ipip)
            [[ $family == -4 ]] || die 'GUE-IPIP requires IPv4 server endpoints.'
            port_number "$vxlan_port" || die 'Enter a GUE-IPIP UDP port from 1 to 65535.'
            if [[ -n $a_ipv6 ]]; then
                die 'GUE-IPIP carries IPv4 inner traffic only; use FOU-GRE, GRE, XGRE, VXLAN, SIT, or ERSPAN for inner IPv6.'
            fi
            mode=gue-ipip
            ;;
        ipip)
            if [[ $family == -6 ]]; then
                mode=ip6tnl
            else
                mode=ipip
                if [[ -n $a_ipv6 ]]; then
                    die 'IPIP over IPv4 endpoints carries IPv4 inner traffic only; use GRE, VXLAN, SIT, ERSPAN, or IPv6 endpoints for inner IPv6.'
                fi
            fi
            ;;
        sit)
            [[ $family == -4 ]] || die 'SIT (6to4) requires IPv4 server endpoints.'
            mode=sit
            ;;
        erspan)
            if [[ $family == -6 ]]; then
                mode=ip6erspan
            else
                mode=erspan
            fi
            ;;
        '')
            if [[ $family == -6 ]]; then mode=ip6gre; fi
            ;;
    esac
    if [[ $peer_number != legacy ]]; then
        erspan_key=$((100 + peer_number))
    fi
    [[ $local_endpoint != "$peer_endpoint" ]] || die 'Choose two different endpoints.'
    if [[ $family == -4 && ( $a_ipv4 == "$local_endpoint" || $a_ipv4 == "$peer_endpoint" || $b_ipv4 == "$local_endpoint" || $b_ipv4 == "$peer_endpoint" ) ]]; then
        die 'Choose inner IPv4 addresses different from the server endpoints.'
    fi
    if [[ -n $a_ipv6 && $family == -6 && ( $a_ipv6 == "$local_endpoint" || $a_ipv6 == "$peer_endpoint" || $b_ipv6 == "$local_endpoint" || $b_ipv6 == "$peer_endpoint" ) ]]; then
        die 'Choose inner IPv6 addresses different from the server endpoints.'
    fi

    (( EUID == 0 )) || die 'Run this command with sudo.'
    if [[ $check_only == false ]]; then check_traffic_limit || return 1; fi
    local_addresses=$(ip -o "$family" address show to "$local_endpoint")
    [[ -n $local_addresses ]] || die "$local_endpoint must be assigned to this server."
    peer_route=$(ip -o "$family" route get "$peer_endpoint" from "$local_endpoint") || die 'The peer endpoint needs an existing route from the local endpoint.'
    [[ $peer_route =~ $device_pattern ]] || die 'The peer endpoint route has no network interface.'
    underlay=${BASH_REMATCH[1]}
    case $underlay in
        lo) die 'The peer endpoint must be on the other server.' ;;
        gre-tunnel|gre-iran[0-9]*) die 'The peer endpoint must be reachable outside the managed tunnels.' ;;
    esac
    mtu=$requested_mtu
    if [[ $mtu == auto && $check_only == false ]]; then
        mtu=$(auto_mtu "$family" "$local_endpoint" "$peer_endpoint" "$underlay" "$peer_route" "$mode" "$([[ -n $ipsec_psk ]] && printf true || printf false)")
        if [[ $tunnel_profile == gaming ]]; then
            # Safe gaming MTU margin: avoids silent DF-bit drops & transit fragmentation
            if (( mtu > 1420 )); then
                mtu=1420
            elif (( mtu > 1300 )); then
                mtu=$((mtu - 20))
            fi
        fi
    fi

    lock_changes /run/gre-tunnel.lock || die 'Could not lock tunnel changes.'
    assert_unique "$a_ipv4" "$b_ipv4" "$local_endpoint" "$peer_endpoint" "$mode" "$vni" "$vxlan_port" "$family" "$a_ipv6" "$b_ipv6"
    check_subnet_clash "$a_ipv4" "$b_ipv4"
    if [[ $check_only == true ]]; then return 0; fi
    local sit_dev='' sit_sig='' sit_outer_mtu=0 rebuild_sit=false
    if [[ $mode == sit || $mode == isatap ]]; then
        if command -v sysctl >/dev/null && [[ $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || true) == 1 ]]; then
            die "IPv6 is disabled server-wide (disable_ipv6=1). Enable IPv6 (More actions -> 4 IPv6 on/off) to use ${mode^^}."
        fi
        if [[ $mode == isatap ]]; then
            sit_dev=$(isatap_underlay_dev)
            sit_sig="$owner isatap-underlay $interface $local_endpoint $peer_endpoint"
        else
            sit_dev=$(sit_underlay_dev)
            sit_sig="$owner sit-underlay $interface $local_endpoint $peer_endpoint"
        fi
        sit_outer_mtu=$((mtu + 40))
    fi
    signature="$owner $mode $local_endpoint $peer_endpoint $inner_local $inner_peer"
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "$net_dir/$interface/ifalias") == "$signature" ]] || die "$interface already exists with a different configuration. Check its details and stop it before reconfiguring."
        if [[ $mode == vxlan ]]; then
            details=$(ip -d -o link show dev "$interface")
            [[ " $details " == *" vxlan id $vni "* && " $details " == *" dstport $vxlan_port "* ]] ||
                die 'Stop the existing VXLAN tunnel before changing its VNI or UDP port.'
        elif [[ $mode == sit || $mode == isatap ]]; then
            if ! ip link show dev "$sit_dev" >/dev/null 2>&1 ||
               [[ $(cat "$net_dir/$sit_dev/ifalias" 2>/dev/null || true) != "$sit_sig" ]]; then
                # Automatically migrate legacy plain-SIT interface to nested sit-N + ipip6.
                ip link delete dev "$interface" || die "Could not replace legacy SIT interface $interface."
                rebuild_sit=true
            else
                ip link set dev "$sit_dev" mtu "$sit_outer_mtu"
                ip link set dev "$sit_dev" up
                ip -6 address replace "$inner_local6/64" dev "$sit_dev" 2>/dev/null ||
                    ip -6 address replace "$inner_local6/128" dev "$sit_dev" ||
                    die "Could not refresh SIT IPv6 ($inner_local6) on $sit_dev."
                ip -6 route replace "$inner_peer6/128" dev "$sit_dev" ||
                    die "Could not refresh SIT IPv6 route ($inner_peer6) on $sit_dev."
            fi
        fi
        if [[ $rebuild_sit == false ]]; then
            ip link set dev "$interface" mtu "$mtu"
            ip -4 address replace "$inner_local" peer "$inner_peer/32" dev "$interface"
            ip link set dev "$interface" up
        fi
    fi
    if ! ip link show dev "$interface" >/dev/null 2>&1 || [[ $rebuild_sit == true ]]; then
        case $mode in
            vxlan)
                if command -v modprobe >/dev/null; then modprobe vxlan 2>/dev/null || true; fi
                ip link add "$interface" type vxlan id "$vni" local "$local_endpoint" remote "$peer_endpoint" \
                    dev "$underlay" dstport "$vxlan_port" nolearning || die 'Could not create VXLAN. Check kernel vxlan support (modprobe vxlan) and whether this VNI/UDP port is already in use.'
                ;;
            geneve)
                if command -v modprobe >/dev/null; then modprobe geneve 2>/dev/null || true; fi
                ip link add "$interface" type geneve id "$vni" remote "$peer_endpoint" dstport "$vxlan_port" ||
                    die 'Could not create GENEVE. Check kernel geneve support (modprobe geneve) and whether this VNI/UDP port is free.'
                ;;
            gretap)
                if command -v modprobe >/dev/null; then modprobe ip_gre 2>/dev/null || true; fi
                ip link add "$interface" type gretap local "$local_endpoint" remote "$peer_endpoint" key "$erspan_key" ttl 255 ||
                    die 'Could not create GRETAP. Check kernel ip_gre support and for an existing tunnel using these endpoints.'
                ;;
            ip6gretap)
                if command -v modprobe >/dev/null; then modprobe ip6_gre 2>/dev/null || true; fi
                ip link add "$interface" type ip6gretap local "$local_endpoint" remote "$peer_endpoint" key "$erspan_key" hoplimit 255 ||
                    die 'Could not create IP6GRETAP. Check kernel ip6_gre support and for an existing tunnel using these endpoints.'
                ;;
            l2tp)
                if command -v modprobe >/dev/null; then
                    modprobe l2tp_core 2>/dev/null || true
                    modprobe l2tp_netlink 2>/dev/null || true
                    modprobe l2tp_eth 2>/dev/null || true
                fi
                ip l2tp del session tunnel_id "$erspan_key" session_id "$erspan_key" 2>/dev/null || true
                ip l2tp del tunnel tunnel_id "$erspan_key" 2>/dev/null || true
                ip l2tp add tunnel tunnel_id "$erspan_key" peer_tunnel_id "$erspan_key" encap udp \
                    local "$local_endpoint" remote "$peer_endpoint" udp_sport "$vxlan_port" udp_dport "$vxlan_port" ||
                    die 'Could not create L2TPv3 tunnel. Check kernel l2tp_eth/l2tp_netlink support and UDP port.'
                if ! ip l2tp add session name "$interface" tunnel_id "$erspan_key" session_id "$erspan_key" peer_session_id "$erspan_key"; then
                    ip l2tp del tunnel tunnel_id "$erspan_key" 2>/dev/null || true
                    die 'Could not create L2TPv3 Ethernet session.'
                fi
                ;;
            xgre)
                if command -v modprobe >/dev/null; then modprobe ip_gre 2>/dev/null || true; fi
                local -a xgre_flags=()
                if [[ ${role,,} == b || ${role,,} == iran ]]; then xgre_flags=(ignore-df); fi
                ip link add "$interface" type gre local "$local_endpoint" remote "$peer_endpoint" \
                    key "$erspan_key" ttl 255 tos inherit nopmtudisc "${xgre_flags[@]}" ||
                    die 'Could not create XGRE. Check kernel ip_gre support and for an existing tunnel using these endpoints.'
                ;;
            ip6xgre)
                if command -v modprobe >/dev/null; then modprobe ip6_gre 2>/dev/null || true; fi
                ip link add "$interface" type ip6gre local "$local_endpoint" remote "$peer_endpoint" \
                    key "$erspan_key" hoplimit 255 ||
                    die 'Could not create IP6XGRE. Check kernel ip6_gre support and for an existing tunnel using these endpoints.'
                ;;
            fou-gre)
                if command -v modprobe >/dev/null; then
                    modprobe fou 2>/dev/null || true
                    modprobe ip_gre 2>/dev/null || true
                fi
                ip fou add port "$vxlan_port" ipproto 47 local "$local_endpoint" 2>/dev/null || true
                ip link add "$interface" type gre local "$local_endpoint" remote "$peer_endpoint" \
                    key "$erspan_key" ttl 255 encap fou encap-sport auto encap-dport "$vxlan_port" ||
                    die 'Could not create FOU-GRE. Check kernel fou + ip_gre support (modprobe fou) and whether this UDP port is free.'
                ;;
            gue-ipip)
                if command -v modprobe >/dev/null; then
                    modprobe fou 2>/dev/null || true
                    modprobe ipip 2>/dev/null || true
                fi
                ip fou add port "$vxlan_port" gue local "$local_endpoint" 2>/dev/null || true
                ip link add "$interface" type ipip local "$local_endpoint" remote "$peer_endpoint" \
                    ttl 255 encap gue encap-sport auto encap-dport "$vxlan_port" ||
                    die 'Could not create GUE-IPIP. Check kernel fou + ipip support (modprobe fou) and whether this UDP port is free.'
                ;;
            ipip)
                if command -v modprobe >/dev/null; then modprobe ipip 2>/dev/null || true; fi
                ip -4 tunnel add "$interface" mode ipip remote "$peer_endpoint" local "$local_endpoint" ttl 255 ||
                    die 'Could not create IPIP. Check kernel ipip support and for an existing tunnel using these endpoints.'
                ;;
            ip6tnl)
                if command -v modprobe >/dev/null; then
                    modprobe ipip 2>/dev/null || true
                    modprobe ip6_tunnel 2>/dev/null || true
                fi
                ip -6 tunnel add "$interface" mode any remote "$peer_endpoint" local "$local_endpoint" ttl 255 ||
                    die 'Could not create IPIP (IPv6). Check kernel ip6_tunnel support and for an existing tunnel using these endpoints.'
                ;;
            sit|isatap)
                if command -v modprobe >/dev/null; then
                    modprobe sit 2>/dev/null || true
                    modprobe ip6_tunnel 2>/dev/null || true
                fi
                if ip link show dev "$sit_dev" >/dev/null 2>&1; then
                    [[ $(cat "$net_dir/$sit_dev/ifalias" 2>/dev/null || true) == "$owner ${mode}-underlay "* ]] ||
                        die "$sit_dev already exists and is managed outside this script."
                    ip link delete dev "$sit_dev" || die "Could not replace stale ${mode^^} underlay $sit_dev."
                fi
                local ul_ttl=255
                if [[ $mode == isatap ]]; then ul_ttl=64; fi
                ip -4 tunnel add "$sit_dev" mode "$mode" remote "$peer_endpoint" local "$local_endpoint" ttl "$ul_ttl" ||
                    die "Could not create ${mode^^} underlay. Check kernel sit support and for an existing tunnel using these endpoints." 
                if ! ip link set dev "$sit_dev" mtu "$sit_outer_mtu" ||
                   ! ip link set dev "$sit_dev" up ||
                   ! ip -6 address replace "$inner_local6/64" dev "$sit_dev" ||
                   ! ip -6 route replace "$inner_peer6/128" dev "$sit_dev" ||
                   ! ip link set dev "$sit_dev" alias "$sit_sig"; then
                    ip link delete dev "$sit_dev" 2>/dev/null || true
                    die "Could not configure SIT underlay $sit_dev."
                fi
                if ! ip -6 tunnel add "$interface" mode ipip6 remote "$inner_peer6" local "$inner_local6" dev "$sit_dev" hoplimit 255 encaplimit none; then
                    ip link delete dev "$sit_dev" 2>/dev/null || true
                    die 'Could not create IPv4-over-IPv6 (ipip6) layer on SIT. Check kernel ip6_tunnel support.'
                fi
                ;;
            erspan)
                if command -v modprobe >/dev/null; then modprobe ip_gre 2>/dev/null || true; fi
                ip link add dev "$interface" type erspan local "$local_endpoint" remote "$peer_endpoint" \
                    seq key "$erspan_key" erspan_ver 1 erspan 1 ttl 255 ||
                    die 'Could not create ERSPAN. Check kernel ip_gre/erspan support and for an existing tunnel using these endpoints.'
                ;;
            ip6erspan)
                if command -v modprobe >/dev/null; then modprobe ip6_gre 2>/dev/null || true; fi
                ip link add dev "$interface" type ip6erspan local "$local_endpoint" remote "$peer_endpoint" \
                    seq key "$erspan_key" erspan_ver 1 erspan 1 ||
                    die 'Could not create IP6ERSPAN. Check kernel ip6_gre/ip6erspan support and for an existing tunnel using these endpoints.'
                ;;
            *)
                ip "$family" tunnel add "$interface" mode "$mode" local "$local_endpoint" remote "$peer_endpoint" || die 'Could not create GRE. Check for an existing tunnel using these endpoints and GRE support on this server.'
                ;;
        esac
        if ! ip link set dev "$interface" mtu "$mtu" ||
           ! ip -4 address add "$inner_local" peer "$inner_peer/32" dev "$interface" ||
           ! ip link set dev "$interface" up ||
           ! ip link set dev "$interface" alias "$signature"; then
            ip link delete dev "$interface" 2>/dev/null || true
            if [[ -n $sit_dev ]]; then ip link delete dev "$sit_dev" 2>/dev/null || true; fi
            die "Could not configure the new ${mode^^} interface."
        fi
    fi

    if [[ -n $inner_local6 && $mode != sit && $mode != isatap ]]; then
        ip -6 address replace "$inner_local6" peer "$inner_peer6/128" dev "$interface" 2>/dev/null || {
            ip -6 address replace "$inner_local6/128" dev "$interface" &&
                ip -6 route replace "$inner_peer6/128" dev "$interface"
        } || die "Could not configure private IPv6 ($inner_local6 -> $inner_peer6) on $interface."
    fi

    ip -4 route replace "$inner_peer/32" dev "$interface" 2>/dev/null || true
    relax_rp_filter_for "$interface" "$underlay"
    mss_clamp_apply "$interface" "$mtu"
    if [[ $tunnel_profile == gaming ]] && command -v tc >/dev/null 2>&1; then
        tc qdisc replace dev "$interface" root fq_codel 2>/dev/null || true
    fi
    enable_tunnel_forwarding
    if [[ -n $ipsec_psk ]]; then
        configure_ipsec_tunnel "$local_endpoint" "$peer_endpoint" "$ipsec_psk" || die 'Could not configure IPsec (strongSwan) for this tunnel.'
    else
        remove_ipsec_tunnel >/dev/null 2>&1 || true
    fi
    auto_allow_ufw_tunnel "$interface" "$mode" "$peer_endpoint" "$vxlan_port" "$([[ -n $ipsec_psk ]] && printf true || printf false)" "$sit_dev" || true
    printf 'Tunnel %s ready (%s%s). Local IPv4 %s, peer IPv4 %s. MTU %s bytes (%s).\n' \
        "$interface" "${mode^^}" "${ipsec_psk:+ + IPsec}" "$inner_local" "$inner_peer" "$mtu" "$requested_mtu"
    if [[ $mode == sit || $mode == isatap ]]; then
        printf '%s underlay %s (proto 41, MTU %s): %s -> %s (carries IPv4 over IPv6).\n' \
            "${mode^^}" "$sit_dev" "$sit_outer_mtu" "$inner_local6" "$inner_peer6"
    elif [[ -n $inner_local6 ]]; then
        printf 'Private IPv6: %s -> %s.\n' "$inner_local6" "$inner_peer6"
    fi
    if [[ $mode == vxlan || $mode == geneve ]]; then
        printf '%s VNI %s, UDP port %s. Use these values on the peer.\n' "${mode^^}" "$vni" "$vxlan_port"
    elif [[ $mode == fou-gre || $mode == gue-ipip || $mode == l2tp ]]; then
        printf '%s UDP port %s (id/key %s). Use the same tunnel number and UDP port on the peer.\n' "${mode^^}" "$vxlan_port" "$erspan_key"
    elif [[ $mode == xgre || $mode == ip6xgre ]]; then
        printf 'XGRE key %s (ttl 255, tos inherit, nopmtudisc). Use the same tunnel number on the peer.\n' "$erspan_key"
    elif [[ $mode == gretap || $mode == ip6gretap ]]; then
        printf 'GRETAP key %s (L2 Ethernet-over-GRE). Use the same tunnel number on the peer.\n' "$erspan_key"
    elif [[ $mode == erspan || $mode == ip6erspan ]]; then
        printf 'ERSPAN key %s (erspan_ver 1). Use the same tunnel number on the peer.\n' "$erspan_key"
    fi
    if [[ -n $ipsec_psk ]]; then
        printf 'IPsec (strongSwan IKEv2 transport) active with PSK.\n'
    fi
    if [[ $tunnel_profile == gaming ]]; then
        printf 'Profile: Gaming (fq_codel anti-bufferbloat + safe gaming MTU).\n'
    fi
}

managed_file() {
    local file=${1:-$unit_file} first_line
    [[ -f $file && ! -L $file ]] &&
        IFS= read -r first_line < "$file" && [[ $first_line == "$unit_marker" ]]
}

read_saved_tunnel() {
    local file=$1 line idx
    local -a tokens=()
    managed_file "$file" || return 1
    while IFS= read -r line; do
        if [[ $line == ExecStart=*' up '* ]]; then
            IFS=' ' read -r -a tokens <<< "${line#* up }"
            saved_role=${tokens[0]:-}
            saved_local=${tokens[1]:-}
            saved_remote=${tokens[2]:-}
            saved_a=${tokens[3]:-10.200.0.1}
            saved_b=${tokens[4]:-10.200.0.2}
            saved_mtu=${tokens[5]:-auto}
            saved_type=gre
            saved_vni=''
            saved_port=''
            saved_a6=''
            saved_b6=''
            saved_ipsec=''
            saved_profile=normal
            idx=6
            while (( idx < ${#tokens[@]} )); do
                case ${tokens[idx]} in
                    xgre|gretap|ipip|sit|isatap|erspan)
                        saved_type=${tokens[idx]}
                        ((idx += 1))
                        ;;
                    fou-gre|gue-ipip|l2tp)
                        saved_type=${tokens[idx]}
                        saved_port=${tokens[idx+1]:-}
                        ((idx += 2))
                        ;;
                    vxlan|geneve)
                        saved_type=${tokens[idx]}
                        saved_vni=${tokens[idx+1]:-}
                        saved_port=${tokens[idx+2]:-}
                        ((idx += 3))
                        ;;
                    ipv6)
                        saved_a6=${tokens[idx+1]:-}
                        saved_b6=${tokens[idx+2]:-}
                        ((idx += 3))
                        ;;
                    ipsec)
                        saved_ipsec=${tokens[idx+1]:-}
                        ((idx += 2))
                        ;;
                    gaming|normal)
                        saved_profile=${tokens[idx]}
                        ((idx += 1))
                        ;;
                    *) ((idx += 1)) ;;
                esac
            done
            return 0
        fi
    done < "$file"
    return 1
}

assert_unique() {
    local a_ipv4=$1 b_ipv4=$2 local_endpoint=$3 peer_endpoint=$4 entry
    local mode=$5 vni=$6 vxlan_port=$7 family=$8 a_ipv6=${9-} b_ipv6=${10-}
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4

    for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        [[ $entry != "$unit_file" ]] && read_saved_tunnel "$entry" || continue
        if [[ $a_ipv4 == "$saved_a" || $a_ipv4 == "$saved_b" || $b_ipv4 == "$saved_a" || $b_ipv4 == "$saved_b" ]]; then
            die "An inner IPv4 address is already reserved by ${entry##*/}. Choose a different tunnel number or IPv4 pair."
        fi
        if [[ -n $a_ipv6 && -n $saved_a6 && ( $a_ipv6 == "$saved_a6" || $a_ipv6 == "$saved_b6" || $b_ipv6 == "$saved_a6" || $b_ipv6 == "$saved_b6" ) ]]; then
            die "An inner IPv6 address is already reserved by ${entry##*/}. Choose a different inner IPv6 pair."
        fi
        if [[ ( $mode == vxlan || $mode == geneve ) && $saved_type == "$mode" && $vni == "$saved_vni" && $vxlan_port == "$saved_port" &&
              $family == "$(endpoint_family "$saved_local")" ]]; then
            die "${mode^^} VNI $vni and UDP port $vxlan_port are already reserved by ${entry##*/}."
        fi
        if [[ ( $mode == fou-gre || $mode == gue-ipip || $mode == l2tp ) && ( $saved_type == fou-gre || $saved_type == gue-ipip || $saved_type == l2tp ) &&
              $vxlan_port == "$saved_port" && $local_endpoint == "$saved_local" ]]; then
            die "UDP port $vxlan_port on $local_endpoint is already reserved by ${entry##*/} (${saved_type^^})."
        fi
        local mode_kind=gre
        case $mode in
            xgre|ip6xgre) mode_kind=xgre ;;
            gretap|ip6gretap) mode_kind=gretap ;;
            fou-gre) mode_kind=fou-gre ;;
            gue-ipip) mode_kind=gue-ipip ;;
            l2tp) mode_kind=l2tp ;;
            ipip|ip6tnl) mode_kind=ipip ;;
            sit) mode_kind=sit ;;
            isatap) mode_kind=isatap ;;
            erspan|ip6erspan) mode_kind=erspan ;;
            vxlan) mode_kind=vxlan ;;
            geneve) mode_kind=geneve ;;
        esac
        if [[ $mode_kind != vxlan && $mode_kind != geneve && $mode_kind != fou-gre && $mode_kind != gue-ipip && $mode_kind != l2tp &&
              $saved_type == "$mode_kind" && $local_endpoint == "$saved_local" && $peer_endpoint == "$saved_remote" ]]; then
            die "These endpoints already belong to ${entry##*/} (${saved_type^^})."
        fi
    done

    for entry in "$net_dir"/gre-tunnel "$net_dir"/gre-iran*; do
        [[ ${entry##*/} != "$interface" && -d $entry ]] && read_tunnel "${entry##*/}" || continue
        if [[ $a_ipv4 == "$tunnel_ipv4" || $a_ipv4 == "$tunnel_peer_ipv4" || $b_ipv4 == "$tunnel_ipv4" || $b_ipv4 == "$tunnel_peer_ipv4" ]]; then
            die "An inner IPv4 address is in use by ${entry##*/}. Choose a different number or IPv4 pair."
        fi
    done
}

require_systemd() {
    command -v systemctl >/dev/null && systemctl show --property=Version --value >/dev/null 2>&1 ||
        die 'This command requires a running systemd system manager.'
}

install_speed_service() (
    local peer_option=$1 fragment temp=''
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    require_running_tunnel
    fragment=$(systemctl show --property=FragmentPath --value "$speed_service" 2>/dev/null) || fragment=''
    if [[ -e $speed_unit_file || -L $speed_unit_file || -n $fragment ]]; then
        [[ -z $fragment || $fragment == "$speed_unit_file" ]] && managed_file "$speed_unit_file" ||
            die "$speed_service is managed outside this script."
    fi
    trap 'rm -f -- "$temp"' EXIT
    temp=$(mktemp "${speed_unit_file}.XXXXXX") || die 'Could not create the speed listener service.'
    cat > "$temp" <<EOF || die 'Could not write the speed listener service.'
$unit_marker
[Unit]
Description=GRE speed listener ($interface)
After=$service
BindsTo=$service
PartOf=$service

[Service]
Type=exec
ExecCondition=/bin/bash -c 'command -v iperf3 >/dev/null'
ExecStart=/bin/bash $installed_script$peer_option _speed-server
Restart=on-failure
RestartSec=2s
NoNewPrivileges=yes
IPAddressDeny=any
IPAddressAllow=$tunnel_peer_ipv4/32

[Install]
WantedBy=$service
EOF
    chmod 0644 "$temp" && mv -fT -- "$temp" "$speed_unit_file" || die 'Could not save the speed listener service.'
    systemctl daemon-reload && systemctl enable --now "$speed_service" >/dev/null 2>&1 || die 'Could not start the speed listener service.'
    printf 'Automatic speed listener enabled on %s:%s.\n' "$tunnel_ipv4" "$speed_port"
)

remove_speed_service() {
    [[ -e $speed_unit_file || -L $speed_unit_file ]] || return 0
    managed_file "$speed_unit_file" || die "$speed_service is managed outside this script."
    systemctl disable --now "$speed_service"
    rm -f -- "$speed_unit_file"
    systemctl daemon-reload
}

port_number() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

port_spec() {
    if [[ $1 == *-* ]]; then
        local start=${1%%-*} end=${1#*-}
        [[ $1 == "$start-$end" ]] && port_number "$start" && port_number "$end" && (( start < end ))
    else
        port_number "$1"
    fi
}

valid_port_rule() {
    [[ $1 == tcp || $1 == udp ]] && ipv4 "$2" && port_spec "$3" && port_spec "$4" &&
        [[ ( $3 != *-* || $3 == "$4" ) && -z $6 && ( -z $5 || $5 == paused ) ]]
}

remove_port_table() {
    local existing
    command -v nft >/dev/null || die 'Install nftables to clear active port forwards.'
    if existing=$(nft list table ip "$port_table" 2>/dev/null); then
        [[ $existing == *"comment \"$port_table_marker\""* ]] || die "$port_table is managed outside this script."
        nft delete table ip "$port_table"
    fi
}

port_batch() {
    local rules=$1 existing proto address public_port peer_port rule_state extra
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -a outgoing=()
    require_running_tunnel
    if existing=$(nft list table ip "$port_table" 2>/dev/null); then
        [[ $existing == *"comment \"$port_table_marker\""* ]] || die "$port_table is managed outside this script."
        printf 'delete table ip %s\n' "$port_table"
    fi
    printf 'create table ip %s { comment "%s"; }\n' "$port_table" "$port_table_marker"
    printf 'add chain ip %s incoming { type nat hook prerouting priority dstnat; policy accept; }\n' "$port_table"
    printf 'add chain ip %s outgoing { type nat hook postrouting priority srcnat; policy accept; }\n' "$port_table"
    while read -r proto address public_port peer_port rule_state extra; do
        valid_port_rule "$proto" "$address" "$public_port" "$peer_port" "$rule_state" "$extra" ||
            die 'Invalid saved port forwarding rule.'
        if [[ $rule_state == paused ]]; then continue; fi
        if [[ $public_port == *-* ]]; then
            printf 'add rule ip %s incoming iifname != "%s" ip daddr %s fib daddr type local %s dport %s counter dnat to %s\n' \
                "$port_table" "$interface" "$address" "$proto" "$public_port" "$tunnel_peer_ipv4"
        else
            printf 'add rule ip %s incoming iifname != "%s" ip daddr %s fib daddr type local %s dport %s counter dnat to %s:%s\n' \
                "$port_table" "$interface" "$address" "$proto" "$public_port" "$tunnel_peer_ipv4" "$peer_port"
        fi
        # Establish TCP or UDP before nft evaluates the conntrack port expression.
        outgoing+=("add rule ip $port_table outgoing oifname \"$interface\" ip daddr $tunnel_peer_ipv4 $proto dport $peer_port ct status dnat ct original ip daddr $address ct original proto-dst $public_port counter snat to $tunnel_ipv4")
    done < "$rules"
    printf '%s\n' "${outgoing[@]}"
}

apply_port_rules() {
    local rules=$ports_dir/$interface.rules batch
    if [[ ! -s $rules ]]; then
        remove_port_table
        return
    fi
    batch=$(port_batch "$rules") || return 1
    nft -f - <<< "$batch" || return 1
    auto_allow_ufw_ports || true
}

install_port_service() (
    local unit=$unit_dir/$port_service helper=$script_dir/$interface-ports.sh fragment
    local temp_unit='' temp_helper='' peer_option=''
    fragment=$(systemctl show --property=FragmentPath --value "$port_service" 2>/dev/null) || fragment=''
    if [[ -e $unit || -L $unit || -n $fragment ]]; then
        [[ -z $fragment || $fragment == "$unit" ]] && managed_file "$unit" || die "$port_service is managed outside this script."
    fi
    if [[ $peer_number != legacy ]]; then
        peer_option=" --peer $peer_number"
    fi
    trap 'rm -f -- "$temp_unit" "$temp_helper"' EXIT
    install -d -m 0755 -- "$script_dir" || die 'Could not create the service script directory.'
    temp_helper=$(mktemp "$helper.XXXXXX") || die 'Could not stage the forwarding script.'
    install -m 0644 -- "${BASH_SOURCE[0]}" "$temp_helper" || die 'Could not write the forwarding script.'
    temp_unit=$(mktemp "$unit.XXXXXX") || die 'Could not stage the forwarding service.'
    cat > "$temp_unit" <<EOF || die 'Could not write the forwarding service.'
$unit_marker
[Unit]
Description=TCP/UDP port forwarding through $interface
After=$service nftables.service
BindsTo=$service
PartOf=$service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $helper$peer_option _apply-ports
ExecReload=/bin/bash $helper$peer_option _apply-ports
ExecStop=/bin/bash $helper$peer_option _remove-ports

[Install]
WantedBy=$service
EOF
    chmod 0644 "$temp_unit" && mv -fT -- "$temp_helper" "$helper" && mv -fT -- "$temp_unit" "$unit" || die 'Could not save the forwarding service.'
)

remove_port_service() {
    local unit=$unit_dir/$port_service
    if [[ -e $unit || -L $unit ]]; then
        managed_file "$unit" || die "$port_service is managed outside this script."
        systemctl disable --now "$port_service" || return 1
    fi
    remove_port_table || return 1
    rm -f -- "$unit" "$script_dir/$interface-ports.sh" "$ports_dir/$interface.rules" || return 1
    systemctl daemon-reload
}

read_port_endpoints() {
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    if read_tunnel; then return 0; fi
    read_saved_tunnel "$unit_file" || return 1
    tunnel_local=$saved_local
    case ${saved_role,,} in
        a|kharej) tunnel_ipv4=$saved_a; tunnel_peer_ipv4=$saved_b ;;
        b|iran) tunnel_ipv4=$saved_b; tunnel_peer_ipv4=$saved_a ;;
        *) return 1 ;;
    esac
}

ports_list() {
    local rule proto address public_port peer_port rule_state number=0 table='' state link_state
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local ui_color=''
    local -a rules=()
    ui_terminal_style
    if [[ ${1-} == --snapshot ]]; then
        shift
        rules=("$@")
    elif [[ -s $ports_dir/$interface.rules ]]; then
        mapfile -t rules < "$ports_dir/$interface.rules"
    fi
    printf '\n%s\n' "$(ui_text heading "Port forwarding  /  Tunnel $peer_number")"
    if (( ${#rules[@]} == 0 )); then
        printf 'No saved rules. Choose Add ports to create one.\n'
        return 0
    fi
    read_port_endpoints || true
    if [[ -z $(ip -o link show up dev "$interface" 2>/dev/null) ]]; then
        link_state='Tunnel down'
    elif table=$(nft -n list table ip "$port_table" 2>/dev/null) &&
         [[ $table == *"comment \"$port_table_marker\""* ]]; then
        link_state='Not loaded'
    elif [[ -z $table ]] && nft list tables >/dev/null 2>&1; then
        link_state='Not loaded'
    else
        link_state='Unverified'
    fi
    printf ' %3s  %-4s %-21s %-21s %s\n' '#' 'Type' 'Listen IPv4:port' 'Peer IPv4:port' 'Status'
    for rule in "${rules[@]}"; do
        read -r proto address public_port peer_port rule_state <<< "$rule"
        state=$link_state
        if [[ $rule_state == paused ]]; then
            state=Paused
        elif [[ $state == 'Not loaded' && -n $table ]] &&
            awk -v addr="$address" -v proto="$proto" -v port="$public_port" \
                -v peer="${tunnel_peer_ipv4:-}" -v dest="$peer_port" -v local_ip="${tunnel_ipv4:-}" -v dev="$interface" '
                { $1 = $1; line = " " $0 " " }
                index(line, " ip daddr " addr " ") && index(line, " " proto " dport " port " ") &&
                    (index(line, " dnat to " peer ":" dest " ") || (index(port, "-") > 0 && index(line, " dnat to " peer " "))) { incoming = 1 }
                index(line, " oifname \"" dev "\" ") && index(line, " ct original ip daddr " addr " ") &&
                    index(line, " ct original proto-dst " port " ") && index(line, " ip daddr " peer " ") &&
                    index(line, " " proto " dport " dest " ") && index(line, " snat to " local_ip " ") { outgoing = 1 }
                END { exit !(incoming && outgoing) }
            ' <<< "$table"; then
            state=Active
        fi
        printf ' %3d  %-4s %-21s %-21s %s\n' "$((++number))" "${proto^^}" \
            "$address:$public_port" "${tunnel_peer_ipv4:-peer}:$peer_port" "$(ui_text status "$state")"
    done
}

check_port_available() {
    local protocol=$1 address=$2 port=$3 file sockets flag=t req_start req_end
    if [[ $port == *-* ]]; then
        req_start=${port%%-*} req_end=${port#*-}
    else
        req_start=$port req_end=$port
    fi
    for file in "$ports_dir"/*.rules; do
        [[ -f $file && $file != "$ports_dir/$interface.rules" ]] || continue
        if awk -v proto="$protocol" -v addr="$address" -v rs="$req_start" -v re="$req_end" '
            $1 == proto && $2 == addr {
                if (index($3, "-") > 0) { split($3, p, "-"); s = p[1] + 0; e = p[2] + 0 }
                else { s = $3 + 0; e = $3 + 0 }
                if (rs + 0 <= e && re + 0 >= s) { found = 1; exit }
            }
            END { exit !found }' "$file"; then
            die "Port $port/$protocol on $address overlaps a rule on another tunnel."
        fi
    done
    if [[ ${4-} == paused ]]; then return 0; fi
    if [[ $protocol == udp ]]; then flag=u; fi
    if [[ $port == *-* ]]; then
        sockets=$(ss -H "-ln$flag") || die 'Could not check local listeners.'
        if awk -v addr="$address" -v rs="$req_start" -v re="$req_end" '
            {
                n = split($4, parts, ":")
                p = parts[n] + 0
                if (p >= rs + 0 && p <= re + 0) {
                    host = substr($4, 1, length($4) - length(parts[n]) - 1)
                    if (host == addr || host == "0.0.0.0" || host == "*" || host == "[::]" || host == "::") {
                        found = 1; exit
                    }
                }
            }
            END { exit !found }' <<< "$sockets"; then
            die "A local service is listening inside $address:$port/$protocol. Choose a free range."
        fi
    else
        sockets=$(ss -H "-ln$flag" "sport = :$port") || die 'Could not check local listeners.'
        if awk -v addr="$address:$port" -v port=":$port" \
            '$4 == addr || $4 == "0.0.0.0" port || $4 == "*" port || $4 == "[::]" port || $4 == "::" port { found = 1 } END { exit !found }' <<< "$sockets"; then
            die "A local service is listening on $address:$port/$protocol. Choose a free port."
        fi
    fi
}

ensure_nftables_enabled() {
    command -v systemctl >/dev/null || return 0
    if systemctl list-unit-files nftables.service --no-legend 2>/dev/null | grep -q '^nftables\.service'; then
        if ! systemctl is-enabled --quiet nftables.service 2>/dev/null; then
            systemctl enable nftables.service >/dev/null 2>&1 || true
        fi
    fi
}

ufw_is_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

auto_allow_ufw_tunnel() {
    local dev=$1 mode=$2 peer_ip=$3 vxlan_port=${4-} ipsec_on=${5-false} extra_dev=${6-}
    (( EUID == 0 )) || return 0
    ufw_is_active || return 0
    if [[ ( $mode == vxlan || $mode == geneve || $mode == l2tp || $mode == fou-gre || $mode == gue-ipip ) && -n $vxlan_port ]]; then
        ufw allow in proto udp from "$peer_ip" to any port "$vxlan_port" comment 'gre-tunnel' >/dev/null 2>&1 || true
    elif [[ -n $peer_ip ]]; then
        ufw allow in from "$peer_ip" comment 'gre-tunnel' >/dev/null 2>&1 || true
    fi
    if [[ $ipsec_on == true && -n $peer_ip ]]; then
        ufw allow in proto udp from "$peer_ip" to any port 500 comment 'gre-tunnel-ipsec' >/dev/null 2>&1 || true
        ufw allow in proto udp from "$peer_ip" to any port 4500 comment 'gre-tunnel-ipsec' >/dev/null 2>&1 || true
        ufw allow in from "$peer_ip" comment 'gre-tunnel-ipsec' >/dev/null 2>&1 || true
    fi
    if [[ -n $extra_dev ]]; then
        ufw allow in on "$extra_dev" comment 'gre-tunnel' >/dev/null 2>&1 || true
        ufw route allow in on "$extra_dev" comment 'gre-tunnel' >/dev/null 2>&1 || true
        ufw route allow out on "$extra_dev" comment 'gre-tunnel' >/dev/null 2>&1 || true
    fi
    if [[ -n $dev ]]; then
        ufw allow in on "$dev" comment 'gre-tunnel' >/dev/null 2>&1 || true
        ufw route allow in on "$dev" comment 'gre-tunnel' >/dev/null 2>&1 || true
        ufw route allow out on "$dev" comment 'gre-tunnel' >/dev/null 2>&1 || true
    fi
}

auto_allow_ufw_ports() {
    local rules=$ports_dir/$interface.rules proto address public_port peer_port rule_state extra
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    (( EUID == 0 )) || return 0
    [[ -s $rules ]] || return 0
    ufw_is_active || return 0
    read_port_endpoints || return 0
    while read -r proto address public_port peer_port rule_state extra; do
        valid_port_rule "$proto" "$address" "$public_port" "$peer_port" "$rule_state" "$extra" || continue
        [[ $rule_state != paused ]] || continue
        local ufw_pub=${public_port//-/:} ufw_peer=${peer_port//-/:}
        ufw allow in proto "$proto" to "$address" port "$ufw_pub" comment 'gre-tunnel-port' >/dev/null 2>&1 || true
        if [[ -n ${tunnel_peer_ipv4:-} ]]; then
            ufw route allow in proto "$proto" to "$tunnel_peer_ipv4" port "$ufw_peer" comment 'gre-tunnel-port' >/dev/null 2>&1 || true
        fi
    done < "$rules"
}

ensure_ufw_rules() {
    (( EUID == 0 )) || return 0
    ufw_is_active || return 0
    local number extra_dev=''
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    for number in $(list_tunnels); do
        (
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            if read_saved_tunnel "$unit_file"; then
                extra_dev=''
                if [[ $saved_type == sit ]]; then extra_dev=$(sit_underlay_dev); elif [[ $saved_type == isatap ]]; then extra_dev=$(isatap_underlay_dev); fi
                auto_allow_ufw_tunnel "$interface" "$saved_type" "$saved_remote" "$saved_port" "$([[ -n ${saved_ipsec:-} ]] && printf true || printf false)" "$extra_dev"
            elif read_tunnel; then
                extra_dev=''
                if [[ $tunnel_mode == sit ]]; then extra_dev=$(sit_underlay_dev); elif [[ $tunnel_mode == isatap ]]; then extra_dev=$(isatap_underlay_dev); fi
                auto_allow_ufw_tunnel "$interface" "$tunnel_mode" "$tunnel_remote" "" false "$extra_dev"
            fi
            if [[ -s $ports_dir/$interface.rules ]]; then
                auto_allow_ufw_ports
            fi
        ) || true
    done
}

load_port_service() {
    ensure_nftables_enabled
    systemctl daemon-reload && systemctl enable "$port_service" || return 1
    if systemctl is-active --quiet "$service"; then systemctl reload-or-restart "$port_service"; fi
}

commit_port_rules() (
    local staged=$1 current=$ports_dir/$interface.rules backup='' batch
    trap 'rm -f -- "$backup"' EXIT
    backup=$(mktemp -- "$current.backup.XXXXXX") || die 'Could not stage a backup of the forwarding rules.'
    if [[ -f $current ]]; then cp -- "$current" "$backup" || return 1; fi
    if [[ -s $staged ]]; then
        if systemctl is-active --quiet "$service"; then
            batch=$(port_batch "$staged") || return 1
            nft -c -f - <<< "$batch" || die 'The firewall rejected the proposed rules.'
        fi
        install_port_service || return 1
        mv -fT -- "$staged" "$current" || die 'Could not save the forwarding rules.'
        if load_port_service; then return 0; fi
    elif remove_port_service; then
        return 0
    fi
    if [[ -s $backup ]]; then
        mv -fT -- "$backup" "$current" || die "Could not restore the previous rules. Check $current."
        install_port_service && load_port_service || die 'Previous rules restored on disk. Check the forwarding service logs.'
    else
        remove_port_service || die 'Could not restore the previous empty ruleset. Check the forwarding service logs.'
    fi
    die 'Could not apply port forwarding. Previous rules restored.'
)

port_rules_digest() {
    local result file=$1
    if [[ ! -f $file ]]; then file=/dev/null; fi
    result=$(sha256sum < "$file") || return 1
    printf '%s\n' "${result%% *}"
}

undo_port_rules() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to undo port changes.'
    local current=$ports_dir/$interface.rules undo=$ports_dir/$interface.undo staged='' snapshot='' old_view=''
    local digest answer proto address port destination state extra key tunnel_mode tunnel_local tunnel_ipv4 tunnel_peer_ipv4
    local -A current_listeners=() restored_listeners=()
    if [[ ! -s $undo ]]; then printf 'No port forwarding change to undo.\n'; return 0; fi
    trap 'rm -f -- "$snapshot" "$staged" "$old_view"' EXIT
    snapshot=$(mktemp -- "$undo.preview.XXXXXX") || return 1
    staged=$(mktemp -- "$current.undo.XXXXXX") || return 1
    old_view=$(mktemp -- "$current.preview.XXXXXX") || return 1
    cp -- "$undo" "$snapshot" || return 1
    if [[ -f $current ]]; then cp -- "$current" "$old_view" || return 1; fi
    read -r digest < "$snapshot" || return 1
    [[ $digest == "$(port_rules_digest "$old_view")" ]] || die 'Saved rules changed after the last recorded action.'
    tail -n +2 -- "$snapshot" > "$staged" || return 1
    diff -u --label 'Current rules' --label 'Rules after undo' "$old_view" "$staged" || [[ $? == 1 ]] || return 1
    read -r -p 'Undo the last port forwarding change? [y/N] ' answer || return 0
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0

    lock_changes /run/gre-tunnel-ports.lock || die 'Could not lock port forwarding settings.'
    cmp -s -- "$snapshot" "$undo" && [[ $digest == "$(port_rules_digest "$current")" ]] ||
        die 'Port forwarding changed while the preview was open. Open Undo again.'
    managed_file || die 'The tunnel boot service is missing.'
    command -v nft >/dev/null || die 'Install nftables to manage port forwarding.'
    require_systemd
    while read -r proto address port destination state extra; do
        valid_port_rule "$proto" "$address" "$port" "$destination" "$state" "$extra" || die 'Invalid saved port forwarding rule.'
        current_listeners["$proto $address $port"]=${state:-enabled}
    done < "$old_view"
    while read -r proto address port destination state extra; do
        valid_port_rule "$proto" "$address" "$port" "$destination" "$state" "$extra" || die 'Invalid rule in the undo snapshot.'
        key="$proto $address $port"
        [[ ! ${restored_listeners[$key]+x} ]] || die 'The undo snapshot contains a duplicate listener.'
        restored_listeners[$key]=1
        if [[ ${current_listeners[$key]:-} == enabled || ${current_listeners[$key]:-} == "${state:-enabled}" ]]; then continue; fi
        if [[ $state != paused ]]; then
            read_port_endpoints || die 'Could not read the selected tunnel addresses.'
            [[ $address != "$tunnel_ipv4" && -n $(ip -o -4 address show to "$address/32") ]] ||
                die 'A restored listen address is no longer available on this server.'
        fi
        check_port_available "$proto" "$address" "$port" "$state"
    done < "$staged"
    commit_port_rules "$staged" || return 1
    rm -f -- "$undo" || die 'Rules restored, but the undo snapshot could not be cleared.'
    printf 'Previous port forwarding rules restored.\n'
)

edit_ports() (
    local action=$1 selected='' saved_proto saved_address saved_port saved_peer_port old_rule_found=false
    local rule_state='' selected_extra
    shift
    case $action in
        replace|remove-selected|toggle-selected)
            selected=$1
            shift
            read -r saved_proto saved_address saved_port saved_peer_port rule_state selected_extra <<< "$selected"
            [[ -z $selected_extra && ( -z $rule_state || $rule_state == paused ) ]] || die 'Invalid saved port forwarding rule.'
            ;;
    esac
    case $action in
        remove-selected) set -- "$saved_proto" "$saved_address" "$saved_port" ;;
        toggle-selected)
            set -- "$saved_proto" "$saved_address" "$saved_port" "$saved_peer_port"
            if [[ $rule_state == paused ]]; then rule_state=''; else rule_state=paused; fi
            ;;
    esac
    if (( $# != 3 )) && { (( $# != 4 )) || [[ $action == remove* ]]; }; then
        die 'Use --help for port-add and port-remove.'
    fi
    local protocol=$1 address=$2 incoming=$3 peer_port=${4-} public_port
    local rules=$ports_dir/$interface.rules undo=$ports_dir/$interface.undo staged='' snapshot='' digest proto port line
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -a protocols public_ports
    local -A requested=()
    case $protocol in
        tcp|udp) protocols=("$protocol") ;;
        both) protocols=(tcp udp) ;;
        *) die 'Choose tcp, udp, or both.' ;;
    esac
    ipv4 "$address" && [[ $incoming =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] ||
        die 'Enter a local IPv4 address and ports or ranges (e.g. 443,8443,20000-20100).'
    IFS=, read -r -a public_ports <<< "$incoming"
    if (( $# == 4 )); then
        ((${#public_ports[@]} == 1)) && [[ ${public_ports[0]} != *-* ]] && port_number "$peer_port" ||
            die 'Specify a peer port from 1 to 65535 for a single incoming port (ranges keep 1:1 ports).'
    fi
    if [[ $action != add && ${#public_ports[@]} != 1 ]]; then
        die 'Select one incoming port or range to edit or remove.'
    fi
    for port in "${public_ports[@]}"; do
        port_spec "$port" || die 'Enter valid ports (1-65535) or ranges (START-END with START < END).'
        [[ -z ${requested[$port]+x} ]] || die "Port $port appears more than once."
        requested[$port]=1
    done
    lock_changes /run/gre-tunnel-ports.lock || die 'Could not lock port forwarding settings.'
    command -v nft >/dev/null || die 'Install nftables to manage port forwarding.'
    managed_file || die 'Install the selected tunnel as a boot service first.'
    require_systemd
    if [[ $action != remove* && ( $action != toggle-selected || $rule_state != paused ) ]]; then
        read_port_endpoints || die 'Could not read the selected tunnel addresses.'
        [[ $address != "$tunnel_ipv4" && -n $(ip -o -4 address show to "$address/32") ]] ||
            die 'Use an IPv4 address assigned to this server outside the selected tunnel.'
        for proto in "${protocols[@]}"; do
            for port in "${public_ports[@]}"; do
                check_port_available "$proto" "$address" "$port"
            done
        done
    elif [[ ! -s $rules ]]; then
        die 'No port forwards are saved for this tunnel.'
    fi

    install -d -m 0755 -- "$ports_dir" || die 'Could not create the forwarding rules directory.'
    trap 'rm -f -- "$staged" "$snapshot"' EXIT
    staged=$(mktemp "$rules.XXXXXX") || die 'Could not stage the forwarding rules.'
    if [[ -f $rules ]]; then
        while IFS= read -r line; do
            if [[ -n $selected && $line == "$selected" ]]; then
                old_rule_found=true
                if [[ $action == toggle-selected ]]; then
                    printf '%s %s %s %s%s\n' "$protocol" "$address" "$incoming" "$peer_port" "${rule_state:+ $rule_state}" ||
                        die 'Could not stage the forwarding rules.'
                fi
                continue
            fi
            read -r saved_proto saved_address saved_port saved_peer_port <<< "$line"
            if [[ $saved_address == "$address" && ( $protocol == both || $saved_proto == "$protocol" ) &&
                  -n ${requested[${saved_port:-0}]+x} ]]; then
                if [[ $action == replace ]]; then
                    die "Port $saved_port/$saved_proto on $address already has a rule."
                fi
                if [[ -z $selected ]]; then
                    old_rule_found=true
                    continue
                fi
            fi
            printf '%s\n' "$line" || die 'Could not stage the forwarding rules.'
        done < "$rules" > "$staged" || die 'Could not stage the forwarding rules.'
    fi
    if [[ $action != add && $old_rule_found == false ]]; then
        die 'The selected rule is missing or changed. Refresh the list and try again.'
    fi
    if [[ $action == add || $action == replace ]]; then
        for proto in "${protocols[@]}"; do
            for public_port in "${public_ports[@]}"; do
                printf '%s %s %s %s%s\n' "$proto" "$address" "$public_port" "${peer_port:-$public_port}" "${rule_state:+ $rule_state}" ||
                    die 'Could not stage the forwarding rules.'
            done
        done >> "$staged" || die 'Could not stage the forwarding rules.'
    fi
    if cmp -s -- "$rules" "$staged"; then printf 'No port forwarding settings changed.\n'; return 0; fi
    [[ ! -e $undo || ( -f $undo && ! -L $undo ) ]] || die 'The undo destination is not a regular file.'
    snapshot=$(mktemp -- "$undo.XXXXXX") || die 'Could not stage the undo snapshot.'
    digest=$(port_rules_digest "$staged") || return 1
    {
        printf '%s\n' "$digest"
        if [[ -f $rules ]]; then cat -- "$rules"; fi
    } > "$snapshot" || die 'Could not save the undo snapshot.'
    commit_port_rules "$staged" || return 1
    mv -fT -- "$snapshot" "$undo" || die 'Rules changed, but the undo snapshot could not be saved.'
    if [[ $action == toggle-selected ]]; then
        if [[ $rule_state == paused ]]; then printf 'Port rule paused.\n'; else printf 'Port rule resumed.\n'; fi
    elif [[ $action == remove* ]]; then
        printf 'Port forward removed.\n'
    else
        printf 'Port forwarding saved.\n'
    fi
)

prompt_port_rule() {
    local action=$1 selected=${2-} protocol address public_port peer_port addresses
    local default_protocol=both default_address='' default_port='' default_peer_port='' rule_state
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    if [[ $action == replace ]]; then
        read -r default_protocol default_address default_port default_peer_port rule_state <<< "$selected"
    elif read_port_endpoints && ipv4 "$tunnel_local"; then
        default_address=$tunnel_local
    else
        addresses=$(host_addresses -4)
        default_address=${addresses%%,*}
    fi
    read -r -p "Protocol (tcp/udp/both) [$default_protocol]: " protocol || return 0
    read -r -p "Listen IPv4${default_address:+ [$default_address]}: " address || return 0
    if [[ $action == replace ]]; then
        read -r -p "Incoming port or range [$default_port]: " public_port || return 0
    else
        read -r -p 'Incoming port(s) or range (e.g. 443,8443,20000-20100): ' public_port || return 0
    fi
    public_port=${public_port:-$default_port}
    local -a args=("${protocol:-$default_protocol}" "${address:-$default_address}" "$public_port")
    if [[ $public_port != *,* && $public_port != *-* && -n $public_port ]]; then
        default_peer_port=${default_peer_port:-$public_port}
        read -r -p "Port on the peer [$default_peer_port]: " peer_port || return 0
        args+=("${peer_port:-$default_peer_port}")
    fi
    if [[ $action == replace ]]; then
        edit_ports replace "$selected" "${args[@]}"
    else
        edit_ports add "${args[@]}"
    fi
}

offer_port_forwarding() {
    local answer
    read -r -p 'Forward TCP/UDP ports to the tunnel peer? [y/N] ' answer || return 0
    case ${answer,,} in
        y|yes) prompt_port_rule add ;;
        *) return 0 ;;
    esac
}

ports_menu() {
    if [[ ! -t 0 ]]; then
        ports_list
        return
    fi
    local choice number rule answer verb proto address public_port peer_port rule_state ui_selected_key=''
    local -a rules
    while true; do
        rules=()
        if [[ -s $ports_dir/$interface.rules ]]; then
            mapfile -t rules < "$ports_dir/$interface.rules"
        fi
        ports_list --snapshot "${rules[@]}"
        ui_menu_select 'Port forwarding options' \
            '1:Add ports' \
            '2:Edit by number' \
            '3:Remove by number' \
            '4:Refresh' \
            '5:Pause / resume by number' \
            '6:Undo last rule change' \
            '0:Back' || return 0
        choice=$ui_selected_key
        case $choice in
            0) return 0 ;;
            1) prompt_port_rule add || true ;;
            2|3|5)
                if (( ${#rules[@]} == 0 )); then
                    printf 'Add a port forward first.\n'
                    continue
                fi
                read -r -p 'Rule number (Enter to cancel): ' number || return 0
                if [[ -z $number ]]; then continue; fi
                if [[ ! $number =~ ^[1-9][0-9]{0,5}$ ]] || (( number > ${#rules[@]} )); then
                    printf 'Choose a rule from the list.\n'
                    continue
                fi
                rule=${rules[number-1]}
                case $choice in
                    2) prompt_port_rule replace "$rule" || true ;;
                    3)
                        read -r -p "Remove rule $number? [y/N] " answer || return 0
                        if [[ ${answer,,} == y || ${answer,,} == yes ]]; then
                            edit_ports remove-selected "$rule" || true
                        fi
                        ;;
                    5)
                        read -r proto address public_port peer_port rule_state <<< "$rule"
                        verb=Pause
                        if [[ $rule_state == paused ]]; then verb=Resume; fi
                        read -r -p "$verb rule $number (${proto^^} $address:$public_port)? [y/N] " answer || return 0
                        if [[ ${answer,,} == y || ${answer,,} == yes ]]; then
                            edit_ports toggle-selected "$rule" || true
                        fi
                        ;;
                esac
                ;;
            4) ;;
            6) undo_port_rules || true ;;
            *) printf 'Choose an option from the menu.\n' ;;
        esac
    done
}

install_service() (
    local ask_ports=false
    if [[ ${1-} == --offer-ports ]]; then
        ask_ports=true
        shift
    fi
    lock_changes /run/gre-tunnel-service.lock
    require_systemd
    local fragment script_tmp='' unit_tmp='' peer_option='' speed_ready=true up_out=''
    local ui_color='' edge mode_label extra_info='' mtu_live='' speed_status='Not installed (install iperf3)'
    local ping_ok=false ping_out='' ping_ms='' ping_status='Waiting for peer' erspan_k=100
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local rtt_pattern='=[[:space:]]*[0-9.]+/([0-9.]+)/'

    ui_terminal_style
    fragment=$(systemctl show --property=FragmentPath --value "$service" 2>/dev/null) || fragment=''
    if [[ -e $unit_file || -L $unit_file || -n $fragment ]]; then
        [[ -z $fragment || $fragment == "$unit_file" ]] && managed_file || die "$service is managed outside this script."
    fi

    if (( $# == 3 )); then
        set -- "$@" "$default_a" "$default_b"
    fi
    if [[ $peer_number != legacy ]]; then
        peer_option=" --peer $peer_number"
        erspan_k=$((100 + peer_number))
    fi
    # Reuse the normal setup path to validate the arguments and create the live tunnel.
    if ! up_out=$(up "$@" 2>&1); then
        printf '%s\n' "$up_out" >&2
        return 1
    fi

    trap 'rm -f -- "$script_tmp" "$unit_tmp"' EXIT
    install -d -m 0755 -- "${installed_script%/*}"
    script_tmp=$(mktemp "${installed_script}.XXXXXX")
    install -m 0644 -- "${BASH_SOURCE[0]}" "$script_tmp"
    unit_tmp=$(mktemp "${unit_file}.XXXXXX")
    # up validates each argument as an IP address or role before it reaches ExecStart.
    cat > "$unit_tmp" <<EOF
$unit_marker
[Unit]
Description=Point-to-point tunnel ($interface)
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $installed_script$peer_option up $*
ExecStop=/bin/bash $installed_script$peer_option _remove-interface
Restart=on-failure
RestartSec=15s

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$unit_tmp"
    mv -fT -- "$script_tmp" "$installed_script"
    mv -fT -- "$unit_tmp" "$unit_file"
    systemctl daemon-reload
    systemctl enable --now "$service" >/dev/null 2>&1 || die "Could not enable or start $service."

    read_tunnel || true
    read_saved_tunnel "$unit_file" || true
    mtu_live=$(link_mtu "$interface" 2>/dev/null || printf '%s' "${saved_mtu:-auto}")

    if command -v iperf3 >/dev/null; then
        if install_speed_service "$peer_option" >/dev/null 2>&1; then
            speed_status="Ready (${tunnel_ipv4:-${saved_a:-$default_a}}:$speed_port)"
        else
            speed_status='Needs attention'
            speed_ready=false
        fi
    else
        remove_speed_service >/dev/null 2>&1 || true
    fi
    ensure_auto_defaults >/dev/null 2>&1 || true

    # Quick connectivity probe (clean single-line status instead of verbose ping dump)
    if [[ -n ${tunnel_peer_ipv4:-} ]] && command -v ping >/dev/null; then
        if ping_out=$(LC_ALL=C ping -n -q -4 -I "$interface" -c 2 -W 1 "$tunnel_peer_ipv4" 2>/dev/null); then
            ping_ok=true
            if [[ $ping_out =~ $rtt_pattern ]]; then
                ping_ms="${BASH_REMATCH[1]} ms"
                ping_status="Connected ($ping_ms)"
            else
                ping_status='Connected'
            fi
        fi
    fi

    case ${tunnel_mode:-${saved_type:-gre}} in
        vxlan)
            mode_label='VXLAN'
            extra_info="VNI ${saved_vni:-$default_vni}, UDP ${saved_port:-$default_vxlan_port}"
            ;;
        geneve)
            mode_label='GENEVE'
            extra_info="VNI ${saved_vni:-$default_geneve_vni}, UDP ${saved_port:-$default_geneve_port}"
            ;;
        gretap|ip6gretap)
            mode_label='GRETAP'
            extra_info="key $erspan_k, L2-over-GRE"
            ;;
        l2tp)
            mode_label='L2TP'
            extra_info="UDP ${saved_port:-$default_l2tp_port}, id $erspan_k"
            ;;
        xgre|ip6xgre)
            mode_label='XGRE'
            extra_info="key $erspan_k, ttl 255, nopmtudisc"
            ;;
        fou-gre)
            mode_label='FOU-GRE'
            extra_info="UDP ${saved_port:-$default_fou_port}, key $erspan_k"
            ;;
        gue-ipip)
            mode_label='GUE-IPIP'
            extra_info="UDP ${saved_port:-$default_gue_port}"
            ;;
        ipip|ip6tnl) mode_label='IPIP' ;;
        sit)
            mode_label='SIT'
            extra_info="underlay $(sit_underlay_dev), proto 41"
            ;;
        isatap)
            mode_label='ISATAP'
            extra_info="underlay $(isatap_underlay_dev), proto 41"
            ;;
        erspan|ip6erspan)
            mode_label='ERSPAN'
            extra_info="key $erspan_k, v1"
            ;;
        *) mode_label='GRE' ;;
    esac
    if [[ -n ${saved_ipsec:-} ]]; then
        mode_label+='+IPsec'
    fi

    edge=$(ui_text heading '|')
    printf '\n  %s\n' "$(ui_text heading "+-- Tunnel #$peer_number Setup Complete --------------------")"
    printf '  %s  %-13s %s%s\n' "$edge" 'Mode' "$(ui_text mode "$mode_label")" "${extra_info:+ $(ui_text muted "($extra_info)")}"
    printf '  %s  %-13s %s -> %s\n' "$edge" 'Endpoints' "${tunnel_local:-${saved_local:-}}" "${tunnel_remote:-${saved_remote:-}}"
    printf '  %s  %-13s %s -> %s\n' "$edge" 'Tunnel IPv4' "${tunnel_ipv4:-${saved_a:-$default_a}}" "${tunnel_peer_ipv4:-${saved_b:-$default_b}}"
    if [[ -n ${saved_a6:-} && -n ${saved_b6:-} ]]; then
        case ${saved_role,,} in
            a|kharej) printf '  %s  %-13s %s -> %s\n' "$edge" 'Tunnel IPv6' "$saved_a6" "$saved_b6" ;;
            *) printf '  %s  %-13s %s -> %s\n' "$edge" 'Tunnel IPv6' "$saved_b6" "$saved_a6" ;;
        esac
    fi
    if [[ ${saved_profile:-normal} == gaming ]]; then
        printf '  %s  %-13s %s\n' "$edge" 'Profile' "$(ui_text good 'Gaming (fq_codel + safe MTU)')"
    else
        printf '  %s  %-13s %s\n' "$edge" 'Profile' 'Normal'
    fi
    printf '  %s  %-13s %s bytes %s\n' "$edge" 'MTU' "$mtu_live" "$(ui_text muted "(${saved_mtu:-auto})")"
    printf '  %s  %-13s %s %s\n' "$edge" 'Boot service' "$(ui_text good 'Enabled')" "$(ui_text muted "($service)")"
    if [[ $speed_ready == true && $speed_status == Ready* ]]; then
        printf '  %s  %-13s %s\n' "$edge" 'Speed test' "$(ui_text good "$speed_status")"
    else
        printf '  %s  %-13s %s\n' "$edge" 'Speed test' "$(ui_text down "$speed_status")"
    fi
    if [[ $ping_ok == true ]]; then
        printf '  %s  %-13s %s\n' "$edge" 'Ping' "$(ui_text good "$ping_status")"
    else
        printf '  %s  %-13s %s\n' "$edge" 'Ping' "$(ui_text down "$ping_status")"
    fi
    printf '  %s\n' "$(ui_text heading '+---------------------------------------------------')"

    peer_setup_preview || true

    if [[ $ping_ok == true && $ask_ports == true && -t 0 ]]; then
        printf '\n'
        offer_port_forwarding
    fi
    [[ $speed_ready == true ]]
)

manage_service() {
    lock_changes /run/gre-tunnel-service.lock || die 'Could not lock tunnel service changes.'
    managed_file || die 'Set up the boot service before using start or restart.'
    require_systemd
    check_traffic_limit || return 1
    systemctl "$1" "$service" || return 1
    systemctl is-active --quiet "$service" || die 'The tunnel service did not start.'
    printf '%s is active.\n' "$service"
    if [[ ${2-} == --offer-ports && -t 0 ]] && (test_tunnel); then
        offer_port_forwarding
    fi
}

service_logs() {
    managed_file || die 'Set up the boot service before viewing logs.'
    journalctl --unit="$service" --unit="$speed_service" --lines=35 --no-pager
}

valid_tunnel_name() {
    local LC_ALL=C pattern='^[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,23}$'
    [[ $1 =~ $pattern && $1 != *' ' ]]
}

tunnel_name() {
    local name
    if IFS= read -r name 2>/dev/null < "$names_dir/$1.name" && valid_tunnel_name "$name"; then
        printf '%s' "$name"
    fi
}

valid_server_name() {
    local LC_ALL=C pattern='^[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,31}$'
    [[ $1 =~ $pattern && $1 != *' ' ]]
}

server_display_name() {
    local name=''
    if [[ -r $server_name_file ]] && IFS= read -r name < "$server_name_file" && valid_server_name "$name"; then
        printf '%s' "$name"
    else
        printf '%s' "${HOSTNAME:-$(hostname 2>/dev/null || printf 'server')}"
    fi
}

rename_server() (
    (( EUID == 0 )) || die 'Run with sudo to rename this server.'
    local new_name=${*-} current staged=''
    current=$(server_display_name)
    if [[ -z $new_name ]]; then
        [[ -t 0 ]] || die 'Usage: sudo bash gre-tunnel.sh rename-server NEW_NAME (or / to reset)'
        printf '
Current server name: %s (hostname: %s)
' "$current" "${HOSTNAME:-Unknown}"
        read -r -p 'New server name (up to 32 chars, / resets to hostname): ' new_name || return 0
        [[ -n $new_name ]] || return 0
    fi
    if [[ $new_name == / || ${new_name,,} == reset ]]; then
        rm -f -- "$server_name_file"
        printf 'Server name reset to default hostname (%s).
' "${HOSTNAME:-$(hostname 2>/dev/null || printf 'server')}"
        return 0
    fi
    valid_server_name "$new_name" || die 'Use 1-32 letters, numbers, spaces, . _ or - (start with letter/number, no trailing space).'
    install -d -m 0755 -- "${server_name_file%/*}" || die 'Could not create /etc/gre-tunnel.'
    trap 'rm -f -- "$staged"' EXIT
    staged=$(mktemp -- "${server_name_file}.XXXXXX") || die 'Could not stage server name.'
    printf '%s
' "$new_name" > "$staged" && chmod 0644 "$staged" && mv -fT -- "$staged" "$server_name_file" || die 'Could not save server name.'
    printf 'Server renamed to: %s
' "$new_name"
)

rename_tunnel() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to name tunnels.'
    local name current staged='' file=$names_dir/$interface.name
    current=$(tunnel_name "$interface")
    printf '\nCurrent name: %s\n' "${current:-None}"
    read -r -p 'New name (up to 24 letters, numbers, spaces, . _ or -; / clears it): ' name || return 0
    [[ -n $name ]] || return 0
    [[ $name == / ]] || valid_tunnel_name "$name" || die 'Start the name with a letter or number and omit trailing spaces.'
    lock_changes /run/gre-tunnel-service.lock
    tunnel_info >/dev/null || die 'This tunnel no longer exists.'
    if [[ $name == / ]]; then
        rm -f -- "$file" || return 1
        printf 'Tunnel name cleared.\n'
        return
    fi
    install -d -m 0755 -- "$names_dir" || return 1
    trap 'rm -f -- "$staged"' EXIT
    staged=$(mktemp -- "$file.XXXXXX") || return 1
    printf '%s\n' "$name" > "$staged" && chmod 0644 "$staged" && mv -fT -- "$staged" "$file" || return 1
    printf 'Tunnel name saved.\n'
)

peer_setup_preview() {
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec='' saved_profile='normal' peer_role
    local ui_color='' cmd_str=''
    local -a command=(sudo bash gre-tunnel.sh)
    ui_terminal_style

    read_saved_tunnel "$unit_file" || die 'Install the tunnel as a boot service to preview the other end.'
    case ${saved_role,,} in
        a|kharej) peer_role=b ;;
        b|iran) peer_role=a ;;
        *) die 'The saved tunnel has an unknown server role.' ;;
    esac
    if [[ $peer_number != legacy ]]; then command+=(--peer "$peer_number"); fi
    command+=(install "$peer_role" "$saved_remote" "$saved_local" "$saved_a" "$saved_b" "$saved_mtu")
    if [[ $saved_type == vxlan || $saved_type == geneve ]]; then command+=("$saved_type" "$saved_vni" "$saved_port"); elif [[ $saved_type == fou-gre || $saved_type == gue-ipip || $saved_type == l2tp ]]; then command+=("$saved_type" "$saved_port"); elif [[ $saved_type == xgre || $saved_type == gretap || $saved_type == ipip || $saved_type == sit || $saved_type == isatap || $saved_type == erspan ]]; then command+=("$saved_type"); fi
    if [[ -n $saved_a6 && -n $saved_b6 ]]; then command+=(ipv6 "$saved_a6" "$saved_b6"); fi
    if [[ -n ${saved_ipsec:-} ]]; then command+=(ipsec "$saved_ipsec"); fi
    if [[ ${saved_profile:-normal} == gaming ]]; then command+=(gaming); fi
    printf -v cmd_str '%q ' "${command[@]}"
    cmd_str=${cmd_str% }
    printf '\n  %s %s\n' "$(ui_text heading 'Peer setup command')" "$(ui_text muted '(run on the other server):')"
    printf '  %s\n\n' "$(ui_text good "$cmd_str")"
}

edit_tunnel() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to edit tunnels.'
    require_systemd
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local staged='' backup='' rollback=false port_active=false speed_active=false index value answer fragment
    local -a labels=('Local endpoint' 'Peer endpoint' 'Kharej tunnel IPv4' 'Iran tunnel IPv4' 'MTU' 'Tunnel type (gre/xgre/fou-gre/gue-ipip/vxlan/geneve/gretap/l2tp/ipip/sit/isatap/erspan)')
    local -a settings args old_args
    local original

    original=$(cat -- "$unit_file" 2>/dev/null) || die 'Install the tunnel as a boot service before editing it.'
    read_saved_tunnel "$unit_file" || die 'Could not read the saved tunnel settings.'
    settings=("$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" "$saved_type")
    old_args=("$saved_role" "${settings[@]:0:5}")
    if [[ $saved_type == vxlan || $saved_type == geneve ]]; then old_args+=("$saved_type" "$saved_vni" "$saved_port"); elif [[ $saved_type == fou-gre || $saved_type == gue-ipip || $saved_type == l2tp ]]; then old_args+=("$saved_type" "$saved_port"); elif [[ $saved_type == xgre || $saved_type == gretap || $saved_type == ipip || $saved_type == sit || $saved_type == isatap || $saved_type == erspan ]]; then old_args+=("$saved_type"); fi
    if [[ -n $saved_a6 && -n $saved_b6 ]]; then old_args+=(ipv6 "$saved_a6" "$saved_b6"); fi
    if [[ -n ${saved_ipsec:-} ]]; then old_args+=(ipsec "$saved_ipsec"); fi
    if [[ ${saved_profile:-normal} == gaming ]]; then old_args+=(gaming); fi
    printf '\nEdit tunnel #%s\nPress Enter to keep a value. The tunnel will restart when you apply changes.\n' "$peer_number"
    for index in "${!labels[@]}"; do
        read -r -p "${labels[index]} [${settings[index]}]: " value || return 0
        settings[index]=${value:-${settings[index]}}
    done
    args=("$saved_role" "${settings[@]:0:5}")
    case ${settings[5],,} in
        gre) ;;
        xgre|gretap|ipip|sit|isatap|erspan) args+=("${settings[5],,}") ;;
        fou-gre|gue-ipip|l2tp)
            local def_fp=$default_fou_port ed_port
            if [[ ${settings[5],,} == gue-ipip ]]; then def_fp=$default_gue_port
            elif [[ ${settings[5],,} == l2tp ]]; then def_fp=$default_l2tp_port; fi
            ed_port=${saved_port:-$def_fp}
            read -r -p "${settings[5]^^} UDP port [$ed_port] (or 'r' for random): " value || return 0
            if [[ ${value,,} == r || ${value,,} == random ]]; then
                value=$(random_vxlan_port)
                printf 'Selected clean random UDP port: %s\n' "$value"
            fi
            args+=("${settings[5],,}" "${value:-$ed_port}")
            ;;
        vxlan|geneve)
            local ed_t=${settings[5],,} def_v=$default_vni def_p=$default_vxlan_port ed_vni ed_port
            if [[ $ed_t == geneve ]]; then def_v=$default_geneve_vni def_p=$default_geneve_port; fi
            ed_vni=${saved_vni:-$def_v}
            ed_port=${saved_port:-$def_p}
            read -r -p "${ed_t^^} VNI [$ed_vni] (or 'r' for random): " value || return 0
            if [[ ${value,,} == r || ${value,,} == random ]]; then
                local rand_vni rand_port
                rand_vni=$(random_vxlan_vni)
                rand_port=$(random_vxlan_port)
                printf 'Selected clean random %s: VNI %s, UDP port %s\n' "${ed_t^^}" "$rand_vni" "$rand_port"
                args+=("$ed_t" "$rand_vni" "$rand_port")
            else
                args+=("$ed_t" "${value:-$ed_vni}")
                read -r -p "${ed_t^^} UDP port [$ed_port] (or 'r' for random): " value || return 0
                if [[ ${value,,} == r || ${value,,} == random ]]; then
                    value=$(random_vxlan_port)
                    printf 'Selected clean random UDP port: %s\n' "$value"
                fi
                args+=("${value:-$ed_port}")
            fi
            ;;
        *) die 'Choose GRE, XGRE, FOU-GRE, GUE-IPIP, VXLAN, GENEVE, GRETAP, L2TP, IPIP, SIT, ISATAP, or ERSPAN.' ;;
    esac
    local new_a6=$saved_a6 new_b6=$saved_b6
    read -r -p "Inner IPv6 for Kharej [${saved_a6:-none}] (/ clears): " value || return 0
    if [[ $value == / ]]; then
        new_a6='' new_b6=''
    elif [[ -n $value ]]; then
        new_a6=$value
        read -r -p "Inner IPv6 for Iran [${saved_b6:-$default_b6}]: " value || return 0
        new_b6=${value:-${saved_b6:-$default_b6}}
    elif [[ -n $saved_a6 ]]; then
        read -r -p "Inner IPv6 for Iran [$saved_b6]: " value || return 0
        new_b6=${value:-$saved_b6}
    fi
    if [[ -n $new_a6 && -n $new_b6 ]]; then
        args+=(ipv6 "$new_a6" "$new_b6")
    fi
    local new_ipsec=${saved_ipsec:-}
    read -r -p "IPsec PSK [${saved_ipsec:-off}] (/ disables, r generates): " value || return 0
    if [[ $value == / ]]; then
        new_ipsec=''
    elif [[ ${value,,} == r || ${value,,} == random ]]; then
        new_ipsec=$(generate_ipsec_psk)
        printf 'Generated IPsec PSK: %s\n' "$new_ipsec"
    elif [[ -n $value ]]; then
        new_ipsec=$value
    fi
    if [[ -n $new_ipsec ]]; then
        valid_ipsec_psk "$new_ipsec" || die 'IPsec PSK must be 8-64 characters (letters, numbers, . _ : @ + = / -).'
        args+=(ipsec "$new_ipsec")
    fi
    local new_profile=${saved_profile:-normal}
    read -r -p "Profile (gaming/normal) [$new_profile]: " value || return 0
    new_profile=${value:-$new_profile}
    case ${new_profile,,} in
        gaming) args+=(gaming) ;;
        normal) ;;
        *) die 'Choose gaming or normal.' ;;
    esac
    if [[ ${args[*]} == "${old_args[*]}" ]]; then printf 'No settings changed.\n'; return 0; fi
    printf 'Apply from a connection that works independently of this tunnel.\n'
    printf 'The new settings are kept only if the peer replies after restart.\n'
    read -r -p 'Apply changes? [y/N] ' answer || return 0
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0

    lock_changes /run/gre-tunnel-service.lock
    lock_changes /run/gre-tunnel-ports.lock
    managed_file && [[ $(<"$unit_file") == "$original" ]] || die 'Saved settings changed while editing. Reopen the editor.'
    fragment=$(systemctl show --property=FragmentPath --value "$service") || return 1
    [[ $fragment == "$unit_file" ]] || die 'The service is loaded from a different path.'
    systemctl is-active --quiet "$service" || die 'Start the tunnel before applying an edit.'
    check_traffic_limit || return 1
    (up --check "${args[@]}") || return 1
    if systemctl is-active --quiet "$port_service"; then port_active=true; fi
    if systemctl is-active --quiet "$speed_service"; then speed_active=true; fi

    trap '
        if [[ $rollback == true ]]; then
            systemctl stop "$service" || true
            if cp -p -- "$backup" "$staged" && mv -fT -- "$staged" "$unit_file" &&
                systemctl daemon-reload && systemctl restart "$service" &&
                { [[ $port_active == false ]] || systemctl start "$port_service"; } &&
                { [[ $speed_active == false ]] || systemctl start "$speed_service"; }; then
                printf "Previous tunnel settings restored and service restarted.\n" >&2
            else
                printf "Could not complete rollback. Previous settings are in %s\n" "$backup" >&2
                backup=""
            fi
        fi
        rm -f -- "$staged" "$backup"
    ' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    staged=$(mktemp -- "$unit_file.edit.XXXXXX") || return 1
    backup=$(mktemp -- "$unit_file.rollback.XXXXXX") || return 1
    cp -p -- "$unit_file" "$backup" || return 1
    awk -v settings="${args[*]}" '
        /^ExecStart=.* up / {
            sub(/ up .*/, " up " settings)
            replaced++
        }
        { print }
        END { if (replaced != 1) exit 1 }
    ' "$backup" > "$staged" && chmod --reference="$backup" "$staged" || die 'Could not stage the tunnel configuration.'
    rollback=true
    mv -fT -- "$staged" "$unit_file" || return 1
    systemctl daemon-reload && systemctl restart "$service" &&
        { [[ $port_active == false ]] || systemctl start "$port_service"; } &&
        { [[ $speed_active == false ]] || systemctl start "$speed_service"; } &&
        test_tunnel || die 'The updated tunnel did not pass validation.'
    rollback=false
    printf 'Tunnel settings saved.\n'
)

switch_tunnel_mode() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to switch tunnel mode.'
    require_systemd
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local target_type target_desc staged='' backup='' script_tmp='' script_backup=''
    local rollback=false was_active=false port_active=false speed_active=false
    local answer fragment original
    local -a args=()

    original=$(cat -- "$unit_file" 2>/dev/null) || die 'Install the tunnel as a boot service before switching mode.'
    read_saved_tunnel "$unit_file" || die 'Could not read the saved tunnel settings.'
    local req_mode='' auto_yes=false m ui_selected_index=0
    local -a alt_modes=() alt_labels=()
    for answer in "$@"; do
        case ${answer,,} in
            --yes) auto_yes=true ;;
            gre|xgre|fou-gre|gue-ipip|vxlan|geneve|gretap|l2tp|ipip|sit|isatap|erspan) req_mode=${answer,,} ;;
        esac
    done
    if [[ -n $req_mode ]]; then
        [[ $req_mode != "$saved_type" ]] || { printf 'Tunnel #%s is already %s.\n' "$peer_number" "${saved_type^^}"; return 0; }
        target_type=$req_mode
    elif [[ -t 0 && $auto_yes == false ]]; then
        for m in gre xgre fou-gre gue-ipip vxlan geneve gretap l2tp ipip sit isatap erspan; do
            [[ $m != "$saved_type" ]] || continue
            alt_modes+=("$m")
            case $m in
                gre)      alt_labels+=('GRE      (Standard IPv4/IPv6, 24B overhead)') ;;
                xgre)     alt_labels+=('XGRE     (Keyed GRE, ttl 255, tos inherit, nopmtudisc, ignore-df)') ;;
                fou-gre)  alt_labels+=("FOU-GRE  (GRE-over-UDP port $default_fou_port, fast kernel UDP bypass)") ;;
                gue-ipip) alt_labels+=("GUE-IPIP (IPIP-over-UDP port $default_gue_port, lightest kernel UDP)") ;;
                vxlan)    alt_labels+=("VXLAN    (UDP port $default_vxlan_port, L2-over-UDP)") ;;
                geneve)   alt_labels+=("GENEVE   (Azumi GENEVE UDP port $default_geneve_port, L2-over-UDP)") ;;
                gretap)   alt_labels+=('GRETAP   (Azumi GRETAP / IP6GRETAP L2-over-GRE)') ;;
                l2tp)     alt_labels+=("L2TP     (Azumi L2TPv3 Ethernet over UDP port $default_l2tp_port)") ;;
                ipip)     alt_labels+=('IPIP     (Azumi IPIP / IP6IP6, 20B overhead, ttl 255)') ;;
                sit)      alt_labels+=('SIT      (Azumi 6to4 proto 41 + IPv4-over-IPv6, 60B)') ;;
                isatap)   alt_labels+=('ISATAP   (Azumi ISATAP proto 41 + IPv4-over-IPv6, 60B)') ;;
                erspan)   alt_labels+=('ERSPAN   (Azumi ERSPAN / IP6ERSPAN L2-over-GRE)') ;;
            esac
        done
        if ! ui_arrow_select "Switch tunnel #$peer_number (current: ${saved_type^^})" 0 "${alt_labels[@]}"; then
            return 0
        fi
        target_type=${alt_modes[ui_selected_index]}
    elif [[ $saved_type == vxlan ]]; then
        target_type=gre
    else
        target_type=vxlan
    fi

    case $target_type in
        gre)
            target_desc='GRE'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu")
            ;;
        xgre)
            target_desc='XGRE (keyed GRE, ttl 255, tos inherit, nopmtudisc)'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" xgre)
            ;;
        fou-gre)
            target_desc="FOU-GRE (GRE-over-UDP port $default_fou_port)"
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" fou-gre "$default_fou_port")
            ;;
        gue-ipip)
            target_desc="GUE-IPIP (IPIP-over-UDP port $default_gue_port)"
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" gue-ipip "$default_gue_port")
            ;;
        ipip)
            target_desc='IPIP (Azumi core, 20B overhead)'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" ipip)
            ;;
        sit)
            target_desc='SIT (6to4 proto 41 + IPv4-over-IPv6)'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" sit)
            ;;
        erspan)
            target_desc='ERSPAN / IP6ERSPAN (L2-over-GRE)'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" erspan)
            ;;
        vxlan)
            target_desc="VXLAN (default VNI $default_vni, UDP port $default_vxlan_port)"
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" vxlan "$default_vni" "$default_vxlan_port")
            ;;
        geneve)
            target_desc="GENEVE (default VNI $default_geneve_vni, UDP port $default_geneve_port)"
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" geneve "$default_geneve_vni" "$default_geneve_port")
            ;;
        gretap)
            target_desc='GRETAP / IP6GRETAP (L2 Ethernet-over-GRE)'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" gretap)
            ;;
        l2tp)
            target_desc="L2TPv3 (Ethernet over UDP port $default_l2tp_port)"
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" l2tp "$default_l2tp_port")
            ;;
        isatap)
            target_desc='ISATAP (proto 41 + IPv4-over-IPv6)'
            args=("$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" isatap)
            ;;
    esac
    if [[ -n $saved_a6 && -n $saved_b6 ]]; then
        if [[ ( $target_type == ipip || $target_type == gue-ipip ) && $(endpoint_family "$saved_local" 2>/dev/null || true) == -4 ]]; then
            printf 'Note: Dropping inner IPv6 because %s carries IPv4 inner traffic only.\n' "${target_type^^}" 
        else
            args+=(ipv6 "$saved_a6" "$saved_b6")
        fi
    fi
    if [[ -n ${saved_ipsec:-} ]]; then
        args+=(ipsec "$saved_ipsec")
    fi
    if [[ ${saved_profile:-normal} == gaming ]]; then
        args+=(gaming)
    fi

    printf '\nSwitch tunnel #%s: %s -> %s\n' "$peer_number" "${saved_type^^}" "$target_desc"
    if [[ $target_type == vxlan || $target_type == geneve || $target_type == l2tp || $target_type == fou-gre || $target_type == gue-ipip ]]; then
        local sw_udp=$default_vxlan_port
        if [[ $target_type == fou-gre ]]; then sw_udp=$default_fou_port
        elif [[ $target_type == gue-ipip ]]; then sw_udp=$default_gue_port
        elif [[ $target_type == geneve ]]; then sw_udp=$default_geneve_port
        elif [[ $target_type == l2tp ]]; then sw_udp=$default_l2tp_port; fi
        printf 'Allow UDP port %s from %s in your firewall on both servers (auto-allowed if UFW is active).\n' "$sw_udp" "$saved_remote"
    fi
    printf 'Remember to switch the other server to %s as well.\n' "${target_type^^}"
    if [[ -t 0 && $auto_yes == false ]]; then
        read -r -p 'Switch tunnel mode now? [y/N] ' answer || return 0
        [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
    fi

    lock_changes /run/gre-tunnel-service.lock
    lock_changes /run/gre-tunnel-ports.lock
    managed_file && [[ $(<"$unit_file") == "$original" ]] || die 'Saved settings changed while switching mode. Try again.'
    fragment=$(systemctl show --property=FragmentPath --value "$service") || return 1
    [[ $fragment == "$unit_file" ]] || die 'The service is loaded from a different path.'
    if systemctl is-active --quiet "$service"; then was_active=true; fi
    if systemctl is-active --quiet "$port_service"; then port_active=true; fi
    if systemctl is-active --quiet "$speed_service"; then speed_active=true; fi
    if [[ $was_active == true ]]; then
        check_traffic_limit || return 1
    fi
    (up --check "${args[@]}") || return 1

    trap '
        if [[ $rollback == true ]]; then
            systemctl stop "$service" 2>/dev/null || true
            (remove_interface) >/dev/null 2>&1 || true
            if [[ -n $script_backup && -f $script_backup ]]; then
                mv -fT -- "$script_backup" "$installed_script" 2>/dev/null || true
            fi
            if cp -p -- "$backup" "$staged" && mv -fT -- "$staged" "$unit_file" &&
                systemctl daemon-reload &&
                { [[ $was_active == false ]] || systemctl start "$service"; } &&
                { [[ $port_active == false ]] || systemctl start "$port_service"; } &&
                { [[ $speed_active == false ]] || systemctl start "$speed_service"; }; then
                printf "Previous tunnel mode restored.\n" >&2
            else
                printf "Could not complete rollback. Previous settings are in %s\n" "$backup" >&2
                backup=""
            fi
        fi
        rm -f -- "$staged" "$backup" "$script_tmp" "$script_backup"
    ' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    staged=$(mktemp -- "$unit_file.switch.XXXXXX") || return 1
    backup=$(mktemp -- "$unit_file.rollback.XXXXXX") || return 1
    cp -p -- "$unit_file" "$backup" || return 1
    awk -v settings="${args[*]}" '
        /^ExecStart=.* up / {
            sub(/ up .*/, " up " settings)
            replaced++
        }
        { print }
        END { if (replaced != 1) exit 1 }
    ' "$backup" > "$staged" && chmod --reference="$backup" "$staged" || die 'Could not stage the tunnel mode change.'

    install -d -m 0755 -- "${installed_script%/*}" || die 'Could not create the service script directory.'
    if [[ -f $installed_script ]]; then
        script_backup=$(mktemp -- "${installed_script}.rollback.XXXXXX") || return 1
        cp -p -- "$installed_script" "$script_backup" || return 1
    fi
    script_tmp=$(mktemp -- "${installed_script}.XXXXXX") || return 1
    install -m 0644 -- "${BASH_SOURCE[0]}" "$script_tmp" || die 'Could not stage the updated tunnel helper script.'

    rollback=true
    if [[ $was_active == true ]]; then
        systemctl stop "$service" || true
    fi
    (remove_interface) >/dev/null 2>&1 || true
    mv -fT -- "$script_tmp" "$installed_script" || return 1
    mv -fT -- "$staged" "$unit_file" || return 1
    if [[ $was_active == true ]]; then
        if ! { systemctl daemon-reload && systemctl start "$service" &&
            { [[ $port_active == false ]] || systemctl start "$port_service"; } &&
            { [[ $speed_active == false ]] || systemctl start "$speed_service"; }; }; then
            if command -v journalctl >/dev/null; then
                printf '\nRecent service log:\n' >&2
                journalctl --unit="$service" --lines=10 --no-pager >&2 || true
            fi
            die "Could not start tunnel #$peer_number in ${target_type^^} mode."
        fi
    else
        systemctl daemon-reload || die 'Could not reload systemd.'
    fi
    rollback=false
    printf 'Tunnel #%s switched to %s.\n' "$peer_number" "$target_desc"
    printf 'Run the same switch on the other server (or use Tunnel controls -> 14 Peer setup preview).\n'
)

down() {
    lock_changes /run/gre-tunnel-service.lock
    if managed_file; then
        require_systemd
        systemctl stop "$service"
    fi
    remove_interface
}

uninstall_service() {
    lock_changes /run/gre-tunnel-service.lock
    lock_changes /run/gre-tunnel-ports.lock || die 'Could not lock port forwarding settings.'
    if [[ -e $unit_file || -L $unit_file ]]; then
        managed_file || die "$service is managed outside this script."
    fi
    if [[ -e $unit_dir/$port_service || -L $unit_dir/$port_service || -e $ports_dir/$interface.rules ]]; then
        require_systemd
        remove_port_service || die 'Could not remove the forwarding service.'
    fi
    if [[ -e $speed_unit_file || -L $speed_unit_file ]]; then
        require_systemd
        remove_speed_service
    fi
    if [[ ! -e $unit_file && ! -L $unit_file ]]; then
        remove_interface
        rm -f -- "$names_dir/$interface.name" "$ports_dir/$interface.undo"
        clear_tunnel_traffic || printf 'Could not clear saved traffic totals.\n' >&2
        remove_traffic_limit_guard || printf 'Could not remove the traffic limit startup check.\n' >&2
        printf 'No boot service was installed for %s.\n' "$interface"
        return
    fi
    require_systemd
    systemctl disable --now "$service"
    remove_interface
    remove_ipsec_tunnel >/dev/null 2>&1 || true
    rm -f -- "$unit_file" "$installed_script" "$names_dir/$interface.name" "$ports_dir/$interface.undo"
    clear_tunnel_traffic || printf 'Could not clear saved traffic totals.\n' >&2
    remove_traffic_limit_guard || printf 'Could not remove the traffic limit startup check.\n' >&2
    systemctl daemon-reload
    printf '%s was removed.\n' "$service"
}

upgrade_saved_tunnels() {
    local file number found=false result=0
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local -a files=("$unit_file") args=()
    if [[ $peer_number == legacy ]]; then
        files+=("$unit_dir"/gre-tunnel-iran*.service)
    fi
    for file in "${files[@]}"; do
        read_saved_tunnel "$file" || continue
        args=()
        if [[ $file != "$unit_dir/gre-tunnel.service" ]]; then
            number=${file##*iran}
            number=${number%.service}
            valid_peer_number "$number" || continue
            args=(--peer "$number")
        fi
        found=true
        args+=(install "$saved_role" "$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu")
        if [[ $saved_type == vxlan || $saved_type == geneve ]]; then
            args+=("$saved_type" "$saved_vni" "$saved_port")
        elif [[ $saved_type == fou-gre || $saved_type == gue-ipip || $saved_type == l2tp ]]; then
            args+=("$saved_type" "$saved_port")
        elif [[ $saved_type == xgre || $saved_type == gretap || $saved_type == ipip || $saved_type == sit || $saved_type == isatap || $saved_type == erspan ]]; then
            args+=("$saved_type")
        fi
        if [[ -n $saved_a6 && -n $saved_b6 ]]; then
            args+=(ipv6 "$saved_a6" "$saved_b6")
        fi
        if [[ -n ${saved_ipsec:-} ]]; then
            args+=(ipsec "$saved_ipsec")
        fi
        if [[ ${saved_profile:-normal} == gaming ]]; then
            args+=(gaming)
        fi
        "$BASH" "${BASH_SOURCE[0]}" "${args[@]}" || result=1
    done
    [[ $found == true ]] || die 'No saved tunnels to upgrade.'
    return "$result"
}


configure() {
    local action=$1
    shift
    if (( $# <= 1 )); then
        (( EUID == 0 )) || die 'Run this command with sudo.'
        [[ -t 0 ]] || die 'Use explicit arguments in a non-interactive shell. See --help.'
        local role=${1-} local_name peer_name local_endpoint peer_endpoint family detected candidates a_ipv4 b_ipv4 type vni port use_ipv6 a_ipv6='' b_ipv6='' ipsec_psk=''
        local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
        local ui_selected_index=0 default_type_idx=0 default_ipsec_idx=0 default_v6_idx=0
        local -a type_keys=(gre xgre fou-gre gue-ipip vxlan geneve gretap l2tp ipip sit isatap erspan)
        local -a type_labels=(
            'GRE      - Standard IPv4/IPv6 tunnel (24B overhead)'
            'XGRE     - Keyed GRE (ttl 255, tos inherit, nopmtudisc, ignore-df)'
            'FOU-GRE  - GRE-over-UDP (fast kernel UDP, bypasses proto-47 blocks)'
            'GUE-IPIP - IPIP-over-UDP (lightest kernel UDP, IPv4-only)'
            'VXLAN    - Azumi VXLAN L2-over-UDP (custom VNI + UDP port)'
            'GENEVE   - Azumi GENEVE L2-over-UDP (VNI + UDP port 6081)'
            'GRETAP   - Azumi GRETAP / IP6GRETAP L2 Ethernet-over-GRE'
            'L2TP     - Azumi L2TPv3 Ethernet-over-UDP (UDP port 5000)'
            'IPIP     - Azumi IPIP / IP6IP6 (20B overhead, ttl 255)'
            'SIT      - Azumi 6to4 / SIT proto 41 + IPv4-over-IPv6 (60B)'
            'ISATAP   - Azumi ISATAP proto 41 + IPv4-over-IPv6 (60B)'
            'ERSPAN   - Azumi ERSPAN / IP6ERSPAN L2-over-GRE tunnel'
        )
        if ! read_saved_tunnel "$unit_file"; then
            saved_a=$default_a saved_b=$default_b saved_mtu=auto saved_type=gre saved_vni='' saved_port='' saved_a6='' saved_b6='' saved_ipsec=''
        fi
        if [[ -z $role ]]; then
            if ! ui_arrow_select 'Select this server role' 0 'Kharej (Role A)' 'Iran (Role B)'; then
                return 0
            fi
            if (( ui_selected_index == 0 )); then role=a; else role=b; fi
        fi
        case ${role,,} in
            a|kharej) local_name=Kharej; peer_name=Iran ;;
            b|iran) local_name=Iran; peer_name=Kharej ;;
            *) die 'Use role a (Kharej) or b (Iran).' ;;
        esac
        printf '\nConfigure %s -> %s (tunnel #%s)\n' "$local_name" "$peer_name" "$peer_number"
        local tunnel_profile=normal default_prof_idx=1
        if [[ ${saved_profile:-normal} == gaming ]]; then default_prof_idx=0; fi
        if ! ui_arrow_select 'Select tunnel usage mode' "$default_prof_idx" \
            '1) Gaming  - Low-latency profile (fq_codel anti-bufferbloat + safe gaming MTU)' \
            '2) Normal  - Standard throughput profile (auto MTU)'; then
            return 0
        fi
        if (( ui_selected_index == 0 )); then tunnel_profile=gaming; else tunnel_profile=normal; fi
        case ${saved_type,,} in
            gre) default_type_idx=0 ;;
            xgre) default_type_idx=1 ;;
            fou-gre) default_type_idx=2 ;;
            gue-ipip) default_type_idx=3 ;;
            vxlan) default_type_idx=4 ;;
            geneve) default_type_idx=5 ;;
            gretap) default_type_idx=6 ;;
            l2tp) default_type_idx=7 ;;
            ipip) default_type_idx=8 ;;
            sit) default_type_idx=9 ;;
            isatap) default_type_idx=10 ;;
            erspan) default_type_idx=11 ;;
        esac
        if ! ui_arrow_select 'Choose tunnel mode' "$default_type_idx" "${type_labels[@]}"; then
            return 0
        fi
        type=${type_keys[ui_selected_index]}
        case $type in
            gre|xgre|gretap|ipip|sit|isatap|erspan) ;;
            fou-gre|gue-ipip|l2tp)
                local def_p=$default_fou_port
                if [[ $type == gue-ipip ]]; then def_p=$default_gue_port
                elif [[ $type == l2tp ]]; then def_p=$default_l2tp_port; fi
                saved_port=${saved_port:-$def_p}
                read -r -p "${type^^} UDP port [$saved_port] (or 'r' for random): " port
                if [[ ${port,,} == r || ${port,,} == random ]]; then
                    port=$(random_vxlan_port)
                    printf 'Selected clean random UDP port: %s (use this on the peer).\n' "$port"
                else
                    port=${port:-$saved_port}
                fi
                port_number "$port" || die 'Enter a UDP port from 1 to 65535.'
                ;;
            vxlan|geneve)
                local def_v=$default_vni def_p=$default_vxlan_port
                if [[ $type == geneve ]]; then def_v=$default_geneve_vni def_p=$default_geneve_port; fi
                saved_vni=${saved_vni:-$def_v}
                saved_port=${saved_port:-$def_p}
                read -r -p "${type^^} VNI [$saved_vni] (or 'r' for clean random VNI + port): " vni
                if [[ ${vni,,} == r || ${vni,,} == random ]]; then
                    vni=$(random_vxlan_vni)
                    port=$(random_vxlan_port)
                    printf 'Selected clean random %s: VNI %s, UDP port %s (use these on the peer).\n' "${type^^}" "$vni" "$port"
                else
                    vni=${vni:-$saved_vni}
                    read -r -p "${type^^} UDP port [$saved_port] (or 'r' for random): " port
                    if [[ ${port,,} == r || ${port,,} == random ]]; then
                        port=$(random_vxlan_port)
                        printf 'Selected clean random UDP port: %s\n' "$port"
                    else
                        port=${port:-$saved_port}
                    fi
                fi
                validate_vxlan "$vni" "$port"
                ;;
        esac
        if [[ -n $saved_ipsec ]]; then default_ipsec_idx=1; fi
        if ! ui_arrow_select 'IPsec encryption (strongSwan IKEv2)' "$default_ipsec_idx"             'No IPsec - Plain tunnel (fastest)'             'Enable IPsec - Encrypt tunnel with strongSwan PSK'; then
            return 0
        fi
        if (( ui_selected_index == 1 )); then
            if [[ -z $saved_ipsec ]]; then
                saved_ipsec=$(generate_ipsec_psk)
            fi
            read -r -p "IPsec pre-shared key (same on both servers) [$saved_ipsec]: " ipsec_psk
            ipsec_psk=${ipsec_psk:-$saved_ipsec}
            valid_ipsec_psk "$ipsec_psk" || die 'IPsec PSK must be 8-64 characters (letters, numbers, . _ : @ + = / -).'
        fi
        read -r -p "$peer_name endpoint IPv4 or IPv6: " peer_endpoint
        family=$(endpoint_family "$peer_endpoint") || die 'Enter the peer endpoint as an IPv4 or IPv6 address.'
        if [[ ( $type == sit || $type == isatap || $type == fou-gre || $type == gue-ipip ) && $family != -4 ]]; then
            die "${type^^} requires IPv4 server endpoints."
        fi
        if detected=$(detect_endpoint "$family" "$peer_endpoint"); then
            printf 'Detected %s endpoint IP: %s\n' "$local_name" "$detected"
            read -r -p "$local_name endpoint IP [$detected]: " local_endpoint
            local_endpoint=${local_endpoint:-$detected}
        else
            candidates=$(host_addresses "$family")
            printf 'Could not detect a source IP for that peer.\nAssigned addresses in this family: %s\n' "${candidates:-None}"
            read -r -p "$local_name endpoint IP: " local_endpoint
        fi
        read -r -p "Inner IPv4 for Kharej [$saved_a]: " a_ipv4
        read -r -p "Inner IPv4 for Iran [$saved_b]: " b_ipv4
        if [[ $type == sit || $type == isatap ]]; then
            use_ipv6=y
        elif [[ ( $type == ipip || $type == gue-ipip ) && $family == -4 ]]; then
            use_ipv6=n
        else
            if [[ -n $saved_a6 && -n $saved_b6 ]]; then default_v6_idx=1; fi
            if ! ui_arrow_select 'Private IPv6 inside the tunnel' "$default_v6_idx"                 'IPv4 only'                 'Enable private IPv6 alongside IPv4'; then
                return 0
            fi
            if (( ui_selected_index == 1 )); then use_ipv6=y; else use_ipv6=n; fi
        fi
        if [[ ${use_ipv6,,} == y || ${use_ipv6,,} == yes ]]; then
            saved_a6=${saved_a6:-$default_a6}
            saved_b6=${saved_b6:-$default_b6}
            read -r -p "Inner IPv6 for Kharej [$saved_a6]: " a_ipv6
            read -r -p "Inner IPv6 for Iran [$saved_b6]: " b_ipv6
            a_ipv6=${a_ipv6:-$saved_a6}
            b_ipv6=${b_ipv6:-$saved_b6}
            ipv6_addr "$a_ipv6" && ipv6_addr "$b_ipv6" && [[ $a_ipv6 != "$b_ipv6" ]] ||
                die 'Enter two different valid IPv6 addresses without a prefix.'
        fi
        set -- "$role" "$local_endpoint" "$peer_endpoint" "${a_ipv4:-$saved_a}" "${b_ipv4:-$saved_b}" "$saved_mtu"
        if [[ $type == vxlan || $type == geneve ]]; then
            set -- "$@" "$type" "$vni" "$port"
        elif [[ $type == fou-gre || $type == gue-ipip || $type == l2tp ]]; then
            set -- "$@" "$type" "$port"
        elif [[ $type == xgre || $type == gretap || $type == ipip || $type == sit || $type == isatap || $type == erspan ]]; then
            set -- "$@" "$type"
        fi
        if [[ -n $a_ipv6 && -n $b_ipv6 ]]; then
            set -- "$@" ipv6 "$a_ipv6" "$b_ipv6"
        fi
        if [[ -n $ipsec_psk ]]; then
            set -- "$@" ipsec "$ipsec_psk"
        fi
        if [[ $tunnel_profile == gaming ]]; then
            set -- "$@" gaming
        fi
        set -- --offer-ports "$@"
    fi
    "$action" "$@"
}

tunnel_info() {
    local boot_state='Manual' tunnel_state=Disconnected has_saved=false
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec='' saved_profile='normal'

    if read_saved_tunnel "$unit_file"; then
        has_saved=true
        boot_state=$(systemctl is-enabled "$service" 2>/dev/null) || boot_state=${boot_state:-Unknown}
    fi
    if read_tunnel; then
        if [[ -n $(ip -o link show up dev "$interface" 2>/dev/null) ]]; then
            tunnel_state=Connected
        fi
    elif [[ $has_saved == true ]]; then
        tunnel_mode=$saved_type
        tunnel_local=$saved_local
        tunnel_remote=$saved_remote
        case ${saved_role,,} in
            a|kharej) tunnel_ipv4=$saved_a; tunnel_peer_ipv4=$saved_b ;;
            *) tunnel_ipv4=$saved_b; tunnel_peer_ipv4=$saved_a ;;
        esac
    else
        return 1
    fi
    case $tunnel_mode in
        vxlan) tunnel_mode=VXLAN ;;
        geneve) tunnel_mode=GENEVE ;;
        gretap|ip6gretap) tunnel_mode=GRETAP ;;
        l2tp) tunnel_mode=L2TP ;;
        xgre|ip6xgre) tunnel_mode=XGRE ;;
        fou-gre) tunnel_mode=FOU-GRE ;;
        gue-ipip) tunnel_mode=GUE-IPIP ;;
        ipip|ip6tnl) tunnel_mode=IPIP ;;
        sit) tunnel_mode=SIT ;;
        isatap) tunnel_mode=ISATAP ;;
        erspan|ip6erspan) tunnel_mode=ERSPAN ;;
        *) tunnel_mode=GRE ;;
    esac
    if [[ -n ${saved_ipsec:-} ]]; then
        tunnel_mode+="+IPsec"
    fi
    printf '%s %s %s %s %s %s %s %s\n' "$peer_number" "$tunnel_state" "$boot_state" "$tunnel_local" "$tunnel_remote" "$tunnel_ipv4" "$tunnel_peer_ipv4" "$tunnel_mode"
}

list_tunnels() {
    local file number tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -A numbers=()
    if managed_file "$unit_dir/gre-tunnel.service" || read_tunnel gre-tunnel; then
        printf 'legacy\n'
    fi
    for file in "$unit_dir"/gre-tunnel-iran*.service "$net_dir"/gre-iran*; do
        [[ -e $file ]] || continue
        number=${file##*iran}
        number=${number%.service}
        if valid_peer_number "$number" && { managed_file "$file" || read_tunnel "gre-iran$number"; }; then
            numbers[$number]=1
        fi
    done
    if (( ${#numbers[@]} > 0 )); then
        printf '%s\n' "${!numbers[@]}" | sort -n
    fi
}

# GRE Tunnel traffic collector
read_traffic_state() {
    local path=$1 index
    IFS=' ' read -r -a traffic_state < "$path" || return 1
    [[ ( ${#traffic_state[@]} == 9 || ${#traffic_state[@]} == 11 ) && ${traffic_state[0]} =~ ^[a-f0-9-]+$ &&
        ${traffic_state[2]} =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    if (( ${#traffic_state[@]} == 9 )); then traffic_state+=("${traffic_state[7]}" "${traffic_state[8]}"); fi
    for index in 1 3 4 5 6 7 8 9 10; do
        [[ ${traffic_state[index]} =~ ^(0|[1-9][0-9]{0,17})$ ]] || return 1
    done
}

record_tunnel_traffic() (
    local device=$1 boot=$2 day=$3 path=$net_dir/$1 file=$traffic_dir/$1
    local ifindex current_ifindex rx tx rx_delta=0 tx_delta=0 day_rx=0 day_tx=0 month_rx=0 month_tx=0 total_rx=0 total_tx=0 stage=''
    local -a traffic_state=()
    IFS= read -r ifindex < "$path/ifindex" &&
        IFS= read -r rx < "$path/statistics/rx_bytes" && IFS= read -r tx < "$path/statistics/tx_bytes" &&
        IFS= read -r current_ifindex < "$path/ifindex" || return 1
    [[ $ifindex == "$current_ifindex" && $ifindex =~ ^[1-9][0-9]*$ &&
        $rx =~ ^(0|[1-9][0-9]{0,17})$ && $tx =~ ^(0|[1-9][0-9]{0,17})$ ]] || return 1
    if [[ -f $file ]] && read_traffic_state "$file"; then
        if [[ $boot == "${traffic_state[0]}" && $ifindex == "${traffic_state[1]}" && $day == "${traffic_state[2]}" &&
            $rx == "${traffic_state[3]}" && $tx == "${traffic_state[4]}" ]]; then return 0; fi
        rx_delta=$rx tx_delta=$tx
        if [[ $boot == "${traffic_state[0]}" && $ifindex == "${traffic_state[1]}" ]]; then
            if (( rx >= traffic_state[3] )); then rx_delta=$((rx - traffic_state[3])); fi
            if (( tx >= traffic_state[4] )); then tx_delta=$((tx - traffic_state[4])); fi
        fi
        if [[ $day == "${traffic_state[2]}" ]]; then day_rx=${traffic_state[5]} day_tx=${traffic_state[6]}; fi
        if [[ ${day%-*} == "${traffic_state[2]%-*}" ]]; then month_rx=${traffic_state[7]} month_tx=${traffic_state[8]}; fi
        total_rx=${traffic_state[9]} total_tx=${traffic_state[10]}
    fi
    trap 'rm -f -- "$stage"' EXIT
    stage=$(mktemp -- "$file.XXXXXX") || return 1
    printf '%s %s %s %s %s %s %s %s %s %s %s\n' "$boot" "$ifindex" "$day" "$rx" "$tx" \
        "$((day_rx + rx_delta))" "$((day_tx + tx_delta))" "$((month_rx + rx_delta))" "$((month_tx + tx_delta))" \
        "$((total_rx + rx_delta))" "$((total_tx + tx_delta))" > "$stage" &&
        chmod 0644 "$stage" && mv -fT -- "$stage" "$file"
)

collect_tunnel_counters() (
    lock_changes /run/gre-tunnel-traffic.lock || return 1
    install -d -m 0755 -- "$traffic_dir" || return 1
    local day boot path device result=0
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    IFS= read -r boot < /proc/sys/kernel/random/boot_id || return 1
    printf -v day '%(%F)T' -1
    for path in "$net_dir"/gre-tunnel "$net_dir"/gre-iran*; do
        [[ -d $path ]] || continue
        device=${path##*/}
        [[ $device == gre-tunnel ]] || valid_peer_number "${device#gre-iran}" || continue
        read_tunnel "$device" || continue
        if ! record_tunnel_traffic "$device" "$boot" "$day" 2>/dev/null; then
            printf 'Could not sample %s.\n' "$device" >&2
            result=1
        fi
    done
    return "$result"
)

sample_tunnel_traffic() {
    local file device result=0
    auto_fix_ip_if_needed || true
    collect_tunnel_counters || result=1
    for file in "$traffic_dir"/*.limit; do
        [[ -f $file ]] || continue
        device=${file##*/}
        device=${device%.limit}
        (
            if [[ $device != gre-tunnel ]]; then
                [[ $device == gre-iran* ]] && valid_peer_number "${device#gre-iran}" || return 0
                select_peer "${device#gre-iran}"
            fi
            enforce_traffic_limit
        ) || result=1
    done
    return "$result"
}

clear_tunnel_traffic() (
    if [[ -d $traffic_dir ]]; then
        lock_changes /run/gre-tunnel-traffic.lock || return 1
        rm -f -- "$traffic_dir/$interface" "$traffic_dir/$interface.limit" \
            "$traffic_dir/$interface.daily-display" "$traffic_dir/$interface.monthly-display"
    fi
)

install_traffic_collector() (
    lock_changes /run/gre-tunnel-traffic-setup.lock || return 1
    require_systemd
    local helper=$script_dir/traffic.sh stage='' helper_stage='' file
    for file in "$unit_dir/$traffic_unit" "$unit_dir/$traffic_timer"; do
        [[ ! -e $file && ! -L $file ]] || managed_file "$file" || die "Traffic collector cannot replace $file."
    done
    if [[ -e $helper || -L $helper ]]; then
        [[ -f $helper && ! -L $helper ]] && grep -Fxq '# GRE Tunnel traffic collector' "$helper" ||
            die "Traffic collector cannot replace $helper."
    fi
    if cmp -s -- "${BASH_SOURCE[0]}" "$helper" && managed_file "$unit_dir/$traffic_unit" &&
        managed_file "$unit_dir/$traffic_timer" && grep -Fxq 'OnUnitActiveSec=10s' "$unit_dir/$traffic_timer" &&
        systemctl is-enabled --quiet "$traffic_timer" &&
        systemctl is-active --quiet "$traffic_timer"; then return 0; fi
    trap '
        rm -f -- "$helper_stage"
        if [[ -n $stage ]]; then rm -f -- "$stage/$traffic_unit" "$stage/$traffic_timer"; rmdir -- "$stage"; fi
    ' EXIT
    install -d -m 0755 -- "$script_dir" || return 1
    stage=$(mktemp -d -- "$unit_dir/.traffic.XXXXXX") || return 1
    helper_stage=$(mktemp -- "$helper.XXXXXX") || return 1
    install -m 0644 -- "${BASH_SOURCE[0]}" "$helper_stage" || return 1
    cat > "$stage/$traffic_unit" <<EOF || return 1
$unit_marker
[Unit]
Description=Record GRE Tunnel interface traffic totals
[Service]
Type=oneshot
ExecStart=/bin/bash $helper _sample-traffic
EOF
    cat > "$stage/$traffic_timer" <<EOF || return 1
$unit_marker
[Unit]
Description=Sample GRE Tunnel traffic every ten seconds
[Timer]
OnActiveSec=1s
OnUnitActiveSec=10s
AccuracySec=1s
[Install]
WantedBy=timers.target
EOF
    chmod 0644 "$stage/$traffic_unit" "$stage/$traffic_timer" &&
        mv -fT -- "$helper_stage" "$helper" &&
        mv -fT -- "$stage/$traffic_unit" "$unit_dir/$traffic_unit" &&
        mv -fT -- "$stage/$traffic_timer" "$unit_dir/$traffic_timer" &&
        systemctl daemon-reload && systemctl enable "$traffic_timer" && systemctl restart "$traffic_timer"
)

read_traffic_limit() {
    local file=$traffic_dir/$1.limit
    IFS=' ' read -r -a traffic_limit < "$file" || return 1
    [[ ${#traffic_limit[@]} == 6 &&
        ${traffic_limit[0]} =~ ^(daily|monthly|manual)$ && ${traffic_limit[1]} =~ ^(both|rx|tx)$ &&
        ${traffic_limit[2]} =~ ^[1-9][0-9]{0,17}$ && ${traffic_limit[3]} =~ ^(none|manual|[0-9]{4}-[0-9]{2}(-[0-9]{2})?)$ &&
        ${traffic_limit[4]} =~ ^(0|[1-9][0-9]{0,17})$ && ${traffic_limit[5]} =~ ^(0|[1-9][0-9]{0,17})$ ]]
}

traffic_period_totals() {
    local file=$traffic_dir/$1 period=$2 today epoch rx=0 tx=0
    local -a traffic_state=()
    printf -v today '%(%F)T' -1
    if [[ -f $file ]]; then read_traffic_state "$file" 2>/dev/null || return 1; fi
    case $period in
        daily)
            epoch=$today
            if [[ ${traffic_state[2]:-} == "$today" ]]; then rx=${traffic_state[5]} tx=${traffic_state[6]}; fi
            ;;
        monthly)
            epoch=${today%-*}
            local sampled_day=${traffic_state[2]:-}
            if [[ ${sampled_day%-*} == "$epoch" ]]; then rx=${traffic_state[7]} tx=${traffic_state[8]}; fi
            ;;
        manual) epoch=manual; rx=${traffic_state[9]:-0}; tx=${traffic_state[10]:-0} ;;
    esac
    printf '%s %s %s\n' "$epoch" "$rx" "$tx"
}

traffic_limit_usage() {
    local totals epoch rx tx
    totals=$(traffic_period_totals "$1" "${traffic_limit[0]}") || return 1
    read -r epoch rx tx <<< "$totals"
    if [[ $epoch == "${traffic_limit[3]}" ]]; then
        rx=$((rx > traffic_limit[4] ? rx - traffic_limit[4] : 0))
        tx=$((tx > traffic_limit[5] ? tx - traffic_limit[5] : 0))
    fi
    case ${traffic_limit[1]} in
        rx) printf '%s\n' "$rx" ;;
        tx) printf '%s\n' "$tx" ;;
        both) printf '%s\n' "$((rx + tx))" ;;
    esac
}

check_traffic_limit() {
    local -a traffic_limit=()
    local used
    [[ -e $traffic_dir/$interface.limit ]] || return 0
    if ! read_traffic_limit "$interface" || ! used=$(traffic_limit_usage "$interface"); then
        printf 'Start blocked because the saved traffic limit or counters could not be read.\n' >&2
        return 1
    fi
    if (( used >= traffic_limit[2] )); then
        printf 'Traffic limit reached for %s. Raise, reset, or remove the limit before starting it.\n' "$interface" >&2
        return 1
    fi
}

stop_at_traffic_limit() {
    local -a traffic_limit=()
    local used tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    [[ -f $traffic_dir/$interface.limit ]] || return 0
    read_traffic_limit "$interface" && used=$(traffic_limit_usage "$interface") || return 1
    (( used >= traffic_limit[2] )) || return 0
    if systemctl is-active --quiet "$service"; then
        systemctl stop "$service" || return 1
    elif read_tunnel; then
        remove_interface || return 1
    else
        return 0
    fi
    printf 'Stopped %s at its traffic limit.\n' "$interface"
}

enforce_traffic_limit() (
    if check_traffic_limit 2>/dev/null; then return 0; fi
    lock_changes /run/gre-tunnel-service.lock || return 1
    lock_changes /run/gre-tunnel-traffic.lock || return 1
    stop_at_traffic_limit || die "Could not enforce the traffic limit for $interface."
)

install_traffic_limit_guard() (
    local file=$unit_dir/$service.d/90-gre-traffic-limit.conf stage='' peer_option=''
    if [[ -e $file || -L $file ]]; then
        managed_file "$file" || die "Traffic limits cannot replace $file."
    fi
    if [[ $peer_number != legacy ]]; then peer_option=" --peer $peer_number"; fi
    install -d -m 0755 -- "${file%/*}" || return 1
    stage=$(mktemp -- "$file.XXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    cat > "$stage" <<EOF || return 1
$unit_marker
[Service]
ExecCondition=/bin/bash $script_dir/traffic.sh$peer_option _check-traffic-limit
EOF
    chmod 0644 "$stage" && mv -fT -- "$stage" "$file" && systemctl daemon-reload
)

remove_traffic_limit_guard() {
    local file=$unit_dir/$service.d/90-gre-traffic-limit.conf
    if managed_file "$file"; then rm -f -- "$file" && systemctl daemon-reload; fi
}

refresh_selected_traffic() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4 boot day
    if ! read_tunnel; then return 0; fi
    IFS= read -r boot < /proc/sys/kernel/random/boot_id || return 1
    printf -v day '%(%F)T' -1
    record_tunnel_traffic "$interface" "$boot" "$day"
}

change_traffic_limit() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to manage traffic limits.'
    local action=$1 file=$traffic_dir/$interface.limit original='' period=monthly direction=both limit=''
    local value default_gib answer totals epoch rx tx base_epoch=none base_rx=0 base_tx=0 stage=''
    local -a traffic_limit=()
    if [[ -f $file ]]; then
        original=$(<"$file")
        if read_traffic_limit "$interface"; then
            period=${traffic_limit[0]} direction=${traffic_limit[1]} limit=${traffic_limit[2]}
            base_epoch=${traffic_limit[3]} base_rx=${traffic_limit[4]} base_tx=${traffic_limit[5]}
        elif [[ $action == reset ]]; then
            die 'The saved traffic limit is invalid. Edit or remove it first.'
        fi
    elif [[ $action != set ]]; then
        printf 'No traffic limit is set.\n'
        return 0
    fi
    case $action in
        set)
            read -r -p "Period (daily/monthly/manual) [$period]: " value || return 0
            period=${value:-$period}
            [[ $period =~ ^(daily|monthly|manual)$ ]] || die 'Choose daily, monthly, or manual.'
            read -r -p "Count traffic (both/rx/tx) [$direction]: " value || return 0
            direction=${value:-$direction}
            [[ $direction =~ ^(both|rx|tx)$ ]] || die 'Choose both, rx, or tx.'
            default_gib=''
            if [[ -n $limit ]]; then default_gib=$(LC_ALL=C awk -v bytes="$limit" 'BEGIN { printf "%.3f", bytes / 1073741824 }'); fi
            read -r -p "Limit in GiB${default_gib:+ [$default_gib]}: " value || return 0
            if [[ -n $value ]]; then
                [[ $value =~ ^(0|[1-9][0-9]{0,5})(\.[0-9]{1,3})?$ ]] || die 'Enter a limit in GiB up to 999999.999, with up to three decimal places.'
                limit=$(LC_ALL=C awk -v gib="$value" 'BEGIN { printf "%.0f", gib * 1073741824 }') || return 1
            fi
            [[ $limit =~ ^[1-9][0-9]*$ ]] || die 'Enter a limit greater than zero.'
            printf 'The tunnel stops when sampled usage reaches this limit. Use an SSH connection independent of the tunnel.\n'
            read -r -p 'Save this traffic limit? [y/N] ' answer || return 0
            ;;
        reset) read -r -p 'Reset usage counted toward the limit? [y/N] ' answer || return 0 ;;
        remove) read -r -p 'Remove the traffic limit? [y/N] ' answer || return 0 ;;
    esac
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0

    require_systemd
    if [[ $action == set ]]; then install_traffic_collector || die 'Could not start the traffic collector.'; fi
    lock_changes /run/gre-tunnel-service.lock || return 1
    lock_changes /run/gre-tunnel-traffic.lock || return 1
    managed_file || die 'Install the tunnel as a boot service before setting a limit.'
    if [[ -f $file ]]; then value=$(<"$file"); else value=''; fi
    [[ $value == "$original" ]] || die 'The traffic limit changed while the prompt was open.'
    if [[ $action == remove ]]; then
        rm -f -- "$file" && remove_traffic_limit_guard || die 'Could not remove the traffic limit.'
        printf 'Traffic limit removed. Start the tunnel if needed.\n'
        return
    fi
    install -d -m 0755 -- "$traffic_dir" || return 1
    refresh_selected_traffic || die 'Could not read current tunnel traffic.'
    if [[ $action == reset || $period != "${traffic_limit[0]:-}" ]]; then
        base_epoch=none base_rx=0 base_tx=0
        if [[ $action == reset || $period == manual ]]; then
            totals=$(traffic_period_totals "$interface" "$period") || die 'Could not read the saved traffic counters.'
            read -r base_epoch base_rx base_tx <<< "$totals"
        fi
    fi
    if [[ $action == set ]]; then install_traffic_limit_guard || die 'Could not install the traffic limit startup check.'; fi
    stage=$(mktemp -- "$file.XXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    printf '%s %s %s %s %s %s\n' "$period" "$direction" "$limit" "$base_epoch" "$base_rx" "$base_tx" > "$stage" &&
        chmod 0644 "$stage" && mv -fT -- "$stage" "$file" || die 'Could not save the traffic limit.'
    if [[ $action == reset ]]; then
        printf 'Traffic limit usage reset. Start the tunnel if needed.\n'
    else
        printf 'Traffic limit saved.\n'
        stop_at_traffic_limit || die 'The limit was saved, but the tunnel could not be stopped.'
    fi
)

traffic_limit_summary() {
    local device=$1 used status='' direction
    local -a traffic_limit=()
    if [[ ! -f $traffic_dir/$device.limit ]]; then return 0; fi
    if ! read_traffic_limit "$device" || ! used=$(traffic_limit_usage "$device"); then
        printf 'Unavailable\n'
        return
    fi
    case ${traffic_limit[1]} in
        both) direction='RX+TX' ;;
        *) direction=${traffic_limit[1]^^} ;;
    esac
    if (( used >= traffic_limit[2] )); then status=' Reached'; fi
    LC_ALL=C awk -v used="$used" -v cap="${traffic_limit[2]}" -v period="${traffic_limit[0]}" \
        -v direction="$direction" -v status="$status" 'BEGIN {
            printf "%s %s %.3f/%.3f GiB%s\n", period, direction, used / 1073741824, cap / 1073741824, status
        }'
}

reset_traffic_display() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to reset traffic totals.'
    local window answer period totals file stage=''
    local -a periods
    read -r -p 'Reset displayed totals (today/month/both): ' window || return 0
    case $window in
        today) periods=(daily) ;;
        month) periods=(monthly) ;;
        both) periods=(daily monthly) ;;
        '') return 0 ;;
        *) die 'Choose today, month, or both.' ;;
    esac
    read -r -p 'Reset these dashboard totals? Limit usage stays as it is. [y/N] ' answer || return 0
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
    lock_changes /run/gre-tunnel-traffic.lock || return 1
    tunnel_info >/dev/null || die 'This tunnel no longer exists.'
    install -d -m 0755 -- "$traffic_dir" || return 1
    refresh_selected_traffic || die 'Could not read current tunnel traffic.'
    trap 'rm -f -- "$stage"' EXIT
    for period in "${periods[@]}"; do
        totals=$(traffic_period_totals "$interface" "$period") || return 1
        file=$traffic_dir/$interface.$period-display
        stage=$(mktemp -- "$file.XXXXXX") || return 1
        printf '%s\n' "$totals" > "$stage" && chmod 0644 "$stage" && mv -fT -- "$stage" "$file" || return 1
    done
    printf 'Dashboard traffic totals reset.\n'
)

traffic_limit_menu() {
    local choice summary ui_selected_key=''
    while true; do
        summary=$(traffic_limit_summary "$interface")
        printf '\nTraffic limit / Tunnel #%s\n  %s\n' "$peer_number" "${summary:-No limit set}"
        ui_menu_select 'Traffic limit options' \
            '1:Set / edit limit' \
            '2:Reset limit usage' \
            '3:Remove limit' \
            '4:Start tunnel' \
            '5:Reset displayed totals' \
            '0:Back' || return 0
        choice=$ui_selected_key
        case $choice in
            1) change_traffic_limit set || true ;;
            2) change_traffic_limit reset || true ;;
            3) change_traffic_limit remove || true ;;
            4) (manage_service start) || true ;;
            5) reset_traffic_display || true ;;
            0|'') return 0 ;;
            *) printf 'Choose a traffic limit option.\n' ;;
        esac
    done
}

dashboard_live_throughput() {
    local device=$1 state=$2 rate_file='' rx tx now prev_rx prev_tx prev_time formatted
    if [[ -n ${ping_dir:-} ]]; then
        rate_file=$ping_dir/$device.rate
    fi
    if [[ $state != 'Link up' ]]; then
        if [[ -n $rate_file ]]; then rm -f -- "$rate_file" 2>/dev/null || true; fi
        printf '  %-9s %s\n' 'Live' "$(ui_text muted '-')"
        return 0
    fi
    if ! IFS= read -r rx 2>/dev/null < "$net_dir/$device/statistics/rx_bytes" ||
       ! IFS= read -r tx 2>/dev/null < "$net_dir/$device/statistics/tx_bytes" ||
       ! read -r now _ 2>/dev/null < /proc/uptime ||
       [[ ! $rx =~ ^[0-9]+$ || ! $tx =~ ^[0-9]+$ ]]; then
        printf '  %-9s %s\n' 'Live' "$(ui_text muted 'Unavailable')"
        return 0
    fi
    if [[ -n $rate_file && -f $rate_file ]] &&
       read -r prev_rx prev_tx prev_time 2>/dev/null < "$rate_file" &&
       [[ $prev_rx =~ ^[0-9]+$ && $prev_tx =~ ^[0-9]+$ && -n $prev_time ]]; then
        printf '%s %s %s\n' "$rx" "$tx" "$now" > "$rate_file" 2>/dev/null || true
        if (( rx >= prev_rx && tx >= prev_tx )); then
            formatted=$(LC_ALL=C awk -v drx="$((rx - prev_rx))" -v dtx="$((tx - prev_tx))" -v t0="$prev_time" -v t1="$now" '
                function fmt_rate(bps) {
                    if (bps >= 1000000000) return sprintf("%.2f Gbps", bps / 1000000000)
                    if (bps >= 1000000)    return sprintf("%.2f Mbps", bps / 1000000)
                    if (bps >= 1000)       return sprintf("%.1f kbps", bps / 1000)
                    return sprintf("%.0f bps", bps)
                }
                BEGIN {
                    dt = t1 - t0
                    if (dt <= 0.05) exit 1
                    printf "RX %s / TX %s", fmt_rate(drx * 8 / dt), fmt_rate(dtx * 8 / dt)
                }
            ' 2>/dev/null || true)
            if [[ -n $formatted ]]; then
                printf '  %-9s %s\n' 'Live' "$(ui_text good "$formatted")"
                return 0
            fi
        fi
    elif [[ -n $rate_file ]]; then
        printf '%s %s %s\n' "$rx" "$tx" "$now" > "$rate_file" 2>/dev/null || true
    fi
    printf '  %-9s %s\n' 'Live' "$(ui_text muted 'Sampling...')"
}

dashboard_traffic() {
    local file=$traffic_dir/$1 day month_rx=0 month_tx=0
    local epoch offset_rx offset_tx
    local -a traffic_state=()
    if [[ ! -f $file ]] || ! read_traffic_state "$file" 2>/dev/null; then
        printf '  %-9s %s\n' 'Month' 'No samples'
        return
    fi
    printf -v day '%(%F)T' -1
    if [[ ${day%-*} == "${traffic_state[2]%-*}" ]]; then month_rx=${traffic_state[7]} month_tx=${traffic_state[8]}; fi
    if [[ -f $file.monthly-display ]] && read -r epoch offset_rx offset_tx 2>/dev/null < "$file.monthly-display" &&
        [[ $epoch == "${day%-*}" && $offset_rx =~ ^(0|[1-9][0-9]{0,17})$ && $offset_tx =~ ^(0|[1-9][0-9]{0,17})$ ]]; then
        month_rx=$((month_rx > offset_rx ? month_rx - offset_rx : 0)) month_tx=$((month_tx > offset_tx ? month_tx - offset_tx : 0))
    fi
    LC_ALL=C awk -v mr="$month_rx" -v mt="$month_tx" '
        function size(bytes, unit) {
            unit = 1
            while (bytes >= 1024 && unit < 5) { bytes /= 1024; unit++ }
            return sprintf(unit == 1 ? "%.0f %s" : "%.1f %s", bytes, units[unit])
        }
        BEGIN {
            split("B KiB MiB GiB TiB", units, " ")
            printf "  %-9s RX %s / TX %s\n", "Month", size(mr), size(mt)
        }
    '
}

ui_tty_save() {
    if [[ -t 0 && -z ${orig_stty:-} ]]; then
        orig_stty=$(stty -g <&0 2>/dev/null || true)
    fi
}

ui_tty_restore() {
    if [[ -t 0 ]]; then
        if [[ -n ${orig_stty:-} ]]; then
            stty "$orig_stty" <&0 2>/dev/null || stty sane <&0 2>/dev/null || true
        else
            stty sane <&0 2>/dev/null || true
        fi
    fi
    if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
        printf '\e[?25h' 2>/dev/null || true
    fi
}

ui_terminal_style() {
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        ui_color=true
    fi
}

ui_text() {
    local color='' label=$2
    if [[ ${ui_color:-} == true ]]; then
        case "$1:$label" in
            heading:*) color=$'\e[1;36m' ;;
            muted:*) color=$'\e[2m' ;;
            good:*|quality:Good|'status:Link up'|status:Active|status:Enabled|status:On|status:*' ms') color=$'\e[1;32m' ;;
            down:*|quality:Fair|'status:Link down'|'status:Tunnel down'|'status:Not loaded'|status:Paused|status:Unverified|status:Off|status:Unavailable|'status:No reply'|status:*' Reached')
                color=$'\e[1;33m' ;;
            bad:*|quality:Unstable) color=$'\e[1;31m' ;;
            mode:GRE|mode:GRE+*) color=$'\e[1;34m' ;;
            mode:XGRE|mode:XGRE+*) color=$'\e[1;34m' ;;
            mode:FOU-GRE|mode:FOU-GRE+*) color=$'\e[1;35m' ;;
            mode:GUE-IPIP|mode:GUE-IPIP+*) color=$'\e[1;36m' ;;
            mode:VXLAN|mode:VXLAN+*) color=$'\e[1;35m' ;;
            mode:GENEVE|mode:GENEVE+*) color=$'\e[1;35m' ;;
            mode:GRETAP|mode:GRETAP+*) color=$'\e[1;32m' ;;
            mode:L2TP|mode:L2TP+*) color=$'\e[1;36m' ;;
            mode:IPIP|mode:IPIP+*) color=$'\e[1;36m' ;;
            mode:SIT|mode:SIT+*) color=$'\e[1;33m' ;;
            mode:ISATAP|mode:ISATAP+*) color=$'\e[1;33m' ;;
            mode:ERSPAN|mode:ERSPAN+*) color=$'\e[1;32m' ;;
        esac
    fi
    if [[ -n $color ]]; then
        printf '%s%s\e[0m' "$color" "$label"
    else
        printf '%s' "$label"
    fi
}

ui_arrow_select() {
    # Interactive Up/Down arrow selector. Sets ui_selected_index (0-based) and returns 0, or 1 on cancel.
    local prompt=$1 default_idx=${2:-0}
    shift 2
    local -a options=("$@")
    local count=${#options[@]}
    (( count > 0 )) || return 1
    if (( default_idx < 0 || default_idx >= count )); then default_idx=0; fi
    ui_selected_index=$default_idx

    # Non-TTY fallback: numbered read
    if [[ ! -t 0 || ! -t 1 || ${TERM:-dumb} == dumb ]]; then
        local idx reply
        printf '\n%s\n' "$prompt"
        for ((idx=0; idx<count; idx++)); do
            printf '  %d) %s\n' "$((idx + 1))" "${options[idx]}"
        done
        read -r -p "Select [1-$count, default $((default_idx + 1))]: " reply || return 1
        if [[ -z $reply ]]; then ui_selected_index=$default_idx; return 0; fi
        [[ $reply =~ ^[1-9][0-9]*$ ]] && (( reply >= 1 && reply <= count )) || return 1
        ui_selected_index=$((reply - 1))
        return 0
    fi

    local selected=$default_idx key seq='' idx
    local ui_color=''
    ui_terminal_style
    printf '\n%s %s\n' "$(ui_text heading "$prompt")" "$(ui_text muted '(Up/Down arrows, Enter to select, Esc/q to cancel)')"
    printf '\e[?25l'
    trap 'printf "\e[?25h"' RETURN

    for ((idx=0; idx<count; idx++)); do
        if (( idx == selected )); then
            printf '  \e[1;36m> %s\e[0m\n' "${options[idx]}"
        else
            printf '    %s\n' "${options[idx]}"
        fi
    done

    while true; do
        IFS= read -rsn1 key || { printf '\e[?25h'; return 1; }
        case $key in
            '')
                ui_selected_index=$selected
                printf '\e[?25h'
                return 0
                ;;
            $'\e')
                seq=''
                IFS= read -rsn1 -t 0.05 seq || seq=''
                if [[ $seq == '[' || $seq == 'O' ]]; then
                    IFS= read -rsn1 -t 0.05 seq || seq=''
                    case $seq in
                        A) selected=$(( (selected - 1 + count) % count )) ;;
                        B) selected=$(( (selected + 1) % count )) ;;
                    esac
                else
                    printf '\e[?25h'
                    return 1
                fi
                ;;
            k|K) selected=$(( (selected - 1 + count) % count )) ;;
            j|J) selected=$(( (selected + 1) % count )) ;;
            q|Q) printf '\e[?25h'; return 1 ;;
            [1-9])
                if (( key <= count )); then
                    ui_selected_index=$((key - 1))
                    printf '\e[%dA' "$count"
                    for ((idx=0; idx<count; idx++)); do
                        printf '\r\e[2K'
                        if (( idx == ui_selected_index )); then
                            printf '  \e[1;36m> %s\e[0m\n' "${options[idx]}"
                        else
                            printf '    %s\n' "${options[idx]}"
                        fi
                    done
                    printf '\e[?25h'
                    return 0
                fi
                ;;
        esac
        printf '\e[%dA' "$count"
        for ((idx=0; idx<count; idx++)); do
            printf '\r\e[2K'
            if (( idx == selected )); then
                printf '  \e[1;36m> %s\e[0m\n' "${options[idx]}"
            else
                printf '    %s\n' "${options[idx]}"
            fi
        done
    done
}


ui_menu_select() {
    # Interactive menu supporting BOTH Up/Down arrows + Enter AND typing a number/key + Enter.
    # Usage: ui_menu_select TITLE KEY1:LABEL1 KEY2:LABEL2 ...
    # Sets ui_selected_key and returns 0, or returns 1 on cancel/EOF.
    local title=$1
    shift
    local -a keys=() labels=()
    local item k l
    for item in "$@"; do
        keys+=("${item%%:*}")
        labels+=("${item#*:}")
    done
    local count=${#keys[@]}
    (( count > 0 )) || return 1
    ui_selected_key=''

    # Non-TTY fallback
    if [[ ! -t 0 || ! -t 1 || ${TERM:-dumb} == dumb ]]; then
        local idx reply
        printf '\n%s\n' "$title"
        for ((idx=0; idx<count; idx++)); do
            printf '  %-2s  %s\n' "${keys[idx]}" "${labels[idx]}"
        done
        read -r -p 'Select: ' reply || return 1
        ui_selected_key=$reply
        return 0
    fi

    local selected=0 typed='' key='' seq='' idx match_idx
    local ui_color=''
    ui_terminal_style
    printf '\n%s %s\n' "$(ui_text heading "$title")" "$(ui_text muted '(Up/Down + Enter, or type number + Enter)')"
    for ((idx=0; idx<count; idx++)); do
        if (( idx == selected )); then
            printf '  \e[1;36m> %-2s  %s\e[0m\n' "${keys[idx]}" "${labels[idx]}"
        else
            printf '    %-2s  %s\n' "${keys[idx]}" "${labels[idx]}"
        fi
    done
    printf 'Select: %s' "$typed"

    while true; do
        IFS= read -rsn1 key || return 1
        case $key in
            '')
                printf '\n'
                if [[ -n $typed ]]; then
                    ui_selected_key=$typed
                else
                    ui_selected_key=${keys[selected]}
                fi
                return 0
                ;;
            $'\e')
                seq=''
                IFS= read -rsn1 -t 0.05 seq || seq=''
                if [[ $seq == '[' || $seq == 'O' ]]; then
                    IFS= read -rsn1 -t 0.05 seq || seq=''
                    case $seq in
                        A) selected=$(( (selected - 1 + count) % count )); typed='' ;;
                        B) selected=$(( (selected + 1) % count )); typed='' ;;
                    esac
                else
                    printf '\n'
                    return 1
                fi
                ;;
            $'\x7f'|$'\b')
                if [[ -n $typed ]]; then
                    typed=${typed%?}
                fi
                ;;
            k|K)
                if [[ -z $typed ]]; then
                    selected=$(( (selected - 1 + count) % count ))
                fi
                ;;
            j|J)
                if [[ -z $typed ]]; then
                    selected=$(( (selected + 1) % count ))
                fi
                ;;
            [0-9a-zA-Z])
                if (( ${#typed} < 4 )); then
                    typed+=$key
                    match_idx=-1
                    for ((idx=0; idx<count; idx++)); do
                        if [[ ${keys[idx],,} == "${typed,,}" ]]; then
                            match_idx=$idx
                            break
                        fi
                    done
                    if (( match_idx >= 0 )); then
                        selected=$match_idx
                    fi
                fi
                ;;
        esac
        printf '\r\e[2K\e[%dA' "$count"
        for ((idx=0; idx<count; idx++)); do
            printf '\r\e[2K'
            if (( idx == selected )); then
                printf '  \e[1;36m> %-2s  %s\e[0m\n' "${keys[idx]}" "${labels[idx]}"
            else
                printf '    %-2s  %s\n' "${keys[idx]}" "${labels[idx]}"
            fi
        done
        printf '\r\e[2KSelect: %s' "$typed"
    done
}

server_network_info() {
    local response org city region country location='' pattern='^AS[0-9]+ [^[:cntrl:]]+$'
    local -a fields
    command -v curl >/dev/null || return 0
    response=$(curl --fail --silent --connect-timeout 4 --max-time 4 --max-filesize 2048 https://ipinfo.io/json 2>/dev/null) || return 0
    mapfile -t fields < <(awk -F '"' '
        /^[[:blank:]]*"(org|city|region|country)"[[:blank:]]*:[[:blank:]]*"[^"\\]*"[[:blank:]]*,?[[:space:]]*$/ {
            if (length($4) <= 200 && $4 !~ /[[:cntrl:]]/) values[$2] = $4
        }
        END { print values["org"]; print values["city"]; print values["region"]; print values["country"] }
    ' <<< "$response")
    org=${fields[0]:-} city=${fields[1]:-} region=${fields[2]:-} country=${fields[3]:-}
    if [[ ${#org} -le 200 && $org =~ $pattern ]]; then
        printf '  ISP       %s\n' "$org"
    fi
    if [[ -n $region && $region != "$city" ]]; then location=$region; fi
    if [[ $country =~ ^[A-Z]{2}$ ]]; then location+="${location:+, }$country"; fi
    if [[ -n $city ]]; then printf '  City      %s\n' "$city"; fi
    if [[ -n $location ]]; then printf '  Location  %s\n' "$location"; fi
}

sample_dashboard_ping() {
    local device=$1 address=$2 result='Unavailable' output code
    local pattern='=[[:space:]]*[0-9.]+/([0-9.]+)/'
    if output=$(LC_ALL=C timeout -k 1s 2s ping -4 -n -q -c 1 -W 1 -I "$device" "$address" 2>/dev/null); then
        if [[ $output =~ $pattern ]]; then result="${BASH_REMATCH[1]} ms"; fi
    else
        code=$?
        if (( code == 1 || code == 124 || code == 137 )); then result='No reply'; fi
    fi
    printf '%s\n' "$result"
}

record_dashboard_ping() {
    local history=$1 result=$2 stamp
    local -a samples=()
    printf -v stamp '%(%F %T)T' -1
    if [[ -f $history ]]; then mapfile -t samples < "$history" || return 1; fi
    if (( ${#samples[@]} >= 30 )); then samples=("${samples[@]: -29}"); fi
    printf '%s\n' "${samples[@]}" "$stamp | $result" > "$history" || return 1
    if [[ $result == *' ms' ]]; then printf '%s\n' "$stamp" > "$history.last-reply"; fi
}

show_dashboard_ping_history() {
    local history=$1 line replies=0 missed=0 unavailable=0 last_reply='None this session'
    printf '\nPing history | Tunnel #%s\n' "$peer_number"
    if [[ -z $history || ! -s $history ]]; then
        printf 'No samples yet. Leave the dashboard open while the tunnel is up.\n'
        return 0
    fi
    if [[ -f $history.last-reply ]]; then last_reply=$(<"$history.last-reply"); fi
    while IFS= read -r line; do
        case $line in
            *' ms') ((replies += 1)) ;;
            *' | No reply') ((missed += 1)) ;;
            *) ((unavailable += 1)) ;;
        esac
    done < "$history"
    printf 'Last reply: %s\n' "$last_reply"
    if (( replies + missed > 0 )); then
        printf 'Packet loss: %s%% (%s/%s probes)\n' "$((100 * missed / (replies + missed)))" "$missed" "$((replies + missed))"
    fi
    printf 'Unavailable samples: %s\n\n' "$unavailable"
    tail -n 10 -- "$history"
}

dashboard_tunnel_loss() {
    local result=$1 history=${2-} line replies=0 missed=0 loss=0
    if [[ -n $history && -f $history ]]; then
        while IFS= read -r line; do
            case $line in
                *' ms') ((replies += 1)) ;;
                *' | No reply') ((missed += 1)) ;;
            esac
        done < "$history"
        if (( replies + missed > 0 )); then
            loss=$((100 * missed / (replies + missed)))
            printf '%s\n' "$loss"
            return 0
        fi
    fi
    if [[ $result == *' ms' ]]; then
        printf '0\n'
    elif [[ $result == 'No reply' ]]; then
        printf '100\n'
    fi
}

dashboard_tunnel_activity() {
    local device=$1 result=$2 history=${3-} loss='' loss_badge=''
    local proto address incoming destination extra ports='' rules=$ports_dir/$device.rules
    local -A seen_ports=()
    loss=$(dashboard_tunnel_loss "$result" "$history")
    if [[ -n $loss ]]; then
        if (( loss >= 20 )); then
            loss_badge="  ($(ui_text bad "${loss}% loss"))"
        elif (( loss > 0 )); then
            loss_badge="  ($(ui_text down "${loss}% loss"))"
        else
            loss_badge="  ($(ui_text good "${loss}% loss"))"
        fi
    fi
    printf '  %-9s %s%s\n' 'Ping' "$(ui_text status "$result")" "$loss_badge"
    if [[ -s $rules ]]; then
        while read -r proto address incoming destination extra; do
            [[ $proto == tcp || $proto == udp ]] && ipv4 "$address" && port_spec "$incoming" &&
                port_spec "$destination" && [[ -z $extra ]] || continue
            [[ -z ${seen_ports[$incoming]:-} ]] || continue
            seen_ports[$incoming]=1
            ports+="${ports:+, }$incoming"
        done < "$rules"
    fi
    printf '  %-9s %s\n' 'Ports' "${ports:-None}"
}

print_dashboard_cards() {
    local columns=$1 left=$2 right=$3 line index lines left_width=0 right_width=0
    local color_pattern=$'\e''\[[0-9;]*m'
    local -a left_lines right_lines left_lengths=()
    if [[ -z $right ]]; then
        printf '\n%s\n' "$left"
        return
    fi
    mapfile -t left_lines <<< "$left"
    mapfile -t right_lines <<< "$right"
    lines=${#left_lines[@]}
    if (( ${#right_lines[@]} > lines )); then lines=${#right_lines[@]}; fi
    # Measure visible characters so the color codes do not affect alignment.
    for ((index=0; index<lines; index++)); do
        line=${left_lines[index]:-}
        while [[ $line =~ $color_pattern ]]; do line=${line/"${BASH_REMATCH[0]}"/}; done
        left_lengths[index]=${#line}
        if (( ${#line} > left_width )); then left_width=${#line}; fi
        line=${right_lines[index]:-}
        while [[ $line =~ $color_pattern ]]; do line=${line/"${BASH_REMATCH[0]}"/}; done
        if (( ${#line} > right_width )); then right_width=${#line}; fi
    done
    if (( left_width + 4 + right_width > columns )); then
        printf '\n%s\n\n%s\n' "$left" "$right"
        return
    fi
    printf '\n'
    for ((index=0; index<lines; index++)); do
        if [[ -n ${right_lines[index]:-} ]]; then
            printf '%s%*s%s\n' "${left_lines[index]:-}" "$((left_width + 4 - left_lengths[index]))" '' "${right_lines[index]}"
        else
            printf '%s\n' "${left_lines[index]}"
        fi
    done
}

server_cpu_percent() {
    local stat_file='' prev_total=0 prev_idle=0 cur_total=0 cur_idle=0
    local _ u n s i io irq sirq st total idle dtotal didle
    if [[ -n ${ping_dir:-} ]]; then
        stat_file=$ping_dir/cpu.stat
    fi
    if ! read -r _ u n s i io irq sirq st _ < /proc/stat 2>/dev/null; then
        return 1
    fi
    cur_idle=$(( ${i:-0} + ${io:-0} ))
    cur_total=$(( ${u:-0} + ${n:-0} + ${s:-0} + cur_idle + ${irq:-0} + ${sirq:-0} + ${st:-0} ))
    if [[ -n $stat_file && -f $stat_file ]] && read -r prev_total prev_idle < "$stat_file" 2>/dev/null &&
       [[ $prev_total =~ ^[0-9]+$ && $prev_idle =~ ^[0-9]+$ ]]; then
        printf '%s %s\n' "$cur_total" "$cur_idle" > "$stat_file" 2>/dev/null || true
    else
        prev_total=$cur_total
        prev_idle=$cur_idle
        sleep 0.15
        if read -r _ u n s i io irq sirq st _ < /proc/stat 2>/dev/null; then
            cur_idle=$(( ${i:-0} + ${io:-0} ))
            cur_total=$(( ${u:-0} + ${n:-0} + ${s:-0} + cur_idle + ${irq:-0} + ${sirq:-0} + ${st:-0} ))
        fi
        if [[ -n $stat_file ]]; then
            printf '%s %s\n' "$cur_total" "$cur_idle" > "$stat_file" 2>/dev/null || true
        fi
    fi
    dtotal=$((cur_total - prev_total))
    didle=$((cur_idle - prev_idle))
    if (( dtotal <= 0 )); then
        return 1
    fi
    LC_ALL=C awk -v dt="$dtotal" -v di="$didle" 'BEGIN {
        pct = (dt - di) * 100.0 / dt
        if (pct < 0) pct = 0
        if (pct > 100) pct = 100
        printf "%.1f%%", pct
    }'
}

server_system_stats() {
    local edge=$1 load1 cores uptime_sec days hours mins up_text='' ram_line cpu_pct=''
    read -r load1 _ < /proc/loadavg 2>/dev/null || load1='?'
    cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || printf '?')
    cpu_pct=$(server_cpu_percent 2>/dev/null || true)
    if read -r uptime_sec _ < /proc/uptime 2>/dev/null; then
        uptime_sec=${uptime_sec%%.*}
        if [[ $uptime_sec =~ ^[0-9]+$ ]]; then
            days=$((uptime_sec / 86400))
            hours=$(((uptime_sec % 86400) / 3600))
            mins=$(((uptime_sec % 3600) / 60))
            if (( days > 0 )); then up_text+="${days}d "; fi
            if (( days > 0 || hours > 0 )); then up_text+="${hours}h "; fi
            up_text+="${mins}m"
        fi
    fi
    ram_line=$(LC_ALL=C awk '
        function fmt(kib) {
            if (kib >= 1048576) return sprintf("%.1f GiB", kib / 1048576)
            return sprintf("%.0f MiB", kib / 1024)
        }
        /^MemTotal:/ { mt = $2 }
        /^MemAvailable:/ { ma = $2; has_ma = 1 }
        /^MemFree:/ { mf = $2 }
        /^SwapTotal:/ { st = $2 }
        /^SwapFree:/ { sf = $2 }
        END {
            if (mt > 0) {
                avail = has_ma ? ma : mf
                used = mt > avail ? mt - avail : 0
                out = sprintf("%s / %s (%d%%)", fmt(used), fmt(mt), int((used * 100) / mt + 0.5))
                if (st > 0) {
                    sused = st > sf ? st - sf : 0
                    out = out sprintf("  |  Swap %s / %s", fmt(sused), fmt(st))
                }
                print out
            }
        }
    ' /proc/meminfo 2>/dev/null || true)
    if [[ -n $up_text ]]; then
        printf '  %s  Uptime         %s\n' "$edge" "$up_text"
    fi
    if [[ -n $cpu_pct ]]; then
        printf '  %s  CPU            %s  (Load %s, %s cores)\n' "$edge" "$cpu_pct" "$load1" "$cores"
    else
        printf '  %s  CPU            Load %s (%s cores)\n' "$edge" "$load1" "$cores"
    fi
    if [[ -n $ram_line ]]; then
        printf '  %s  RAM            %s\n' "$edge" "$ram_line"
    fi
}

tunnel_uptime() {
    local svc=$1 mono_us now_sec elapsed days hours mins
    command -v systemctl >/dev/null || return 0
    mono_us=$(systemctl show --property=ActiveEnterTimestampMonotonic --value "$svc" 2>/dev/null) || return 0
    [[ $mono_us =~ ^[1-9][0-9]*$ ]] || return 0
    read -r now_sec _ < /proc/uptime 2>/dev/null || return 0
    now_sec=${now_sec%%.*}
    [[ $now_sec =~ ^[0-9]+$ ]] || return 0
    elapsed=$(( now_sec - (mono_us / 1000000) ))
    if (( elapsed < 0 )); then elapsed=0; fi
    if (( elapsed >= 86400 )); then
        days=$((elapsed / 86400))
        hours=$(((elapsed % 86400) / 3600))
        printf '%sd %sh' "$days" "$hours"
    elif (( elapsed >= 3600 )); then
        hours=$((elapsed / 3600))
        mins=$(((elapsed % 3600) / 60))
        printf '%sh %sm' "$hours" "$mins"
    elif (( elapsed >= 60 )); then
        printf '%sm' "$((elapsed / 60))"
    else
        printf '%ss' "$elapsed"
    fi
}

dashboard() {
    local network_info=$1 columns=$2
    shift 2
    local host_ipv4 host_ipv6 data number label state local_address remote_address inside_local inside_peer mode
    local server_edge device svc_name up_dur result up=0 total up_segments up_bar down_bar
    local left_card='' card name quota
    local -a rows=()
    local -A probes=()
    host_ipv4=$(host_addresses -4)
    host_ipv6=$(host_addresses -6)
    server_edge=$(ui_text heading '|')
    printf '\n%s  /  %s  |  Updated %(%H:%M:%S)T\n' "$(ui_text heading 'Tunnel dashboard')" "$(server_display_name)" -1
    printf '  %s\n' "$(ui_text heading '+-- Server status ----------------')"
    printf '  %s  IPv4           %s\n  %s  IPv6           %s\n' \
        "$server_edge" "${host_ipv4:-None}" "$server_edge" "${host_ipv6:-None}"
    if [[ -n $network_info ]]; then
        while read -r label data; do
            printf '  %s  %-14s %s\n' "$server_edge" "$label" "$data"
        done <<< "$network_info"
    fi
    server_system_stats "$server_edge"
    printf '  %s\n' "$(ui_text heading '+---------------------------------')"
    for number in "$@"; do
        data=$(
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            tunnel_info
        ) || continue
        rows+=("$data")
        read -r label state _ _ _ _ inside_peer mode <<< "$data"
        if [[ $state == Connected ]]; then
            ((up += 1))
            if [[ -n ${ping_dir:-} ]]; then
                device=gre-tunnel
                if [[ $label != legacy ]]; then device=gre-iran$label; fi
                sample_dashboard_ping "$device" "$inside_peer" "$mode" > "$ping_dir/$device" &
                probes[$device]=$!
            fi
        fi
    done
    total=${#rows[@]}
    printf '\n%s  %s\n' "$(ui_text heading TUNNELS)" "$(ui_text muted "$total total")"
    if (( total == 0 )); then
        printf '  No tunnels yet. Choose 1 on Kharej or 2 on Iran.\n'
        return 0
    fi
    up_segments=$(( (12 * up + total / 2) / total ))
    if (( up > 0 && up_segments == 0 )); then up_segments=1; fi
    if (( up < total && up_segments == 12 )); then up_segments=11; fi
    printf -v up_bar '%*s' "$up_segments" ''
    printf -v down_bar '%*s' "$((12 - up_segments))" ''
    printf '  [%s%s]  %s  /  %s\n' \
        "$(ui_text good "${up_bar// /#}")" "$(ui_text down "${down_bar// /-}")" \
        "$(ui_text good "$up up")" "$(ui_text down "$((total - up)) down")"
    for data in "${rows[@]}"; do
        read -r label state _ local_address remote_address inside_local inside_peer mode <<< "$data"
        device=gre-tunnel
        svc_name=gre-tunnel.service
        if [[ $label != legacy ]]; then
            device=gre-iran$label
            svc_name=gre-tunnel-iran$label.service
        fi
        up_dur=''
        case $state in
            Connected)
                state='Link up'
                up_dur=$(tunnel_uptime "$svc_name")
                if [[ -n ${probes[$device]:-} ]]; then
                    if ! wait "${probes[$device]}" || ! read -r result < "$ping_dir/$device" || [[ -z $result ]]; then
                        result='Unavailable'
                    fi
                else
                    result=$(sample_dashboard_ping "$device" "$inside_peer" "$mode")
                fi
                if [[ -n ${ping_dir:-} ]]; then
                    record_dashboard_ping "$ping_dir/$device.history" "$result" 2>/dev/null || true
                fi
                ;;
            *) state='Link down'; result=$state ;;
        esac
        name=$(tunnel_name "$device")
        quota=$(traffic_limit_summary "$device")
        card=$(
            printf '%s   %s   %s%s\n' "$(ui_text heading "#$label${name:+ $name}")" "$(ui_text mode "$mode")" \
                "$(ui_text status "$state")" "${up_dur:+ $(ui_text muted "($up_dur)")}"
            printf '  %-9s %s\n  %-9s %s -> %s\n' \
                'Peer' "$remote_address" 'Tunnel IP' "$inside_local" "$inside_peer"
            dashboard_tunnel_activity "$device" "$result" "${ping_dir:+$ping_dir/$device.history}"
            dashboard_live_throughput "$device" "$state"
            dashboard_traffic "$device"
            if [[ -n $quota ]]; then printf '  %-9s %s\n' 'Limit' "$(ui_text status "$quota")"; fi
        )
        if [[ -z $left_card ]]; then
            left_card=$card
        else
            print_dashboard_cards "$columns" "$left_card" "$card"
            left_card=''
        fi
    done
    if [[ -n $left_card ]]; then print_dashboard_cards "$columns" "$left_card" ''; fi
}

next_peer_number() {
    local number=1
    if [[ -e $unit_dir/gre-tunnel.service || -d $net_dir/gre-tunnel ]]; then
        number=2
    fi
    while (( number <= 16384 )); do
        if [[ ! -e $unit_dir/gre-tunnel-iran$number.service && ! -d $net_dir/gre-iran$number ]]; then
            printf '%s\n' "$number"
            return 0
        fi
        ((number += 1))
    done
    return 1
}

repair_apt() {
    if command -v dpkg >/dev/null; then
        DEBIAN_FRONTEND=noninteractive dpkg --configure -a || true
    fi
    if command -v apt-get >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get install -f -y || true
    fi
}

update_server() {
    (( EUID == 0 )) || die 'Run the dashboard with sudo to update the server.'
    command -v apt >/dev/null || die 'Update server requires APT on this server.'
    repair_apt
    apt update && apt upgrade -y && apt full-upgrade -y && apt autoremove -y || return "$?"
    printf '\nServer update complete.\n'
}

optimize_server() {
    (( EUID == 0 )) || die 'Run this command with sudo to optimize the server.'
    local update_status='OK' bbr_status='OK' forward_status='OK' limit_status='OK' cleanup_status='OK' buffer_status='OK' mtu_status='OK'
    local result=0

    printf '\n=== Server Optimization ===\n'

    printf '\n[1/7] Updating server packages...\n'
    if ! (update_server); then
        update_status='Failed'
        result=1
    fi

    printf '\n[2/7] Enabling TCP BBR...\n'
    if ! (enable_bbr); then
        bbr_status='Failed'
        result=1
    fi

    printf '\n[3/7] Enabling IP forwarding...\n'
    if ! (enable_all_forwarding); then
        forward_status='Failed'
        result=1
    fi

    printf '\n[4/7] Setting open files & process limits (1,048,576)...\n'
    if ! (enable_file_limit); then
        limit_status='Failed'
        result=1
    fi

    printf '\n[5/7] Enabling faster connection cleanup...\n'
    if ! (enable_tcp_cleanup); then
        cleanup_status='Failed'
        result=1
    fi

    printf '\n[6/7] Tuning TCP socket & NIC buffers (256 MiB max)...\n'
    if ! (enable_socket_buffers); then
        buffer_status='Failed'
        result=1
    fi

    printf '\n[7/7] Setting automatic tunnel MTU...\n'
    if ! (set_auto_mtu); then
        mtu_status='Failed'
        result=1
    fi

    printf '\nOptimization summary\n'
    printf '  %-18s %s\n' 'Server update' "$update_status"
    printf '  %-18s %s\n' 'TCP BBR' "$bbr_status"
    printf '  %-18s %s\n' 'IP forwarding' "$forward_status"
    printf '  %-18s %s\n' 'Open files limit' "$limit_status"
    printf '  %-18s %s\n' 'TCP cleanup' "$cleanup_status"
    printf '  %-18s %s\n' 'Socket buffers' "$buffer_status"
    printf '  %-18s %s\n' 'Auto MTU' "$mtu_status"

    if [[ -t 0 ]]; then
        local reboot_answer
        printf '\n'
        read -r -p 'Safe reboot this server now to apply all updates and settings? [y/N] ' reboot_answer || return "$result"
        if [[ ${reboot_answer,,} == y || ${reboot_answer,,} == yes ]]; then
            safe_reboot --yes
        fi
    fi

    return "$result"
}

dns_backend() {
    local target=''
    if command -v systemctl >/dev/null && command -v resolvectl >/dev/null &&
        systemctl is-active --quiet systemd-resolved.service 2>/dev/null; then
        target=$(realpath -e "$resolv_file" 2>/dev/null || true)
        if [[ $target == /run/systemd/resolve/stub-resolv.conf || $target == /run/systemd/resolve/resolv.conf ]]; then
            printf 'resolved\n'
            return 0
        fi
    fi
    if [[ -f $resolv_file || ! -e $resolv_file ]]; then
        printf 'resolvconf\n'
        return 0
    fi
    return 1
}

require_dns_resolver() {
    dns_backend >/dev/null || die 'Could not determine how DNS is configured on this server.'
}

show_current_dns() {
    local backend
    backend=$(dns_backend) || return 1
    if [[ $backend == resolved ]]; then
        resolvectl dns
    else
        printf 'Mode: direct %s (systemd-resolved is inactive)\n' "$resolv_file"
        if [[ -r $resolv_file ]]; then
            local servers
            servers=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ { printf "%s%s", sep, $2; sep = ", " }' "$resolv_file")
            printf 'Nameservers: %s\n' "${servers:-None}"
        else
            printf 'Nameservers: None\n'
        fi
    fi
}

test_current_dns() {
    local backend
    backend=$(dns_backend) || die 'Could not determine how DNS is configured on this server.'
    if [[ $backend == resolved ]]; then
        timeout 12s resolvectl query example.com
    elif command -v getent >/dev/null; then
        timeout 12s getent ahosts example.com | head -n 4
    elif command -v dig >/dev/null; then
        timeout 12s dig +short example.com | grep -q .
    elif command -v nslookup >/dev/null; then
        timeout 12s nslookup example.com
    else
        die 'Install libc-bin (getent) or dnsutils to test DNS.'
    fi
}

change_dns() (
    local provider=$1 addresses='' staged='' backup='' configured backend addr
    (( EUID == 0 )) || die 'Run the dashboard with sudo to change DNS settings.'
    backend=$(dns_backend) || die 'Could not determine how DNS is configured on this server.'
    lock_changes /run/gre-tunnel-dns.lock || die 'Could not lock DNS settings.'
    case $provider in
        Quad9) addresses='9.9.9.9 149.112.112.112' ;;
        Cloudflare) addresses='1.1.1.1 1.0.0.1' ;;
        Google) addresses='8.8.8.8 8.8.4.4' ;;
        restore) ;;
        *) die 'Unknown DNS preset.' ;;
    esac

    if [[ $backend == resolved ]]; then
        if [[ -e $dns_config || -L $dns_config ]]; then
            managed_file "$dns_config" || die "The DNS drop-in is managed outside this script: $dns_config"
        elif [[ $provider == restore ]]; then
            printf 'No DNS override to remove.\n'
            return 0
        fi
        trap 'if [[ -n $staged ]]; then rm -f -- "$staged"; fi; if [[ -n $backup ]]; then rm -f -- "$backup"; fi' EXIT
        if [[ -f $dns_config ]]; then
            backup=$(mktemp -- "$dns_config.backup.XXXXXX") || die 'Could not prepare a DNS backup.'
            cp -p -- "$dns_config" "$backup" || die 'Could not back up DNS settings.'
        fi
        if [[ $provider == restore ]]; then
            rm -- "$dns_config" || die 'Could not remove the DNS override.'
        else
            mkdir -p -- "${dns_config%/*}" || die 'Could not create the resolver drop-in directory.'
            staged=$(mktemp -- "$dns_config.new.XXXXXX") || die 'Could not stage DNS settings.'
            printf '%s\n# Provider: %s\n[Resolve]\nDNS=\nDNS=%s\nDomains=~.\n' "$unit_marker" "$provider" "$addresses" > "$staged" &&
                chmod 0644 -- "$staged" && mv -fT -- "$staged" "$dns_config" || die 'Could not save DNS settings.'
        fi
        if systemctl restart systemd-resolved.service &&
           { [[ $provider == restore ]] ||
             { configured=$(resolvectl dns) && [[ $configured == "Global: $addresses" || $configured == "Global: $addresses"$'\n'* ]]; }; } &&
           timeout 12s resolvectl query example.com; then
            printf 'DNS setting applied and lookup passed.\n'
            return 0
        fi
        if [[ -n $backup ]]; then
            if ! mv -fT -- "$backup" "$dns_config"; then
                printf 'DNS backup retained at %s\n' "$backup" >&2
                backup=''
                die 'Could not restore the previous DNS file.'
            fi
        else
            rm -f -- "$dns_config" || die 'Could not remove the failed DNS override.'
        fi
        systemctl restart systemd-resolved.service || die 'Previous DNS files restored. The resolver could not restart.'
        die 'The DNS check failed. Previous DNS settings restored.'
    fi

    # Direct /etc/resolv.conf mode (servers without active systemd-resolved)
    trap 'if [[ -n $staged ]]; then rm -f -- "$staged"; fi; if [[ -n $backup ]]; then rm -f -- "$backup"; fi' EXIT
    if [[ $provider == restore ]]; then
        if [[ ! -f $resolv_backup ]]; then
            printf 'No saved DNS backup to restore (%s).\n' "$resolv_backup"
            return 0
        fi
        cp -p -- "$resolv_backup" "$resolv_file" || die "Could not restore $resolv_file (check if it is immutable with lsattr)."
        rm -f -- "$resolv_backup" || true
        printf 'Previous %s restored.\n' "$resolv_file"
        return 0
    fi

    if [[ -f $resolv_file ]]; then
        backup=$(mktemp -- "${resolv_file}.backup.XXXXXX") || die 'Could not prepare a DNS backup.'
        cp -p -- "$resolv_file" "$backup" || die 'Could not back up current DNS settings.'
        if [[ ! -f $resolv_backup ]] && ! managed_file "$resolv_file"; then
            install -d -m 0755 -- "${resolv_backup%/*}" || die "Could not create ${resolv_backup%/*}."
            cp -p -- "$resolv_file" "$resolv_backup" || die "Could not save original DNS backup to $resolv_backup."
        fi
    fi

    staged=$(mktemp -- "${resolv_file}.new.XXXXXX") || die 'Could not stage DNS settings.'
    {
        printf '%s\n# Provider: %s\n' "$unit_marker" "$provider"
        for addr in $addresses; do
            printf 'nameserver %s\n' "$addr"
        done
    } > "$staged" && chmod 0644 -- "$staged" || die 'Could not write DNS settings.'
    if ! cp -- "$staged" "$resolv_file" 2>/dev/null; then
        die "Could not write $resolv_file (it may be immutable; check with: lsattr $resolv_file)."
    fi
    if test_current_dns; then
        printf 'DNS setting applied to %s and lookup passed.\n' "$resolv_file"
        return 0
    fi
    if [[ -n $backup ]]; then
        cp -p -- "$backup" "$resolv_file" 2>/dev/null || die "Could not restore $resolv_file. Backup is at $backup."
    fi
    die 'The DNS check failed. Previous DNS settings restored.'
)

dns_speed_test() (
    if ! command -v ping >/dev/null; then
        printf '  DNS speed test unavailable (install iputils-ping).\n'
        return 0
    fi
    local tmpdir='' name ip output avg best_name='' best_ip='' best_ms=''
    local pattern='=[[:space:]]*[0-9.]+/([0-9.]+)/'
    local -a names=(Quad9 Cloudflare Google)
    local -a ips=(9.9.9.9 1.1.1.1 8.8.8.8)
    local -a pids=()
    local index
    tmpdir=$(mktemp -d 2>/dev/null) || return 0
    trap 'rm -rf -- "$tmpdir"' EXIT
    printf '\nDNS speed test (3 pings each)...\n'
    for index in "${!names[@]}"; do
        ip=${ips[index]}
        (
            if output=$(LC_ALL=C timeout -k 1s 4s ping -4 -n -q -c 3 -W 1 "$ip" 2>/dev/null) &&
                [[ $output =~ $pattern ]]; then
                printf '%s\n' "${BASH_REMATCH[1]}" > "$tmpdir/$index"
            else
                printf 'timeout\n' > "$tmpdir/$index"
            fi
        ) &
        pids[index]=$!
    done
    for index in "${!names[@]}"; do
        wait "${pids[index]}" 2>/dev/null || true
    done
    printf '  %-12s %-15s %s\n' 'Provider' 'Primary IP' 'Avg latency'
    for index in "${!names[@]}"; do
        name=${names[index]}
        ip=${ips[index]}
        avg='timeout'
        if [[ -f $tmpdir/$index ]]; then
            read -r avg < "$tmpdir/$index" || avg='timeout'
        fi
        if [[ $avg =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            printf '  %-12s %-15s %s ms\n' "$name" "$ip" "$avg"
            if [[ -z $best_ms ]] || awk -v a="$avg" -v b="$best_ms" 'BEGIN { exit !(a + 0 < b + 0) }'; then
                best_ms=$avg
                best_name=$name
                best_ip=$ip
            fi
        else
            printf '  %-12s %-15s %s\n' "$name" "$ip" 'Unreachable'
        fi
    done
    if [[ -n $best_name ]]; then
        printf '  Recommended: %s (%s) — %s ms\n' "$best_name" "$best_ip" "$best_ms"
    else
        printf '  Could not measure DNS latency (ICMP may be blocked).\n'
    fi
)

dns_menu() {
    local choice provider ui_selected_key=''
    require_dns_resolver
    while true; do
        printf '\nDNS settings  /  %s\n' "${HOSTNAME:-Unknown}"
        show_current_dns || return 1
        dns_speed_test || true
        ui_menu_select 'DNS options' \
            '1:Quad9 (9.9.9.9 / 149.112.112.112 - malware blocking)' \
            '2:Cloudflare (1.1.1.1 / 1.0.0.1)' \
            '3:Google (8.8.8.8 / 8.8.4.4)' \
            '4:Test current DNS' \
            '5:Restore previous DNS setup' \
            '6:Re-run DNS speed test' \
            '0:Back' || return 0
        choice=$ui_selected_key
        case $choice in
            1) provider=Quad9; break ;;
            2) provider=Cloudflare; break ;;
            3) provider=Google; break ;;
            4) test_current_dns; return $? ;;
            5) provider=restore; break ;;
            6) continue ;;
            0|'') return 0 ;;
            *) die 'Choose a DNS option from the menu.' ;;
        esac
    done
    change_dns "$provider"
}

run_server_tool() (
    local tool=$1 url digest label work script user
    local -a tool_args=()
    case $tool in
        benchmark)
            url=https://bench.sh/
            digest=fbc7d7ec27f59939ba798f456ed3d31931c6d3d4604a63e6d563b19a4974ae04
            label='Bench.sh may use significant bandwidth and disk I/O.'
            ;;
        cf-warp)
            (( EUID == 0 )) || die 'Run the dashboard with sudo to use WARP.'
            url=https://raw.githubusercontent.com/yonggekkk/warp-yg/f2f634ba79452a0ffadcd93a6e6524cf4b7b84df/CFwarp.sh
            digest=7ebb2eba5c230d22643cdc77fdea0163877abcb0b5dde22b6b227f47523926d9
            label='warp-yg can change server routes and interrupt SSH.'
            ;;
        media-ip-check)
            url=https://raw.githubusercontent.com/lmc999/RegionRestrictionCheck/b6d4a6f9a87fc6eae6d3e62d0092ececcec8e844/check.sh
            digest=9c0ec7f81a39743c91df9636924f7b308b96fbc038b84b95040d6eb48f8da8cd
            label='Media IP Check tests service availability from this server.'
            tool_args=(-E en)
            ;;
        *) die 'Unknown server tool.' ;;
    esac
    printf '\n%s\n' "$label"
    command -v curl >/dev/null && command -v sha256sum >/dev/null || die 'Install curl and coreutils first.'
    work=$(mktemp -d /var/tmp/gre-tunnel-tool.XXXXXX) || die 'Could not create a working directory.'
    trap 'cd /; rm -rf --one-file-system -- "$work"' EXIT
    script=$work/tool.sh
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 60 --output "$script" "$url" || die 'Tool download failed.'
    printf '%s  %s\n' "$digest" "$script" | sha256sum --check --status || die 'Tool checksum mismatch.'
    "$BASH" -n "$script" || die 'Tool failed Bash syntax validation.'
    cd -- "$work" || die 'Could not open the tool working directory.'
    if [[ $tool != cf-warp ]] && (( EUID == 0 )); then
        user=${SUDO_USER:-nobody}
        [[ $(id -u -- "$user") =~ ^[1-9][0-9]*$ ]] || user=nobody
        command -v runuser >/dev/null || die 'Install util-linux to run this check without root privileges.'
        chown -- "$user" "$work" "$script" || die 'Could not prepare the tool working directory.'
        runuser -u "$user" -- "$BASH" "$script" "${tool_args[@]}"
        return $?
    fi
    "$BASH" "$script" "${tool_args[@]}"
)

lightknight_bbr() (
    local installer
    local launcher=/usr/local/bin/lbbr
    local url=https://raw.githubusercontent.com/kalilovers/LightKnightBBR/6a2d84d479248f1ec4fabf67ca6eff10a84011ac/install.sh
    local digest=c74ef1eb43399557e56aa1c5a2d8bafea9b7f4493fef7e0d518f093e7cafc1a9
    (( EUID == 0 )) || die 'Run the dashboard with sudo to use LightKnightBBR.'
    if [[ -x $launcher ]]; then
        "$launcher"
        return $?
    fi
    printf '\nLightKnightBBR installs packages and downloads its current release.\n'
    command -v curl >/dev/null && command -v sha256sum >/dev/null || die 'Install curl and coreutils first.'
    installer=$(mktemp) || die 'Could not stage the LightKnightBBR installer.'
    trap 'rm -f -- "$installer"' EXIT
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 60 --output "$installer" "$url" || die 'LightKnightBBR download failed.'
    printf '%s  %s\n' "$digest" "$installer" | sha256sum --check --status || die 'LightKnightBBR installer checksum mismatch.'
    "$BASH" -n "$installer" || die 'LightKnightBBR installer failed syntax validation.'
    command -v apt-get >/dev/null && command -v sudo >/dev/null || die 'LightKnightBBR requires APT and sudo.'
    if ! command -v bc >/dev/null; then
        apt-get update && apt-get install -y bc || die 'Could not install the LightKnightBBR prerequisite bc.'
    fi
    "$BASH" "$installer" || return $?
    [[ -x $launcher ]] || die 'LightKnightBBR installation did not create lbbr.'
    "$launcher"
)


tg_load_config() {
    if [[ -f $tg_conf && -r $tg_conf ]]; then
        local line k v
        while IFS= read -r line; do
            [[ $line == *=* && $line != \#* ]] || continue
            k=${line%%=*}
            v=${line#*=}
            case $k in
                bot_token) [[ -n $v ]] && tg_bot_token=$v ;;
                chat_id)   [[ -n $v ]] && tg_chat_id=$v ;;
            esac
        done < "$tg_conf"
    fi
}

tg_html_escape() {
    local s=$1
    s=${s//&/&amp;}
    s=${s//</&lt;}
    s=${s//>/&gt;}
    printf '%s' "$s"
}

tg_send_message() {
    local text=$1 resp='' rc=0
    local -a ip_flag=()
    tg_load_config
    tg_last_error=''
    [[ -n ${tg_bot_token:-} && -n ${tg_chat_id:-} ]] || { tg_last_error='Missing bot token or chat ID'; return 1; }
    command -v curl >/dev/null 2>&1 || { tg_last_error='curl is not installed'; return 1; }
    if [[ -n $(host_addresses -4 2>/dev/null || true) ]]; then
        ip_flag=(-4)
    fi
    resp=$(curl "${ip_flag[@]}" --silent --show-error --connect-timeout 6 --max-time 12 \
        -X POST "https://api.telegram.org/bot${tg_bot_token}/sendMessage" \
        --data-urlencode "chat_id=${tg_chat_id}" \
        --data-urlencode "text=${text}" \
        --data-urlencode "parse_mode=HTML" \
        --data-urlencode "disable_web_page_preview=true" 2>&1) || rc=$?
    if (( rc == 0 )) && [[ $resp == *'"ok":true'* ]]; then
        return 0
    fi
    if [[ $resp =~ \"description\":\"([^\"]+)\" ]]; then
        tg_last_error="Telegram API: ${BASH_REMATCH[1]}"
    elif [[ -n $resp ]]; then
        tg_last_error=${resp%%$'\n'*}
    else
        tg_last_error="HTTP/network error (exit $rc)"
    fi
    return 1
}

tg_tehran_now() {
    TZ=Asia/Tehran date '+%Y-%m-%d %H:%M IRST' 2>/dev/null || date -u '+%Y-%m-%d %H:%M UTC'
}

tg_server_header() {
    local host ipv4_first
    host=$(tg_html_escape "$(server_display_name)")
    ipv4_first=$(host_addresses -4 2>/dev/null | awk -F', ' '{ print $1 }')
    printf '<b>%s</b> (<code>%s</code>)' "$host" "${ipv4_first:-N/A}"
}

watchdog_check_all() {
    (( EUID == 0 )) || return 0
    command -v ping >/dev/null 2>&1 || return 0
    install -d -m 0755 -- "$watchdog_dir" || return 1
    local number fail_file fails=0
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local host_hdr now_ir name_str conn_name

    for number in $(list_tunnels); do
        (
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            managed_file "$unit_file" || exit 0
            systemctl is-enabled --quiet "$service" 2>/dev/null || exit 0
            # Do not auto-restart tunnels stopped due to traffic limit
            check_traffic_limit 2>/dev/null || exit 0

            fail_file=$watchdog_dir/$interface.fails
            fails=0
            if [[ -f $fail_file ]] && read -r fails < "$fail_file" 2>/dev/null && [[ $fails =~ ^[0-9]+$ ]]; then
                :
            else
                fails=0
            fi

            read_saved_tunnel "$unit_file" || exit 0
            local ok=false
            if read_tunnel && [[ -n $(ip -o link show up dev "$interface" 2>/dev/null) ]] &&
               LC_ALL=C timeout -k 1s 4s ping -4 -n -q -I "$interface" -c 3 -W 1 "$tunnel_peer_ipv4" >/dev/null 2>&1; then
                ok=true
            fi

            host_hdr=$(tg_server_header)
            now_ir=$(tg_tehran_now)
            name_str=$(tunnel_name "$interface")
            name_str=${name_str:+ ($name_str)}

            if [[ $ok == true ]]; then
                if (( fails >= 3 )); then
                    printf '0\n' > "$fail_file"
                    logger -t gre-tunnel-watchdog "Tunnel $interface (#$peer_number) recovered." 2>/dev/null || true
                    tg_send_message "$(printf '✅ <b>Tunnel Recovered</b>\nServer: %s\nTunnel: <code>#%s%s</code> (%s)\nPeer: <code>%s</code>\nTime: %s' \
                        "$host_hdr" "$peer_number" "$(tg_html_escape "$name_str")" "${saved_type^^}" "$saved_remote" "$now_ir")" || true
                elif (( fails > 0 )); then
                    printf '0\n' > "$fail_file"
                fi
                exit 0
            fi

            ((fails += 1))
            printf '%s\n' "$fails" > "$fail_file"
            if (( fails == 3 || (fails > 3 && (fails - 3) % 10 == 0) )); then
                logger -t gre-tunnel-watchdog "Tunnel $interface (#$peer_number) failed $fails checks; restarting $service." 2>/dev/null || true
                systemctl restart "$service" >/dev/null 2>&1 || true
                if [[ -n ${saved_ipsec:-} ]] && command -v ipsec >/dev/null 2>&1; then
                    conn_name="gre_tunnel_${interface//-/_}"
                    ipsec up "$conn_name" >/dev/null 2>&1 || true
                fi
                sleep 2
                local rec_status='Still down after restart'
                if read_tunnel && LC_ALL=C timeout -k 1s 3s ping -4 -n -q -I "$interface" -c 2 -W 1 "$tunnel_peer_ipv4" >/dev/null 2>&1; then
                    rec_status='Recovered after restart ✅'
                    printf '0\n' > "$fail_file"
                fi
                tg_send_message "$(printf '⚠️ <b>Tunnel Watchdog Alert</b>\nServer: %s\nTunnel: <code>#%s%s</code> (%s)\nPeer: <code>%s</code>\nFailures: %s consecutive\nAction: Auto-restarted -> %s\nTime: %s' \
                    "$host_hdr" "$peer_number" "$(tg_html_escape "$name_str")" "${saved_type^^}" "$saved_remote" "$fails" "$rec_status" "$now_ir")" || true
            fi
        ) || true
    done
}

tg_build_status_text() {
    local host_hdr now_ir number data label state boot local_ep remote_ep in_loc in_peer mode
    local device svc_name up_dur p_out p_avg p_loss name_str count=0 up_cnt=0
    local rtt_pat='=[[:space:]]*[0-9.]+/([0-9.]+)/'
    local loss_pat='([0-9]+(\.[0-9]+)?)%[[:space:]]+packet[[:space:]]+loss'
    local lines_out='' load1 mem_pct=''

    host_hdr=$(tg_server_header)
    now_ir=$(tg_tehran_now)
    read -r load1 _ < /proc/loadavg 2>/dev/null || load1='?'
    mem_pct=$(LC_ALL=C awk '/^MemTotal:/{t=$2}/^MemAvailable:/{a=$2}END{if(t>0)printf "%d%%", int(((t-a)*100)/t+0.5)}' /proc/meminfo 2>/dev/null || printf '?')

    for number in $(list_tunnels); do
        data=$(
            if [[ $number != legacy ]]; then select_peer "$number"; fi
            tunnel_info
        ) || continue
        ((count += 1))
        read -r label state boot local_ep remote_ep in_loc in_peer mode <<< "$data"
        device=gre-tunnel; svc_name=gre-tunnel.service
        if [[ $label != legacy ]]; then device=gre-iran$label; svc_name=gre-tunnel-iran$label.service; fi
        name_str=$(tunnel_name "$device")
        name_str=${name_str:+ $name_str}
        if [[ $state == Connected ]]; then
            ((up_cnt += 1))
            up_dur=$(tunnel_uptime "$svc_name")
            p_avg='No reply'; p_loss='100%'
            if p_out=$(LC_ALL=C timeout -k 1s 3s ping -4 -n -q -I "$device" -c 3 -i 0.2 -W 1 "$in_peer" 2>&1); then
                [[ $p_out =~ $rtt_pat ]] && p_avg="${BASH_REMATCH[1]} ms"
                [[ $p_out =~ $loss_pat ]] && p_loss="${BASH_REMATCH[1]}%"
            elif [[ $p_out =~ $loss_pat ]]; then
                p_loss="${BASH_REMATCH[1]}%"
            fi
            lines_out+=$'\n'"🟢 <b>#${label}$(tg_html_escape "$name_str")</b> [<code>${mode}</code>]${up_dur:+ (${up_dur})}"
            lines_out+=$'\n'"   Peer: <code>${remote_ep}</code> | Ping: <b>${p_avg}</b> | Loss: ${p_loss}"
        else
            lines_out+=$'\n'"🔴 <b>#${label}$(tg_html_escape "$name_str")</b> [<code>${mode}</code>] — <b>DOWN</b>"
            lines_out+=$'\n'"   Peer: <code>${remote_ep}</code>"
        fi
    done

    if (( count == 0 )); then
        lines_out=$'\n'"<i>No tunnels configured on this server.</i>"
    fi

    printf '📡 <b>Tunnel Status</b> — %s\nUp: <b>%s/%s</b> | Load: %s | RAM: %s\nTime: %s%s\n' \
        "$host_hdr" "$up_cnt" "$count" "$load1" "$mem_pct" "$now_ir" "$lines_out"
}

telegram_checkup_report() {
    local host_hdr now_ir number data label state boot local_ep remote_ep in_loc in_peer mode
    local device svc_name up_dur name_str p_out p_avg p_jit p_loss tg_last_error=''
    local rtt_pat='=[[:space:]]*[0-9.]+/([0-9.]+)/[0-9.]+/([0-9.]+)[[:space:]]*ms'
    local loss_pat='([0-9]+(\.[0-9]+)?)%[[:space:]]+packet[[:space:]]+loss'
    local body='' count=0 up_cnt=0

    host_hdr=$(tg_server_header)
    now_ir=$(tg_tehran_now)
    printf '\nRunning Telegram connection checkup (%s)...\n' "$now_ir"

    for number in $(list_tunnels); do
        data=$(
            if [[ $number != legacy ]]; then select_peer "$number"; fi
            tunnel_info
        ) || continue
        ((count += 1))
        read -r label state boot local_ep remote_ep in_loc in_peer mode <<< "$data"
        device=gre-tunnel; svc_name=gre-tunnel.service
        if [[ $label != legacy ]]; then device=gre-iran$label; svc_name=gre-tunnel-iran$label.service; fi
        name_str=$(tunnel_name "$device")
        name_str=${name_str:+ $name_str}

        if [[ $state != Connected ]]; then
            printf '  #%s [%s] — DOWN\n' "$label" "$mode"
            body+=$'\n\n'"🔴 <b>#${label}$(tg_html_escape "$name_str")</b> [<code>${mode}</code>] — <b>DOWN</b>"
            body+=$'\n'"   Peer: <code>${remote_ep}</code>"
            continue
        fi
        ((up_cnt += 1))
        up_dur=$(tunnel_uptime "$svc_name")
        p_avg='-'; p_jit='-'; p_loss='100%'
        printf '  #%s [%s] Checking connection (%s)... ' "$label" "$mode" "$in_peer"
        p_out=$(LC_ALL=C timeout -k 1s 5s ping -4 -n -q -I "$device" -i 0.15 -c 10 -W 1 "$in_peer" 2>&1) || true
        if [[ $p_out =~ $loss_pat ]]; then p_loss="${BASH_REMATCH[1]}%"; fi
        if [[ $p_out =~ $rtt_pat ]]; then
            p_avg="${BASH_REMATCH[1]} ms"
            p_jit="${BASH_REMATCH[2]} ms"
            printf 'OK (%s, jitter %s, loss %s)\n' "$p_avg" "$p_jit" "$p_loss"
            body+=$'\n\n'"🟢 <b>#${label}$(tg_html_escape "$name_str")</b> [<code>${mode}</code>]${up_dur:+ (${up_dur})}"
            body+=$'\n'"   Peer: <code>${remote_ep}</code>"
            body+=$'\n'"   Ping: <b>${p_avg}</b> | Jitter: <b>${p_jit}</b> | Loss: <b>${p_loss}</b>"
        else
            printf 'No reply (loss %s)\n' "$p_loss"
            body+=$'\n\n'"🟡 <b>#${label}$(tg_html_escape "$name_str")</b> [<code>${mode}</code>] — <b>No Reply</b>"
            body+=$'\n'"   Peer: <code>${remote_ep}</code> | Loss: <b>${p_loss}</b>"
        fi
    done

    if (( count == 0 )); then
        printf 'No tunnels configured on this server.\n'
        return 0
    fi

    local msg
    msg=$(printf '📊 <b>6-Hour Tunnel Checkup</b>\nServer: %s\nTunnels Up: <b>%s/%s</b>\nTehran Time: <code>%s</code>%s' \
        "$host_hdr" "$up_cnt" "$count" "$now_ir" "$body")
    printf 'Sending report to Telegram... '
    if tg_send_message "$msg"; then
        printf 'Sent (%s tunnel(s)).\n' "$count"
    else
        printf 'Failed.\n'
        printf 'Error: %s\n' "${tg_last_error:-unknown error}" >&2
        if [[ ${tg_last_error:-} == *"chat not found"* || ${tg_last_error:-} == *"can't initiate"* ]]; then
            printf 'Hint: Open your Telegram bot and press /start once, then retry.\n' >&2
        elif [[ ${tg_last_error:-} == *"timed out"* || ${tg_last_error:-} == *"Could not resolve"* ]]; then
            printf 'Hint: api.telegram.org is unreachable from this server (normal on filtered Iran servers; Kharej servers will send reports directly).\n' >&2
        fi
        return 1
    fi
}

tg_list_tunnels_tsv() {
    local number data label state boot local_ep remote_ep in_loc in_peer mode device name_str
    for number in $(list_tunnels); do
        data=$(
            if [[ $number != legacy ]]; then select_peer "$number"; fi
            tunnel_info
        ) || continue
        read -r label state boot local_ep remote_ep in_loc in_peer mode <<< "$data"
        device=gre-tunnel
        if [[ $label != legacy ]]; then device=gre-iran$label; fi
        name_str=$(tunnel_name "$device")
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$label" "$state" "$mode" "$remote_ep" "$in_loc" "$in_peer" "$name_str"
    done
}

telegram_bot_loop() {
    tg_load_config
    [[ -n ${tg_bot_token:-} && -n ${tg_chat_id:-} ]] || die 'Telegram bot token or chat ID is not configured.'
    command -v python3 >/dev/null 2>&1 || die 'Python 3 is required for the Telegram command listener.'
    install -d -m 0755 -- "${tg_state_file%/*}" || true
    local self_script main_script=''
    self_script=$(realpath -e -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "$script_dir/monitor.sh")
    if [[ -r /etc/gre-tunnel/script-path ]]; then
        IFS= read -r main_script < /etc/gre-tunnel/script-path || main_script=''
    fi
    if [[ -z $main_script || ! -r $main_script ]]; then
        main_script=$self_script
    fi
    exec python3 - "$tg_bot_token" "$tg_chat_id" "$tg_state_file" "$self_script" "$main_script" "$server_name_file" <<'PY'
import sys, os, re, glob, time, json, random, socket, shutil, ssl, http.client, threading, ipaddress, urllib.parse, subprocess
from concurrent.futures import ThreadPoolExecutor

token, chat_id_str, state_file, script_path, main_script, name_file = sys.argv[1:7]
allowed_chat = str(chat_id_str).strip()
raw_hostname = socket.gethostname()
server_id = re.sub(r"[^a-zA-Z0-9._-]", "", raw_hostname)[:14] or "srv"
api_path_prefix = f"/bot{token}/"

_orig_getaddrinfo = socket.getaddrinfo
def _ipv4_first_getaddrinfo(host, port, family=0, *args, **kwargs):
    if family == 0:
        try:
            res = _orig_getaddrinfo(host, port, socket.AF_INET, *args, **kwargs)
            if res:
                return res
        except Exception:
            pass
    return _orig_getaddrinfo(host, port, family, *args, **kwargs)
socket.getaddrinfo = _ipv4_first_getaddrinfo

VALID_MODES = (
    "gre", "xgre", "fou-gre", "gue-ipip", "vxlan", "geneve",
    "gretap", "l2tp", "ipip", "sit", "isatap", "erspan",
)
CURATED_SERVICES = (
    "nginx", "caddy", "haproxy", "docker", "xray", "sing-box",
    "marzban", "marzban-node", "pasarguard-node", "wgdashboard",
    "strongswan-starter", "strongswan", "ufw", "fail2ban",
    "ssh", "sshd", "systemd-resolved", "cron",
)
MODE_LABEL_MAP = {
    "vxlan": "VXLAN", "geneve": "GENEVE", "gretap": "GRETAP", "ip6gretap": "GRETAP",
    "l2tp": "L2TP", "xgre": "XGRE", "ip6xgre": "XGRE", "fou-gre": "FOU-GRE",
    "gue-ipip": "GUE-IPIP", "ipip": "IPIP", "ip6tnl": "IPIP", "sit": "SIT",
    "isatap": "ISATAP", "erspan": "ERSPAN", "ip6erspan": "ERSPAN",
}
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[a-zA-Z]")
NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,31}$")
TNAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,23}$")
SVC_RE = re.compile(r"^[a-zA-Z0-9@._-]{1,32}$")
CID_RE = re.compile(r"^[a-fA-F0-9]{6,24}$")
UFW_PORT_RE = re.compile(r"^([1-9][0-9]{0,4})(:([1-9][0-9]{0,4}))?(/(tcp|udp))?$")

pending_input = None
pending_lock = threading.Lock()
last_activity_ts = 0.0
_ip_cache = {"ts": 0.0, "ips": []}

# Persistent Keep-Alive HTTPS connection pool (1 for polling, 1 for responses)
_ssl_ctx = ssl.create_default_context()
_poll_conn_lock = threading.Lock()
_poll_conn = None
_resp_conn_lock = threading.Lock()
_resp_conn = None
_worker_pool = ThreadPoolExecutor(max_workers=6)

def mark_active():
    global last_activity_ts
    last_activity_ts = time.time()

def clear_pending():
    global pending_input
    with pending_lock:
        pending_input = None

def set_pending(kind, ttl=120.0):
    global pending_input
    with pending_lock:
        pending_input = {"kind": kind, "until": time.time() + ttl}

def strip_ansi(s):
    return ANSI_RE.sub("", s or "")

def html_esc(s):
    return (s or "").replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

def display_name():
    try:
        with open(name_file, "r", encoding="utf-8") as f:
            n = f.read().strip()
        if n and NAME_RE.match(n) and not n.endswith(" "):
            return n
    except Exception:
        pass
    return raw_hostname

def save_server_name(new_name):
    n = (new_name or "").strip()
    if n in ("/", "reset", "default"):
        try:
            if os.path.exists(name_file):
                os.remove(name_file)
        except Exception as e:
            return False, f"Could not reset name: {e}"
        return True, raw_hostname
    if not NAME_RE.match(n) or n.endswith(" "):
        return False, "Use 1-32 letters, numbers, spaces, . _ or - (start with letter/number)."
    try:
        os.makedirs(os.path.dirname(name_file), exist_ok=True)
        tmp = name_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(n + "\n")
        os.replace(tmp, name_file)
        return True, n
    except Exception as e:
        return False, f"Could not save name: {e}"

def _https_post(method, params=None, timeout=10, for_poll=False):
    global _poll_conn, _resp_conn
    lock = _poll_conn_lock if for_poll else _resp_conn_lock
    body = urllib.parse.urlencode(params or {}).encode("utf-8")
    headers = {
        "Content-Type": "application/x-www-form-urlencoded",
        "Connection": "keep-alive",
    }
    path = api_path_prefix + method
    with lock:
        for attempt in range(2):
            conn = _poll_conn if for_poll else _resp_conn
            try:
                if conn is None:
                    conn = http.client.HTTPSConnection("api.telegram.org", 443, timeout=timeout, context=_ssl_ctx)
                    if for_poll:
                        _poll_conn = conn
                    else:
                        _resp_conn = conn
                else:
                    conn.timeout = timeout
                    if conn.sock is not None:
                        conn.sock.settimeout(timeout)
                conn.request("POST", path, body=body, headers=headers)
                resp = conn.getresponse()
                raw = resp.read().decode("utf-8", errors="replace")
                return json.loads(raw)
            except Exception:
                try:
                    if conn is not None:
                        conn.close()
                except Exception:
                    pass
                if for_poll:
                    _poll_conn = None
                else:
                    _resp_conn = None
                if attempt == 1:
                    raise

def api_call(method, params=None, timeout=10, for_poll=False):
    return _https_post(method, params=params, timeout=timeout, for_poll=for_poll)

def send_msg(text, reply_markup=None):
    chunks = [text[i:i+3800] for i in range(0, len(text), 3800)] or [""]
    for idx, ch in enumerate(chunks):
        params = {
            "chat_id": allowed_chat,
            "text": ch,
            "parse_mode": "HTML",
            "disable_web_page_preview": "true",
        }
        if reply_markup and idx == len(chunks) - 1:
            params["reply_markup"] = json.dumps(reply_markup)
        try:
            api_call("sendMessage", params, timeout=10)
        except Exception:
            pass

def render_panel(text, reply_markup=None, edit_msg_id=None):
    if edit_msg_id and len(text) <= 3800:
        params = {
            "chat_id": allowed_chat,
            "message_id": str(edit_msg_id),
            "text": text,
            "parse_mode": "HTML",
            "disable_web_page_preview": "true",
        }
        if reply_markup is not None:
            params["reply_markup"] = json.dumps(reply_markup)
        try:
            res = api_call("editMessageText", params, timeout=10)
            if res.get("ok"):
                return
        except Exception:
            pass
    send_msg(text, reply_markup)

def answer_cb(cb_id, text=""):
    if not cb_id:
        return
    try:
        api_call("answerCallbackQuery", {"callback_query_id": cb_id, "text": text[:180]}, timeout=5)
    except Exception:
        pass

def load_last_id():
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            return int(f.read().strip())
    except Exception:
        return 0

def save_last_id(uid):
    try:
        tmp = state_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(f"{uid}\n")
        os.replace(tmp, state_file)
    except Exception:
        pass

def get_local_ips():
    now = time.time()
    if now - _ip_cache["ts"] < 30.0 and _ip_cache["ips"]:
        return _ip_cache["ips"]
    try:
        out = subprocess.check_output(["hostname", "-I"], text=True, timeout=3).strip()
        ips = out.split()
        _ip_cache["ts"] = now
        _ip_cache["ips"] = ips
        return ips
    except Exception:
        return _ip_cache["ips"]

def primary_ip():
    ips = [ip for ip in get_local_ips() if ":" not in ip]
    return ips[0] if ips else (get_local_ips()[0] if get_local_ips() else "N/A")

def matches_target(arg):
    if not arg:
        return True
    a = arg.lower()
    if a in ("all", "*"):
        return True
    if a == server_id.lower() or a in raw_hostname.lower() or a in display_name().lower():
        return True
    for ip in get_local_ips():
        if a == ip.lower():
            return True
    return False

def run_sys(cmd, timeout=25):
    try:
        res = subprocess.run(
            cmd,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            env={**os.environ, "NO_COLOR": "1", "LC_ALL": "C"},
        )
        out = strip_ansi((res.stdout or "") + ("\n" + res.stderr if res.stderr else "")).strip()
        return res.returncode, out
    except subprocess.TimeoutExpired:
        return 124, f"Timed out after {timeout}s."
    except FileNotFoundError:
        return 127, f"Command not found: {cmd[0]}"
    except Exception as e:
        return 1, f"Command error: {e}"

def run_cmd(args, timeout=60, use_main=False):
    target_sh = main_script if (use_main and os.path.isfile(main_script)) else script_path
    return run_sys(["bash", target_sh] + args, timeout=timeout)

def _read_tunnel_name(dev):
    try:
        with open(f"/etc/gre-tunnel/names/{dev}.name", "r", encoding="utf-8") as f:
            n = f.read().strip()
        if n and TNAME_RE.match(n) and not n.endswith(" "):
            return n
    except Exception:
        pass
    return ""

def _parse_unit_file(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            lines = f.read().splitlines()
        if not lines or lines[0].strip() != "# Installed by gre-tunnel.sh":
            return None
        for line in lines:
            if line.startswith("ExecStart=") and " up " in line:
                toks = line.split(" up ", 1)[1].split()
                if len(toks) < 3:
                    return None
                role = toks[0].lower()
                local_ep, remote_ep = toks[1], toks[2]
                a_ip = toks[3] if len(toks) > 3 else "10.200.0.1"
                b_ip = toks[4] if len(toks) > 4 else "10.200.0.2"
                t_type = "gre"
                has_ipsec = False
                idx = 6
                while idx < len(toks):
                    tk = toks[idx]
                    if tk in ("xgre", "gretap", "ipip", "sit", "isatap", "erspan"):
                        t_type = tk; idx += 1
                    elif tk in ("fou-gre", "gue-ipip", "l2tp"):
                        t_type = tk; idx += 2
                    elif tk in ("vxlan", "geneve"):
                        t_type = tk; idx += 3
                    elif tk == "ipv6":
                        idx += 3
                    elif tk == "ipsec":
                        has_ipsec = True; idx += 2
                    else:
                        idx += 1
                in_loc, in_peer = (a_ip, b_ip) if role in ("a", "kharej") else (b_ip, a_ip)
                return {
                    "type": t_type, "local": local_ep, "remote": remote_ep,
                    "local_in": in_loc, "peer_in": in_peer, "ipsec": has_ipsec,
                }
    except Exception:
        return None
    return None

def list_tunnels():
    # Fast native discovery (~2ms) instead of spawning bash + systemctl subshells
    nums = []
    seen = set()
    if os.path.isfile("/etc/systemd/system/gre-tunnel.service") or os.path.isdir("/sys/class/net/gre-tunnel"):
        nums.append("legacy")
        seen.add("legacy")
    num_ints = set()
    for p in glob.glob("/etc/systemd/system/gre-tunnel-iran*.service"):
        base = os.path.basename(p)
        tok = base[len("gre-tunnel-iran"):-len(".service")]
        if tok.isdigit() and 1 <= int(tok) <= 16384:
            num_ints.add(int(tok))
    for p in glob.glob("/sys/class/net/gre-iran*"):
        tok = os.path.basename(p)[len("gre-iran"):]
        if tok.isdigit() and 1 <= int(tok) <= 16384:
            num_ints.add(int(tok))
    for n in sorted(num_ints):
        nums.append(str(n))

    tunnels = []
    for num in nums:
        dev = "gre-tunnel" if num == "legacy" else f"gre-iran{num}"
        unit = "/etc/systemd/system/gre-tunnel.service" if num == "legacy" else f"/etc/systemd/system/gre-tunnel-iran{num}.service"
        saved = _parse_unit_file(unit)
        live = None
        alias_path = f"/sys/class/net/{dev}/ifalias"
        flags_path = f"/sys/class/net/{dev}/flags"
        if os.path.isfile(alias_path):
            try:
                with open(alias_path, "r", encoding="utf-8") as f:
                    parts = f.read().strip().split()
                if len(parts) >= 6 and parts[0] == "gre-tunnel.sh":
                    is_up = False
                    if os.path.isfile(flags_path):
                        with open(flags_path, "r", encoding="utf-8") as ff:
                            is_up = bool(int(ff.read().strip(), 16) & 1)
                    live = {
                        "mode": parts[1], "local": parts[2], "remote": parts[3],
                        "local_in": parts[4], "peer_in": parts[5], "up": is_up,
                    }
            except Exception:
                pass
        if not live and not saved:
            continue
        state = "Connected" if (live and live["up"]) else "Disconnected"
        raw_mode = (live["mode"] if live else saved["type"])
        mode_lbl = MODE_LABEL_MAP.get(raw_mode, "GRE")
        if saved and saved["ipsec"]:
            mode_lbl += "+IPsec"
        tunnels.append({
            "num": num,
            "dev": dev,
            "state": state,
            "mode": mode_lbl,
            "remote": live["remote"] if live else saved["remote"],
            "local_in": live["local_in"] if live else saved["local_in"],
            "peer_in": live["peer_in"] if live else saved["peer_in"],
            "name": _read_tunnel_name(dev),
        })
    return tunnels

def _tehran_now():
    try:
        rc, out = run_sys(["env", "TZ=Asia/Tehran", "date", "+%Y-%m-%d %H:%M IRST"], timeout=3)
        if rc == 0 and out:
            return out.strip()
    except Exception:
        pass
    return time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime())

def _ping_one_tunnel(t):
    if t["state"] != "Connected":
        return None, None
    rc, out = run_sys(["ping", "-4", "-n", "-q", "-I", t["dev"], "-c", "2", "-i", "0.15", "-W", "1", t["peer_in"]], timeout=3)
    avg, loss = "No reply", "100%"
    m_loss = re.search(r"([0-9]+(?:\.[0-9]+)?)%\s+packet\s+loss", out)
    if m_loss:
        loss = f"{m_loss.group(1)}%"
    m_rtt = re.search(r"=\s*[0-9.]+/([0-9.]+)/", out)
    if rc == 0 and m_rtt:
        avg = f"{m_rtt.group(1)} ms"
    return avg, loss

def build_fast_status_text():
    dname = display_name()
    ip = primary_ip()
    now_ir = _tehran_now()
    try:
        with open("/proc/loadavg", "r", encoding="utf-8") as f:
            load1 = f.read().split()[0]
    except Exception:
        load1 = "?"
    mem_pct = "?"
    try:
        mt = ma = 0
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    mt = int(line.split()[1])
                elif line.startswith("MemAvailable:"):
                    ma = int(line.split()[1])
        if mt > 0:
            mem_pct = f"{int(((mt - ma) * 100) / mt + 0.5)}%"
    except Exception:
        pass

    tunnels = list_tunnels()
    up_cnt = sum(1 for t in tunnels if t["state"] == "Connected")
    if not tunnels:
        return (
            f"📡 <b>Tunnel Status</b> — <b>{html_esc(dname)}</b> (<code>{html_esc(ip)}</code>)\n"
            f"Up: <b>0/0</b> | Load: {load1} | RAM: {mem_pct}\n"
            f"Time: {html_esc(now_ir)}\n<i>No tunnels configured on this server.</i>"
        )

    # Ping all connected tunnels in parallel!
    futs = {t["num"]: _worker_pool.submit(_ping_one_tunnel, t) for t in tunnels}
    lines_out = []
    for t in tunnels:
        nm = f" {t['name']}" if t["name"] else ""
        if t["state"] == "Connected":
            try:
                p_avg, p_loss = futs[t["num"]].result(timeout=4)
            except Exception:
                p_avg, p_loss = "No reply", "100%"
            lines_out.append(f"🟢 <b>#{t['num']}{html_esc(nm)}</b> [<code>{html_esc(t['mode'])}</code>]")
            lines_out.append(f"   Peer: <code>{html_esc(t['remote'])}</code> | Ping: <b>{html_esc(p_avg)}</b> | Loss: {html_esc(p_loss)}")
        else:
            lines_out.append(f"🔴 <b>#{t['num']}{html_esc(nm)}</b> [<code>{html_esc(t['mode'])}</code>] — <b>DOWN</b>")
            lines_out.append(f"   Peer: <code>{html_esc(t['remote'])}</code>")

    return (
        f"📡 <b>Tunnel Status</b> — <b>{html_esc(dname)}</b> (<code>{html_esc(ip)}</code>)\n"
        f"Up: <b>{up_cnt}/{len(tunnels)}</b> | Load: {load1} | RAM: {mem_pct}\n"
        f"Time: {html_esc(now_ir)}\n" + "\n".join(lines_out)
    )

def valid_peer_tok(p):
    return p == "legacy" or (p.isdigit() and 1 <= int(p) <= 16384)

def peer_prefix(p):
    return [] if p == "legacy" else ["--peer", p]

def cb_data(scope, action, arg1="", arg2=""):
    parts = [scope, action]
    if arg1:
        parts.append(str(arg1))
    if arg2:
        parts.append(str(arg2))
    return ":".join(parts)[:64]

def valid_ufw_port(spec):
    s = (spec or "").strip().lower().replace("-", ":")
    m = UFW_PORT_RE.match(s)
    if not m:
        return None
    p1 = int(m.group(1))
    if not (1 <= p1 <= 65535):
        return None
    if m.group(3):
        p2 = int(m.group(3))
        if not (p1 < p2 <= 65535):
            return None
        if not m.group(5):
            return None
    return s

def valid_ip_or_cidr(val):
    try:
        ipaddress.ip_network((val or "").strip(), strict=False)
        return (val or "").strip()
    except Exception:
        return None

# ---------- 1. System & Live Monitor ----------

def gather_system_resources():
    def read_cpu():
        with open("/proc/stat", "r", encoding="utf-8") as f:
            vals = [int(x) for x in f.readline().split()[1:8]]
        idle = vals[3] + vals[4]
        return sum(vals), idle
    try:
        t1, i1 = read_cpu()
        time.sleep(0.25)
        t2, i2 = read_cpu()
        dt = max(1, t2 - t1)
        cpu_pct = max(0.0, min(100.0, (dt - (i2 - i1)) * 100.0 / dt))
        cpu_str = f"{cpu_pct:.1f}%"
    except Exception:
        cpu_str = "N/A"
    try:
        with open("/proc/loadavg", "r", encoding="utf-8") as f:
            la = " ".join(f.read().split()[:3])
    except Exception:
        la = "N/A"
    cores = os.cpu_count() or 1
    try:
        with open("/proc/uptime", "r", encoding="utf-8") as f:
            sec = int(float(f.read().split()[0]))
        d, rem = divmod(sec, 86400)
        h, rem = divmod(rem, 3600)
        m = rem // 60
        up_str = f"{d}d {h}h {m}m" if d else (f"{h}h {m}m" if h else f"{m}m")
    except Exception:
        up_str = "N/A"
    mem = {}
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                k, v = line.split(":", 1)
                mem[k.strip()] = int(v.strip().split()[0])
    except Exception:
        pass
    mt = mem.get("MemTotal", 0)
    ma = mem.get("MemAvailable", mem.get("MemFree", 0))
    mu = max(0, mt - ma)
    ram_str = f"{mu/1048576:.2f} / {mt/1048576:.2f} GiB ({int(mu*100/mt) if mt else 0}%)"
    st = mem.get("SwapTotal", 0)
    su = max(0, st - mem.get("SwapFree", 0))
    swap_str = f"{su/1048576:.2f} / {st/1048576:.2f} GiB" if st else "None"
    try:
        du = shutil.disk_usage("/")
        disk_str = f"{du.used/1073741824:.1f} / {du.total/1073741824:.1f} GiB ({int(du.used*100/du.total)}%)"
    except Exception:
        disk_str = "N/A"
    _, top_cpu = run_sys(["ps", "-eo", "comm,%cpu,%mem", "--sort=-%cpu"], timeout=5)
    top_cpu_lines = "\n".join(top_cpu.splitlines()[:6]) if top_cpu else "N/A"
    _, top_mem = run_sys(["ps", "-eo", "comm,%mem,%cpu", "--sort=-%mem"], timeout=5)
    top_mem_lines = "\n".join(top_mem.splitlines()[:6]) if top_mem else "N/A"
    return (
        f"📈 <b>System Resources — {html_esc(display_name())}</b>\n"
        f"IP: <code>{html_esc(primary_ip())}</code> | Uptime: <b>{up_str}</b>\n"
        f"CPU: <b>{cpu_str}</b> ({cores} cores) | Load: <code>{la}</code>\n"
        f"RAM: <b>{ram_str}</b>\n"
        f"Swap: <b>{swap_str}</b>\n"
        f"Disk (/): <b>{disk_str}</b>\n\n"
        f"<b>Top CPU:</b>\n<pre>{html_esc(top_cpu_lines)}</pre>\n"
        f"<b>Top RAM:</b>\n<pre>{html_esc(top_mem_lines)}</pre>"
    )

def gather_network_ports():
    def read_dev():
        stats = {}
        try:
            with open("/proc/net/dev", "r", encoding="utf-8") as f:
                for line in f.readlines()[2:]:
                    if ":" not in line:
                        continue
                    iface, rest = line.split(":", 1)
                    iface = iface.strip()
                    if iface == "lo":
                        continue
                    cols = rest.split()
                    stats[iface] = (int(cols[0]), int(cols[8]))
        except Exception:
            pass
        return stats
    s1 = read_dev()
    time.sleep(0.8)
    s2 = read_dev()
    bw_lines = []
    for iface, (rx2, tx2) in sorted(s2.items()):
        if iface not in s1:
            continue
        rx1, tx1 = s1[iface]
        drx = max(0, rx2 - rx1) * 8 / 0.8e6
        dtx = max(0, tx2 - tx1) * 8 / 0.8e6
        if drx > 0.01 or dtx > 0.01 or iface.startswith(("eth", "ens", "enp", "gre")):
            bw_lines.append(f"{iface:12s} RX {drx:6.2f} Mbps | TX {dtx:6.2f} Mbps")
    bw_txt = "\n".join(bw_lines[:10]) or "Idle"
    _, ss_sum = run_sys(["ss", "-s"], timeout=5)
    ss_head = "\n".join(ss_sum.splitlines()[:6]) if ss_sum else "N/A"
    _, listen_out = run_sys(["ss", "-H", "-tulnp"], timeout=5)
    listen_rows = []
    for line in listen_out.splitlines()[:18]:
        cols = line.split()
        if len(cols) >= 5:
            proto = cols[0]
            local = cols[4]
            proc = cols[6] if len(cols) >= 7 else ""
            m = re.search(r'"([^"]+)"', proc)
            pname = m.group(1) if m else ""
            listen_rows.append(f"{proto:4s} {local:24s} {pname}")
    listen_txt = "\n".join(listen_rows) or "None"
    return (
        f"🌐 <b>Network &amp; Ports — {html_esc(display_name())}</b>\n"
        f"<b>Live Bandwidth:</b>\n<pre>{html_esc(bw_txt)}</pre>\n"
        f"<b>Socket Summary:</b>\n<pre>{html_esc(ss_head)}</pre>\n"
        f"<b>Listening Ports:</b>\n<pre>{html_esc(listen_txt)}</pre>"
    )

def gather_service_health():
    _, failed = run_sys(["systemctl", "--failed", "--no-legend", "--no-pager"], timeout=8)
    failed_txt = failed.strip() or "All systemd services healthy (0 failed)."
    _, errs = run_sys(["journalctl", "-p", "err", "-n", "12", "--no-pager", "-o", "short"], timeout=8)
    errs_txt = (errs.strip() or "No recent error logs.")[-2000:]
    return (
        f"🩺 <b>Service Health — {html_esc(display_name())}</b>\n"
        f"<b>Failed Units:</b>\n<pre>{html_esc(failed_txt[:1000])}</pre>\n"
        f"<b>Recent Errors (journalctl):</b>\n<pre>{html_esc(errs_txt)}</pre>"
    )

# ---------- 2. Services & Docker ----------

def detect_services():
    # Single batch systemctl call (~15ms instead of 18 sequential calls)
    rc, out = run_sys(["systemctl", "list-unit-files", "--type=service", "--no-legend", "--no-pager"], timeout=8)
    installed = set()
    if rc == 0:
        for line in out.splitlines():
            u = line.split()[0] if line.split() else ""
            if u.endswith(".service"):
                installed.add(u[:-8])
    present = [name for name in CURATED_SERVICES if name in installed]
    if not present:
        return []
    _, states_out = run_sys(["systemctl", "is-active"] + [f"{n}.service" for n in present], timeout=5)
    state_lines = states_out.splitlines()
    found = []
    for idx, name in enumerate(present):
        st = state_lines[idx].strip() if idx < len(state_lines) else "inactive"
        found.append((name, st == "active"))
    return found

def list_docker_containers():
    if not shutil.which("docker"):
        return None
    rc, out = run_sys(["docker", "ps", "-a", "--format", "{{.ID}}|{{.Names}}|{{.State}}|{{.Status}}"], timeout=10)
    if rc != 0:
        return []
    items = []
    for line in out.splitlines()[:15]:
        parts = line.split("|", 3)
        if len(parts) >= 3:
            items.append({
                "id": parts[0][:12],
                "name": parts[1][:20],
                "state": parts[2],
                "status": parts[3] if len(parts) > 3 else parts[2],
            })
    return items

# ---------- 3. Security & Firewall ----------

def gather_ufw_status():
    if not shutil.which("ufw"):
        return "UFW is not installed on this server."
    _, out = run_sys(["ufw", "status", "numbered"], timeout=8)
    return out or "No UFW output."

def gather_ssh_monitor():
    _, who_out = run_sys(["who"], timeout=5)
    _, last_out = run_sys(["last", "-n", "5", "-a"], timeout=5)
    _, fail_out = run_sys(["bash", "-c", "journalctl -u ssh -u sshd --no-pager -n 200 2>/dev/null | grep -iE 'Failed password|Invalid user' | tail -n 10"], timeout=8)
    if not fail_out.strip() and os.path.isfile("/var/log/auth.log"):
        _, fail_out = run_sys(["bash", "-c", "grep -iE 'Failed password|Invalid user' /var/log/auth.log 2>/dev/null | tail -n 10"], timeout=5)
    return (
        f"🔑 <b>SSH Monitor — {html_esc(display_name())}</b>\n"
        f"<b>Active Sessions:</b>\n<pre>{html_esc((who_out.strip() or 'None')[:600])}</pre>\n"
        f"<b>Last 5 Logins:</b>\n<pre>{html_esc((last_out.strip() or 'N/A')[:900])}</pre>\n"
        f"<b>Recent Failed Attempts:</b>\n<pre>{html_esc((fail_out.strip() or 'None found')[:1400])}</pre>"
    )

def gather_fail2ban_status():
    if not shutil.which("fail2ban-client"):
        return False, "Fail2Ban is not installed on this server."
    rc, out = run_sys(["fail2ban-client", "status"], timeout=8)
    if rc != 0:
        return False, out or "Fail2Ban is not running."
    m = re.search(r"Jail list:\s*(.+)", out)
    jails = [j.strip() for j in m.group(1).split(",") if j.strip()] if m else []
    blocks = [out.strip()]
    for j in jails[:8]:
        _, jout = run_sys(["fail2ban-client", "status", j], timeout=6)
        if jout:
            blocks.append(f"\n[{j}]\n{jout.strip()}")
    return True, "\n".join(blocks)[:3200]

def unban_fail2ban_ip(ip_str):
    if not shutil.which("fail2ban-client"):
        return False, "Fail2Ban is not installed."
    rc, out = run_sys(["fail2ban-client", "unban", ip_str], timeout=10)
    if rc == 0:
        return True, f"Unbanned {ip_str} across Fail2Ban jails.\n{out}".strip()
    return False, out or f"Failed to unban {ip_str}."

# ---------- Panel Builders ----------

def send_status_card(edit_msg_id=None):
    dname = display_name()
    out = build_fast_status_text()
    s = f"s:{server_id}"
    kb = [[{"text": f"⚙️ Manage {dname[:24]}", "callback_data": cb_data(s, "panel")}]]
    render_panel(out, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_main_hub(edit_msg_id=None):
    dname = display_name()
    tunnels = list_tunnels()
    up_cnt = sum(1 for t in tunnels if t["state"] == "Connected")
    ip = primary_ip()
    text = (
        f"⚙️ <b>{html_esc(dname)}</b>\n"
        f"IP: <code>{html_esc(ip)}</code>  •  Tunnels: <b>{up_cnt}/{len(tunnels)}</b>\n\n"
        f"Choose a section:"
    )
    s = f"s:{server_id}"
    kb = [
        [{"text": f"🚇 Tunnel Management ({len(tunnels)})", "callback_data": cb_data(s, "tlist")}],
        [{"text": "🖥 Server Control Panel", "callback_data": cb_data(s, "srvpanel")}],
        [{"text": "🌐 Multi-Server (ALL)", "callback_data": cb_data(s, "multipanel")}],
        [
            {"text": "✏️ Rename Server", "callback_data": cb_data(s, "rename_ask")},
            {"text": "⬅️ Status", "callback_data": cb_data(s, "status_edit")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_server_panel(edit_msg_id=None):
    dname = display_name()
    ip = primary_ip()
    text = (
        f"🖥 <b>Server Control — {html_esc(dname)}</b>\n"
        f"IP: <code>{html_esc(ip)}</code>  •  ID: <code>{html_esc(server_id)}</code>\n\n"
        f"Select a category:"
    )
    s = f"s:{server_id}"
    kb = [
        [{"text": "📊 System & Live Monitor", "callback_data": cb_data(s, "syspanel")}],
        [{"text": "⚙️ Services & Docker", "callback_data": cb_data(s, "svcpanel")}],
        [{"text": "🛡 Security & Firewall", "callback_data": cb_data(s, "secpanel")}],
        [{"text": "🔧 Maintenance & Tuning", "callback_data": cb_data(s, "maintpanel")}],
        [
            {"text": "📊 Live Status", "callback_data": cb_data(s, "status")},
            {"text": "🩺 Doctor", "callback_data": cb_data(s, "doctor")},
        ],
        [
            {"text": "📡 Checkup", "callback_data": cb_data(s, "checkup")},
            {"text": "✏️ Rename", "callback_data": cb_data(s, "rename_ask")},
        ],
        [
            {"text": "🔁 Reboot Server", "callback_data": cb_data(s, "reboot_ask")},
            {"text": "⬅️ Back", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_sys_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    text = f"📊 <b>System &amp; Live Monitor — {html_esc(display_name())}</b>\nChoose a monitor view:"
    kb = [
        [
            {"text": "📈 Resources & Top", "callback_data": cb_data(s, "sys_res")},
            {"text": "🌐 Network & Ports", "callback_data": cb_data(s, "sys_net")},
        ],
        [
            {"text": "🩺 Service Health", "callback_data": cb_data(s, "sys_health")},
            {"text": "🩺 Tunnel Doctor", "callback_data": cb_data(s, "doctor")},
        ],
        [
            {"text": "⬅️ Server Panel", "callback_data": cb_data(s, "srvpanel")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_svc_hub(edit_msg_id=None):
    s = f"s:{server_id}"
    text = f"⚙️ <b>Services &amp; Docker — {html_esc(display_name())}</b>\nManage installed systemd services or Docker containers:"
    kb = [
        [{"text": "⚙️ System Services", "callback_data": cb_data(s, "svc_list")}],
        [{"text": "🐳 Docker Containers", "callback_data": cb_data(s, "dk_list")}],
        [
            {"text": "⬅️ Server Panel", "callback_data": cb_data(s, "srvpanel")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_svc_list(edit_msg_id=None):
    s = f"s:{server_id}"
    svcs = detect_services()
    if not svcs:
        render_panel(
            f"⚙️ <b>System Services — {html_esc(display_name())}</b>\nNo managed services detected.",
            {"inline_keyboard": [[{"text": "⬅️ Back", "callback_data": cb_data(s, "svcpanel")}]]},
            edit_msg_id=edit_msg_id,
        )
        return
    kb = []
    row = []
    for name, active in svcs:
        icon = "🟢" if active else "🔴"
        row.append({"text": f"{icon} {name}", "callback_data": cb_data(s, "svc_ctl", name)})
        if len(row) == 2:
            kb.append(row)
            row = []
    if row:
        kb.append(row)
    kb.append([
        {"text": "🔄 Refresh", "callback_data": cb_data(s, "svc_list")},
        {"text": "⬅️ Back", "callback_data": cb_data(s, "svcpanel")},
    ])
    render_panel(
        f"⚙️ <b>System Services — {html_esc(display_name())}</b>\nTap a service to manage it:",
        {"inline_keyboard": kb},
        edit_msg_id=edit_msg_id,
    )

def send_svc_ctl(svc, edit_msg_id=None):
    s = f"s:{server_id}"
    rc, st = run_sys(["systemctl", "is-active", f"{svc}.service"], timeout=4)
    state_str = st.strip() or ("active" if rc == 0 else "inactive")
    icon = "🟢" if state_str == "active" else "🔴"
    text = f"{icon} <b>Service: {html_esc(svc)}</b> — <b>{html_esc(display_name())}</b>\nState: <b>{html_esc(state_str)}</b>"
    kb = [
        [
            {"text": "▶️ Start", "callback_data": cb_data(s, "svc_start", svc)},
            {"text": "🔄 Restart", "callback_data": cb_data(s, "svc_rest", svc)},
        ],
        [
            {"text": "⏹ Stop", "callback_data": cb_data(s, "svc_stop", svc)},
            {"text": "📜 Logs", "callback_data": cb_data(s, "svc_logs", svc)},
        ],
        [
            {"text": "⬅️ Services", "callback_data": cb_data(s, "svc_list")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_docker_list(edit_msg_id=None):
    s = f"s:{server_id}"
    items = list_docker_containers()
    if items is None:
        render_panel(
            f"🐳 <b>Docker — {html_esc(display_name())}</b>\nDocker is not installed on this server.",
            {"inline_keyboard": [[{"text": "⬅️ Back", "callback_data": cb_data(s, "svcpanel")}]]},
            edit_msg_id=edit_msg_id,
        )
        return
    if not items:
        render_panel(
            f"🐳 <b>Docker — {html_esc(display_name())}</b>\nNo containers found.",
            {"inline_keyboard": [[{"text": "⬅️ Back", "callback_data": cb_data(s, "svcpanel")}]]},
            edit_msg_id=edit_msg_id,
        )
        return
    lines = [f"🐳 <b>Docker Containers — {html_esc(display_name())}</b>"]
    kb = []
    for c in items:
        icon = "🟢" if c["state"] == "running" else "🔴"
        lines.append(f"{icon} <b>{html_esc(c['name'])}</b> — {html_esc(c['status'])}")
        kb.append([{"text": f"{icon} {c['name']}", "callback_data": cb_data(s, "dk_ctl", c["id"])}])
    kb.append([
        {"text": "🔄 Refresh", "callback_data": cb_data(s, "dk_list")},
        {"text": "⬅️ Back", "callback_data": cb_data(s, "svcpanel")},
    ])
    render_panel("\n".join(lines), {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_docker_ctl(cid, edit_msg_id=None):
    s = f"s:{server_id}"
    _, info = run_sys(["docker", "inspect", "--format", "{{.Name}}|{{.State.Status}}", cid], timeout=6)
    parts = info.strip().lstrip("/").split("|")
    cname = parts[0] if parts and parts[0] else cid
    cstate = parts[1] if len(parts) > 1 else "unknown"
    icon = "🟢" if cstate == "running" else "🔴"
    text = f"🐳 {icon} <b>{html_esc(cname)}</b> (<code>{html_esc(cid)}</code>)\nState: <b>{html_esc(cstate)}</b>"
    kb = [
        [
            {"text": "▶️ Start", "callback_data": cb_data(s, "dk_start", cid)},
            {"text": "🔄 Restart", "callback_data": cb_data(s, "dk_rest", cid)},
        ],
        [
            {"text": "⏹ Stop", "callback_data": cb_data(s, "dk_stop", cid)},
            {"text": "📜 Logs", "callback_data": cb_data(s, "dk_logs", cid)},
        ],
        [
            {"text": "⬅️ Containers", "callback_data": cb_data(s, "dk_list")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_sec_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    text = f"🛡 <b>Security &amp; Firewall — {html_esc(display_name())}</b>\nManage UFW rules, SSH sessions, and Fail2Ban:"
    kb = [
        [
            {"text": "🔥 UFW Status", "callback_data": cb_data(s, "sec_ufw")},
            {"text": "🔑 SSH Monitor", "callback_data": cb_data(s, "sec_ssh")},
        ],
        [
            {"text": "➕ Allow Port", "callback_data": cb_data(s, "sec_allow")},
            {"text": "➖ Deny Port", "callback_data": cb_data(s, "sec_deny")},
        ],
        [
            {"text": "🚫 Block IP", "callback_data": cb_data(s, "sec_block")},
            {"text": "🛡 Fail2Ban", "callback_data": cb_data(s, "sec_f2b")},
        ],
        [
            {"text": "⬅️ Server Panel", "callback_data": cb_data(s, "srvpanel")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_maint_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    text = f"🔧 <b>Maintenance &amp; Tuning — {html_esc(display_name())}</b>\nOS updates, kernel tuning, DNS, Swap, and cleanup:"
    kb = [
        [
            {"text": "🚀 Optimize Server", "callback_data": cb_data(s, "m_opt")},
            {"text": "📦 OS Update (APT)", "callback_data": cb_data(s, "m_apt")},
        ],
        [
            {"text": "⚡ Enable BBR", "callback_data": cb_data(s, "m_bbr")},
            {"text": "🔧 Auto-MTU", "callback_data": cb_data(s, "automtu")},
        ],
        [
            {"text": "🧭 DNS Manager", "callback_data": cb_data(s, "m_dns")},
            {"text": "💾 Swap Manager", "callback_data": cb_data(s, "m_swap")},
        ],
        [
            {"text": "🌍 IPv6 On/Off", "callback_data": cb_data(s, "m_ipv6")},
            {"text": "🌐 Fix-IP", "callback_data": cb_data(s, "fixip")},
        ],
        [
            {"text": "🧹 Disk Cleaner", "callback_data": cb_data(s, "m_disk")},
            {"text": "⬆️ Update Script", "callback_data": cb_data(s, "update")},
        ],
        [
            {"text": "⬅️ Server Panel", "callback_data": cb_data(s, "srvpanel")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_dns_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    text = f"🧭 <b>DNS Manager — {html_esc(display_name())}</b>\nTest DNS speed or switch resolver:"
    kb = [
        [{"text": "⚡ DNS Speed Test", "callback_data": cb_data(s, "m_dnstest")}],
        [
            {"text": "☁️ Cloudflare", "callback_data": cb_data(s, "m_dnsset", "Cloudflare")},
            {"text": "🔍 Google", "callback_data": cb_data(s, "m_dnsset", "Google")},
        ],
        [
            {"text": "🛡 Quad9", "callback_data": cb_data(s, "m_dnsset", "Quad9")},
            {"text": "↩️ Restore", "callback_data": cb_data(s, "m_dnsset", "restore")},
        ],
        [{"text": "⬅️ Maintenance", "callback_data": cb_data(s, "maintpanel")}],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_swap_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    _, sw = run_sys(["swapon", "--show"], timeout=5)
    sw_txt = sw.strip() or "No active swap."
    text = f"💾 <b>Swap Manager — {html_esc(display_name())}</b>\n<pre>{html_esc(sw_txt[:800])}</pre>"
    kb = [
        [
            {"text": "✨ Auto Swap (1-2G)", "callback_data": cb_data(s, "m_swapauto")},
            {"text": "🗑 Remove Swap", "callback_data": cb_data(s, "m_swaprm")},
        ],
        [{"text": "⬅️ Maintenance", "callback_data": cb_data(s, "maintpanel")}],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_ipv6_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    try:
        with open("/proc/sys/net/ipv6/conf/all/disable_ipv6", "r", encoding="utf-8") as f:
            v = f.read().strip()
        st = "IPv6: Off" if v == "1" else "IPv6: On"
    except Exception:
        _, st = run_cmd(["ipv6"], timeout=6)
    text = f"🌍 <b>IPv6 Control — {html_esc(display_name())}</b>\n<code>{html_esc(st or 'Unknown')}</code>"
    kb = [
        [
            {"text": "✅ Enable IPv6", "callback_data": cb_data(s, "m_ipv6on")},
            {"text": "⛔ Disable IPv6", "callback_data": cb_data(s, "m_ipv6off")},
        ],
        [{"text": "⬅️ Maintenance", "callback_data": cb_data(s, "maintpanel")}],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_disk_panel(edit_msg_id=None):
    s = f"s:{server_id}"
    _, df_out = run_sys(["df", "-h", "/"], timeout=5)
    _, du_out = run_sys(["bash", "-c", "du -xh --max-depth=1 /var /usr /opt /home /root 2>/dev/null | sort -hr | head -n 8"], timeout=10)
    text = (
        f"🧹 <b>Disk Cleaner — {html_esc(display_name())}</b>\n"
        f"<pre>{html_esc((df_out or '').strip()[:500])}</pre>\n"
        f"<b>Largest Folders:</b>\n<pre>{html_esc((du_out or 'N/A').strip()[:1000])}</pre>"
    )
    kb = [
        [
            {"text": "🧹 Clean Logs & APT", "callback_data": cb_data(s, "clean")},
            {"text": "🐳 Docker Prune", "callback_data": cb_data(s, "m_dkprune")},
        ],
        [{"text": "⬅️ Maintenance", "callback_data": cb_data(s, "maintpanel")}],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_multi_panel(edit_msg_id=None):
    text = (
        f"🌐 <b>Multi-Server Control (ALL)</b>\n"
        f"Actions here run across <b>every connected server</b>."
    )
    s = f"s:{server_id}"
    kb = [
        [
            {"text": "📊 Status ALL", "callback_data": "a:status"},
            {"text": "📡 Checkup ALL", "callback_data": "a:checkup"},
        ],
        [
            {"text": "🩺 Doctor ALL", "callback_data": "a:doctor"},
            {"text": "🔄 Restart ALL", "callback_data": "a:rall_ask"},
        ],
        [
            {"text": "🔧 Auto-MTU ALL", "callback_data": "a:automtu"},
            {"text": "🌐 Fix-IP ALL", "callback_data": "a:fixip"},
        ],
        [
            {"text": "⬆️ Update ALL", "callback_data": "a:update"},
            {"text": "🧹 Clean Disk ALL", "callback_data": "a:clean"},
        ],
        [
            {"text": "⬅️ Back", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_tunnels_menu(edit_msg_id=None):
    dname = display_name()
    tunnels = list_tunnels()
    s = f"s:{server_id}"
    if not tunnels:
        render_panel(
            f"🚇 <b>Tunnel Management — {html_esc(dname)}</b>\nNo tunnels configured.",
            {"inline_keyboard": [[{"text": "⬅️ Back", "callback_data": cb_data(s, "panel")}]]},
            edit_msg_id=edit_msg_id,
        )
        return
    lines = [f"🚇 <b>Tunnel Management — {html_esc(dname)}</b> (<code>{html_esc(primary_ip())}</code>)"]
    kb = []
    for t in tunnels:
        icon = "🟢" if t["state"] == "Connected" else "🔴"
        nm = f" {t['name']}" if t["name"] else ""
        lines.append(f"{icon} <b>#{t['num']}{html_esc(nm)}</b> [<code>{html_esc(t['mode'])}</code>] → <code>{html_esc(t['remote'])}</code>")
        kb.append([
            {"text": f"{icon} #{t['num']}{nm} ({t['mode']})", "callback_data": cb_data(s, "tctl", t["num"])}
        ])
    kb.append([
        {"text": "▶️ Start All", "callback_data": cb_data(s, "sall")},
        {"text": "🔄 Restart All", "callback_data": cb_data(s, "rall")},
    ])
    kb.append([
        {"text": "⏹ Stop All", "callback_data": cb_data(s, "dall_ask")},
        {"text": "⬅️ Back", "callback_data": cb_data(s, "panel")},
    ])
    render_panel("\n".join(lines), {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_tunnel_controls(peer, edit_msg_id=None):
    dname = display_name()
    s = f"s:{server_id}"
    tunnels = {t["num"]: t for t in list_tunnels()}
    t = tunnels.get(peer)
    if not t:
        send_msg(f"❌ Tunnel <code>#{html_esc(peer)}</code> not found on <b>{html_esc(dname)}</b>.")
        return
    icon = "🟢" if t["state"] == "Connected" else "🔴"
    nm = f" ({t['name']})" if t["name"] else ""
    text = (
        f"{icon} <b>Tunnel #{peer}{html_esc(nm)}</b> — <b>{html_esc(dname)}</b>\n"
        f"Mode: <code>{html_esc(t['mode'])}</code>  •  State: <b>{html_esc(t['state'])}</b>\n"
        f"Peer: <code>{html_esc(t['remote'])}</code>\n"
        f"Inner: <code>{html_esc(t['local_in'])}</code> → <code>{html_esc(t['peer_in'])}</code>"
    )
    kb = [
        [
            {"text": "▶️ Start", "callback_data": cb_data(s, "tstart", peer)},
            {"text": "🔄 Restart", "callback_data": cb_data(s, "trestart", peer)},
        ],
        [
            {"text": "⏹ Stop", "callback_data": cb_data(s, "tstop", peer)},
            {"text": "🏓 Ping", "callback_data": cb_data(s, "tping", peer)},
        ],
        [
            {"text": "📈 Jitter", "callback_data": cb_data(s, "tjitter", peer)},
            {"text": "📏 MTU Test", "callback_data": cb_data(s, "tmtu", peer)},
        ],
        [
            {"text": "🔁 Switch Mode", "callback_data": cb_data(s, "tswmenu", peer)},
            {"text": "🚪 Ports", "callback_data": cb_data(s, "tports", peer)},
        ],
        [
            {"text": "📜 Logs", "callback_data": cb_data(s, "tlogs", peer)},
            {"text": "🔗 Peer Cmd", "callback_data": cb_data(s, "tpeer", peer)},
        ],
        [
            {"text": "⬅️ Tunnels", "callback_data": cb_data(s, "tlist")},
            {"text": "🏠 Menu", "callback_data": cb_data(s, "panel")},
        ],
    ]
    render_panel(text, {"inline_keyboard": kb}, edit_msg_id=edit_msg_id)

def send_switch_mode_menu(peer, edit_msg_id=None):
    dname = display_name()
    s = f"s:{server_id}"
    kb = []
    row = []
    for m in VALID_MODES:
        row.append({"text": m.upper(), "callback_data": cb_data(s, "tsw", peer, m)})
        if len(row) == 3:
            kb.append(row)
            row = []
    if row:
        kb.append(row)
    kb.append([{"text": f"⬅️ Back to #{peer}", "callback_data": cb_data(s, "tctl", peer)}])
    render_panel(
        f"🔁 <b>Switch Mode — #{html_esc(peer)} ({html_esc(dname)})</b>\n"
        f"Select new protocol (switch the peer server too):",
        {"inline_keyboard": kb},
        edit_msg_id=edit_msg_id,
    )

def do_all_tunnels(subcmd, label):
    dname = display_name()
    tunnels = list_tunnels()
    if not tunnels:
        send_msg(f"ℹ️ <b>{html_esc(dname)}</b>: No tunnels configured.")
        return
    results = []
    for t in tunnels:
        rc, out = run_cmd(peer_prefix(t["num"]) + [subcmd], timeout=35)
        icon = "✅" if rc == 0 else "❌"
        first_line = (out.splitlines()[-1] if out else ("OK" if rc == 0 else f"exit {rc}"))[:120]
        results.append(f"{icon} <b>#{t['num']}</b>: {html_esc(first_line)}")
    send_msg(f"⚙️ <b>{label} — {html_esc(dname)}</b>\n" + "\n".join(results))

def run_and_reply(title, cmd_args, timeout=60, use_main=False):
    dname = display_name()
    rc, out = run_cmd(cmd_args, timeout=timeout, use_main=use_main)
    icon = "✅" if rc == 0 else "❌"
    body = html_esc((out or ("Done." if rc == 0 else f"Failed (exit {rc})."))[:3400])
    send_msg(f"{icon} <b>{html_esc(title)} — {html_esc(dname)}</b>\n<pre>{body}</pre>")

def run_sys_and_reply(title, sys_args, timeout=30):
    dname = display_name()
    rc, out = run_sys(sys_args, timeout=timeout)
    icon = "✅" if rc == 0 else "❌"
    body = html_esc((out or ("Done." if rc == 0 else f"Failed (exit {rc})."))[:3400])
    send_msg(f"{icon} <b>{html_esc(title)} — {html_esc(dname)}</b>\n<pre>{body}</pre>")

def execute_action(action, arg1="", arg2="", edit_msg_id=None):
    dname = display_name()
    s = f"s:{server_id}"
    if action in ("menu", "status"):
        send_status_card()
    elif action == "status_edit":
        send_status_card(edit_msg_id=edit_msg_id)
    elif action == "panel":
        clear_pending()
        send_main_hub(edit_msg_id=edit_msg_id)
    elif action == "srvpanel":
        clear_pending()
        send_server_panel(edit_msg_id=edit_msg_id)
    elif action == "syspanel":
        clear_pending()
        send_sys_panel(edit_msg_id=edit_msg_id)
    elif action == "svcpanel":
        clear_pending()
        send_svc_hub(edit_msg_id=edit_msg_id)
    elif action == "secpanel":
        clear_pending()
        send_sec_panel(edit_msg_id=edit_msg_id)
    elif action == "maintpanel":
        clear_pending()
        send_maint_panel(edit_msg_id=edit_msg_id)
    elif action == "multipanel":
        clear_pending()
        send_multi_panel(edit_msg_id=edit_msg_id)
    elif action == "tlist":
        clear_pending()
        send_tunnels_menu(edit_msg_id=edit_msg_id)
    elif action == "tctl" and valid_peer_tok(arg1):
        send_tunnel_controls(arg1, edit_msg_id=edit_msg_id)
    elif action == "sys_res":
        send_msg(gather_system_resources())
    elif action == "sys_net":
        send_msg(gather_network_ports())
    elif action == "sys_health":
        send_msg(gather_service_health())
    elif action == "svc_list":
        send_svc_list(edit_msg_id=edit_msg_id)
    elif action == "svc_ctl" and SVC_RE.match(arg1):
        send_svc_ctl(arg1, edit_msg_id=edit_msg_id)
    elif action == "svc_start" and SVC_RE.match(arg1):
        run_sys_and_reply(f"Start {arg1}", ["systemctl", "start", f"{arg1}.service"])
    elif action == "svc_rest" and SVC_RE.match(arg1):
        run_sys_and_reply(f"Restart {arg1}", ["systemctl", "restart", f"{arg1}.service"])
    elif action == "svc_stop" and SVC_RE.match(arg1):
        run_sys_and_reply(f"Stop {arg1}", ["systemctl", "stop", f"{arg1}.service"])
    elif action == "svc_logs" and SVC_RE.match(arg1):
        run_sys_and_reply(f"Logs {arg1}", ["journalctl", "-u", f"{arg1}.service", "-n", "25", "--no-pager"])
    elif action == "dk_list":
        send_docker_list(edit_msg_id=edit_msg_id)
    elif action == "dk_ctl" and CID_RE.match(arg1):
        send_docker_ctl(arg1, edit_msg_id=edit_msg_id)
    elif action == "dk_start" and CID_RE.match(arg1):
        run_sys_and_reply(f"Docker Start {arg1}", ["docker", "start", arg1])
    elif action == "dk_rest" and CID_RE.match(arg1):
        run_sys_and_reply(f"Docker Restart {arg1}", ["docker", "restart", arg1], timeout=40)
    elif action == "dk_stop" and CID_RE.match(arg1):
        run_sys_and_reply(f"Docker Stop {arg1}", ["docker", "stop", arg1], timeout=40)
    elif action == "dk_logs" and CID_RE.match(arg1):
        run_sys_and_reply(f"Docker Logs {arg1}", ["docker", "logs", "--tail", "30", arg1])
    elif action == "sec_ufw":
        send_msg(f"🔥 <b>UFW Firewall — {html_esc(dname)}</b>\n<pre>{html_esc(gather_ufw_status()[:3300])}</pre>")
    elif action == "sec_ssh":
        send_msg(gather_ssh_monitor())
    elif action == "sec_f2b":
        ok, txt = gather_fail2ban_status()
        kb = [[{"text": "🔓 Unban IP", "callback_data": cb_data(s, "sec_unban")}]] if ok else None
        send_msg(f"🛡 <b>Fail2Ban — {html_esc(dname)}</b>\n<pre>{html_esc(txt)}</pre>", {"inline_keyboard": kb} if kb else None)
    elif action == "sec_allow":
        set_pending("ufw_allow")
        render_panel(
            f"➕ <b>UFW Allow Port — {html_esc(dname)}</b>\nSend port to allow (e.g. <code>443</code>, <code>8443/tcp</code>, or <code>20000:20100/udp</code>):",
            {"inline_keyboard": [[{"text": "❌ Cancel", "callback_data": cb_data(s, "secpanel")}]]},
            edit_msg_id=edit_msg_id,
        )
    elif action == "sec_deny":
        set_pending("ufw_deny")
        render_panel(
            f"➖ <b>UFW Deny Port — {html_esc(dname)}</b>\nSend port to deny (e.g. <code>443</code> or <code>8443/tcp</code>):",
            {"inline_keyboard": [[{"text": "❌ Cancel", "callback_data": cb_data(s, "secpanel")}]]},
            edit_msg_id=edit_msg_id,
        )
    elif action == "sec_block":
        set_pending("ufw_block")
        render_panel(
            f"🚫 <b>UFW Block IP — {html_esc(dname)}</b>\nSend IPv4/IPv6 or CIDR to block (e.g. <code>1.2.3.4</code> or <code>1.2.3.0/24</code>):",
            {"inline_keyboard": [[{"text": "❌ Cancel", "callback_data": cb_data(s, "secpanel")}]]},
            edit_msg_id=edit_msg_id,
        )
    elif action == "sec_unban":
        set_pending("f2b_unban")
        send_msg(
            f"🔓 <b>Fail2Ban Unban — {html_esc(dname)}</b>\nSend the IP address to unban:",
            {"inline_keyboard": [[{"text": "❌ Cancel", "callback_data": cb_data(s, "secpanel")}]]},
        )
    elif action == "m_opt":
        send_msg(f"🚀 Running full server optimization on <b>{html_esc(dname)}</b> (may take 1-3 min)...")
        run_and_reply("Optimize Server", ["optimize-server"], timeout=300)
    elif action == "m_apt":
        send_msg(f"📦 Running OS package update on <b>{html_esc(dname)}</b>...")
        rc, out = run_cmd(["update-server"], timeout=300)
        reboot_note = "\n\n⚠️ Reboot required (/var/run/reboot-required)." if os.path.exists("/var/run/reboot-required") else ""
        icon = "✅" if rc == 0 else "❌"
        send_msg(f"{icon} <b>OS Update — {html_esc(dname)}</b>\n<pre>{html_esc((out or 'Done.')[-3200:])}</pre>{reboot_note}")
    elif action == "m_bbr":
        run_and_reply("Enable BBR", ["bbr"], timeout=30)
    elif action == "m_dns":
        send_dns_panel(edit_msg_id=edit_msg_id)
    elif action == "m_dnstest":
        run_and_reply("DNS Speed Test", ["dns-test"], timeout=25)
    elif action == "m_dnsset" and arg1 in ("Cloudflare", "Google", "Quad9", "restore"):
        run_and_reply(f"DNS -> {arg1}", ["dns-set", arg1], timeout=30)
    elif action == "m_swap":
        send_swap_panel(edit_msg_id=edit_msg_id)
    elif action == "m_swapauto":
        run_and_reply("Auto Swap", ["swap", "auto"], timeout=60)
    elif action == "m_swaprm":
        run_and_reply("Remove Swap", ["swap", "remove"], timeout=30)
    elif action == "m_ipv6":
        send_ipv6_panel(edit_msg_id=edit_msg_id)
    elif action == "m_ipv6on":
        run_and_reply("IPv6 On", ["ipv6", "on"], timeout=20)
    elif action == "m_ipv6off":
        run_and_reply("IPv6 Off", ["ipv6", "off"], timeout=20)
    elif action == "m_disk":
        send_disk_panel(edit_msg_id=edit_msg_id)
    elif action == "m_dkprune":
        if shutil.which("docker"):
            run_sys_and_reply("Docker Prune", ["docker", "system", "prune", "-f"], timeout=60)
        else:
            send_msg(f"ℹ️ <b>{html_esc(dname)}</b>: Docker is not installed.")
    elif action == "rename_ask":
        set_pending("rename")
        render_panel(
            f"✏️ <b>Rename Server</b>\n"
            f"Current: <b>{html_esc(dname)}</b> (<code>{html_esc(primary_ip())}</code>)\n\n"
            f"Type the new server name in chat now (e.g. <code>Germany-1</code> or <code>USA-Main</code>).\n"
            f"Send <code>/</code> to reset to default hostname (<code>{html_esc(raw_hostname)}</code>).",
            {"inline_keyboard": [[{"text": "❌ Cancel", "callback_data": cb_data(s, "panel")}]]},
            edit_msg_id=edit_msg_id,
        )
    elif action == "checkup":
        run_cmd(["telegram-report"], timeout=60)
    elif action == "doctor":
        run_and_reply("Doctor", ["doctor", "--plain"], timeout=45)
    elif action == "automtu":
        run_and_reply("Auto-MTU", ["auto-mtu"], timeout=60)
    elif action == "fixip":
        run_and_reply("Fix-IP", ["fix-ip", "--yes"], timeout=60)
    elif action == "clean":
        run_and_reply("Clean Disk", ["clean-disk"], timeout=90)
    elif action == "update":
        run_and_reply("Update Script", ["update-script"], timeout=90, use_main=True)
    elif action == "sall":
        do_all_tunnels("start", "Start All Tunnels")
    elif action == "rall":
        do_all_tunnels("restart", "Restart All Tunnels")
    elif action == "dall":
        do_all_tunnels("down", "Stop All Tunnels")
    elif action == "rall_ask":
        send_msg(
            f"⚠️ Confirm restarting <b>ALL tunnels</b> on <b>{html_esc(dname)}</b>?",
            {"inline_keyboard": [[
                {"text": "✅ Yes, Restart All", "callback_data": cb_data(s, "rall")},
                {"text": "❌ Cancel", "callback_data": cb_data(s, "panel")},
            ]]},
        )
    elif action == "dall_ask":
        send_msg(
            f"⚠️ Confirm stopping <b>ALL tunnels</b> on <b>{html_esc(dname)}</b>?",
            {"inline_keyboard": [[
                {"text": "⏹ Yes, Stop All", "callback_data": cb_data(s, "dall")},
                {"text": "❌ Cancel", "callback_data": cb_data(s, "tlist")},
            ]]},
        )
    elif action == "reboot_ask":
        send_msg(
            f"⚠️ Confirm <b>SAFE REBOOT</b> of <b>{html_esc(dname)}</b> (<code>{html_esc(primary_ip())}</code>)?",
            {"inline_keyboard": [[
                {"text": "🔁 Yes, Reboot Now", "callback_data": cb_data(s, "reboot_go")},
                {"text": "❌ Cancel", "callback_data": cb_data(s, "srvpanel")},
            ]]},
        )
    elif action == "reboot_go":
        send_msg(f"🔁 Rebooting <b>{html_esc(dname)}</b> now...")
        run_cmd(["reboot", "--yes"], timeout=20)
    elif action == "tstart" and valid_peer_tok(arg1):
        run_and_reply(f"Start #{arg1}", peer_prefix(arg1) + ["start"], timeout=35)
    elif action == "tstop" and valid_peer_tok(arg1):
        run_and_reply(f"Stop #{arg1}", peer_prefix(arg1) + ["down"], timeout=35)
    elif action == "trestart" and valid_peer_tok(arg1):
        run_and_reply(f"Restart #{arg1}", peer_prefix(arg1) + ["restart"], timeout=35)
    elif action == "tping" and valid_peer_tok(arg1):
        run_and_reply(f"Ping #{arg1}", peer_prefix(arg1) + ["test"], timeout=20)
    elif action == "tjitter" and valid_peer_tok(arg1):
        run_and_reply(f"Jitter #{arg1}", peer_prefix(arg1) + ["jitter-test"], timeout=25)
    elif action == "tmtu" and valid_peer_tok(arg1):
        run_and_reply(f"MTU Test #{arg1}", peer_prefix(arg1) + ["mtu-test"], timeout=25)
    elif action == "tports" and valid_peer_tok(arg1):
        run_and_reply(f"Ports #{arg1}", peer_prefix(arg1) + ["ports"], timeout=15)
    elif action == "tlogs" and valid_peer_tok(arg1):
        run_and_reply(f"Logs #{arg1}", peer_prefix(arg1) + ["logs"], timeout=15)
    elif action == "tpeer" and valid_peer_tok(arg1):
        run_and_reply(f"Peer Setup #{arg1}", peer_prefix(arg1) + ["peer-preview"], timeout=15)
    elif action == "tswmenu" and valid_peer_tok(arg1):
        send_switch_mode_menu(arg1, edit_msg_id=edit_msg_id)
    elif action == "tsw" and valid_peer_tok(arg1) and arg2 in VALID_MODES:
        run_and_reply(f"Switch #{arg1} -> {arg2.upper()}", peer_prefix(arg1) + ["switch-mode", "--yes", arg2], timeout=45)

def handle_pending_input(text):
    global pending_input
    with pending_lock:
        if not pending_input or pending_input["until"] <= time.time():
            pending_input = None
            return False
        kind = pending_input["kind"]
        if kind == "rename" and (text == "/" or not text.startswith("/")):
            pending_input = None
        elif text.startswith("/"):
            pending_input = None
            return False
        else:
            pending_input = None
    if kind == "rename":
        ok, result = save_server_name(text)
        if ok:
            send_msg(f"✅ Server renamed to <b>{html_esc(result)}</b> (<code>{html_esc(primary_ip())}</code>).")
            send_status_card()
        else:
            send_msg(f"❌ {html_esc(result)}")
        return True
    if kind in ("ufw_allow", "ufw_deny"):
        spec = valid_ufw_port(text)
        if not spec:
            send_msg("❌ Invalid port. Examples: <code>443</code>, <code>8443/tcp</code>, <code>20000:20100/udp</code>.")
            return True
        verb = "allow" if kind == "ufw_allow" else "deny"
        run_sys_and_reply(f"UFW {verb} {spec}", ["ufw", verb, spec])
        return True
    if kind == "ufw_block":
        ip_val = valid_ip_or_cidr(text)
        if not ip_val:
            send_msg("❌ Invalid IP or CIDR. Example: <code>1.2.3.4</code> or <code>1.2.3.0/24</code>.")
            return True
        run_sys_and_reply(f"UFW Block {ip_val}", ["ufw", "insert", "1", "deny", "from", ip_val, "to", "any"])
        return True
    if kind == "f2b_unban":
        ip_val = valid_ip_or_cidr(text)
        if not ip_val or "/" in ip_val:
            send_msg("❌ Enter a single IP address to unban (e.g. <code>1.2.3.4</code>).")
            return True
        ok, res = unban_fail2ban_ip(ip_val)
        icon = "✅" if ok else "❌"
        send_msg(f"{icon} <b>Fail2Ban Unban — {html_esc(display_name())}</b>\n<pre>{html_esc(res)}</pre>")
        return True
    return False

def handle_message(text):
    if handle_pending_input(text):
        return
    if not text.startswith("/"):
        return

    parts = text.split()
    cmd = parts[0].split("@")[0].lower()
    args = parts[1:]

    if cmd in ("/start", "/menu"):
        target = args[0] if args else ""
        if matches_target(target):
            execute_action("menu")
        return

    if cmd == "/rename":
        if len(args) >= 2 and args[0].lower() not in ("all", "*") and matches_target(args[0]):
            new_n = " ".join(args[1:])
            ok, result = save_server_name(new_n)
            if ok:
                send_msg(f"✅ Server renamed to <b>{html_esc(result)}</b> (<code>{html_esc(primary_ip())}</code>).")
            else:
                send_msg(f"❌ {html_esc(result)}")
        return

    if cmd == "/help":
        target = args[0] if args else ""
        if not matches_target(target):
            return
        dname = display_name()
        send_msg(
            f"🤖 <b>GRE Tunnel Control ({html_esc(dname)} | <code>{html_esc(primary_ip())}</code>)</b>\n\n"
            "<b>Interactive Panel:</b>\n"
            "• <code>/menu</code> [host|ip] — Status + single Manage button\n"
            "• <code>/tunnels</code> [host|ip] — Tunnel management panel\n"
            "• <code>/rename</code> &lt;host|ip&gt; &lt;New Name&gt; — Rename server (<code>/</code> resets)\n\n"
            "<b>Monitoring (all servers or single):</b>\n"
            "• <code>/status</code> | <code>/checkup</code> | <code>/doctor</code> [host|all]\n"
            "• <code>/resources</code> | <code>/net</code> | <code>/health</code> [host|all]\n\n"
            "<b>Single &amp; Multi Tunnel Control:</b>\n"
            "• <code>/start_tunnel</code> | <code>/stop_tunnel</code> | <code>/restart</code> &lt;host|all&gt; [peer#|all]\n"
            "• <code>/ping</code> | <code>/jitter</code> | <code>/mtu</code> &lt;host|all&gt; &lt;peer#&gt;\n"
            "• <code>/switch</code> &lt;host|all&gt; &lt;peer#&gt; &lt;mode&gt;\n"
            "• <code>/logs</code> | <code>/peer</code> | <code>/ports</code> &lt;host&gt; &lt;peer#&gt;\n"
            "• <code>/portadd</code> | <code>/portdel</code> &lt;host&gt; &lt;peer#&gt; &lt;tcp|udp|both&gt; &lt;ip&gt; &lt;ports&gt;\n\n"
            "<b>Server Maintenance:</b>\n"
            "• <code>/automtu</code> | <code>/fixip</code> | <code>/update</code> | <code>/cleandisk</code> [host|all]\n"
            "• <code>/reboot</code> &lt;host&gt; confirm"
        )
        return

    simple_map = {
        "/status": "status",
        "/all": "status",
        "/checkup": "checkup",
        "/doctor": "doctor",
        "/tunnels": "tlist",
        "/resources": "sys_res",
        "/net": "sys_net",
        "/health": "sys_health",
        "/automtu": "automtu",
        "/fixip": "fixip",
        "/update": "update",
        "/cleandisk": "clean",
    }
    if cmd in simple_map:
        target = args[0] if args else ""
        if matches_target(target):
            execute_action(simple_map[cmd])
        return

    if cmd in ("/start_tunnel", "/stop_tunnel", "/restart"):
        if not args:
            return
        target = args[0]
        peer = args[1] if len(args) > 1 else "all"
        if not matches_target(target):
            return
        if peer.lower() == "all":
            act = {"/start_tunnel": "sall", "/stop_tunnel": "dall", "/restart": "rall"}[cmd]
            execute_action(act)
        elif valid_peer_tok(peer):
            act = {"/start_tunnel": "tstart", "/stop_tunnel": "tstop", "/restart": "trestart"}[cmd]
            execute_action(act, peer)
        return

    if cmd in ("/ping", "/jitter", "/mtu", "/logs", "/peer", "/ports"):
        if len(args) < 2:
            return
        target, peer = args[0], args[1]
        if matches_target(target) and valid_peer_tok(peer):
            act = {
                "/ping": "tping", "/jitter": "tjitter", "/mtu": "tmtu",
                "/logs": "tlogs", "/peer": "tpeer", "/ports": "tports",
            }[cmd]
            execute_action(act, peer)
        return

    if cmd == "/switch":
        if len(args) < 3:
            return
        target, peer, mode = args[0], args[1], args[2].lower()
        if matches_target(target) and valid_peer_tok(peer) and mode in VALID_MODES:
            execute_action("tsw", peer, mode)
        return

    if cmd in ("/portadd", "/portdel"):
        if len(args) < 5:
            return
        target, peer, proto, ip_addr, ports = args[0], args[1], args[2].lower(), args[3], args[4]
        if not (matches_target(target) and valid_peer_tok(peer)):
            return
        sub = "port-add" if cmd == "/portadd" else "port-remove"
        cmd_args = peer_prefix(peer) + [sub, proto, ip_addr, ports]
        if cmd == "/portadd" and len(args) >= 6:
            cmd_args.append(args[5])
        run_and_reply(f"{sub} #{peer}", cmd_args, timeout=30)
        return

    if cmd == "/reboot":
        if len(args) >= 2 and args[1].lower() == "confirm" and matches_target(args[0]) and args[0].lower() not in ("all", "*"):
            execute_action("reboot_go")
        elif len(args) >= 1 and matches_target(args[0]) and args[0].lower() not in ("all", "*"):
            execute_action("reboot_ask")
        return

def handle_callback(cb):
    msg_obj = cb.get("message") or {}
    cid = str((msg_obj.get("chat") or {}).get("id", ""))
    if cid != allowed_chat:
        return
    msg_id = msg_obj.get("message_id")
    data = (cb.get("data") or "").strip()
    cb_id = cb.get("id", "")
    if not data or data == "noop":
        _worker_pool.submit(answer_cb, cb_id)
        return
    parts = data.split(":")
    if parts[0] == "a" and len(parts) >= 2:
        _worker_pool.submit(answer_cb, cb_id, f"Running {parts[1]} on ALL servers...")
        execute_action(parts[1], parts[2] if len(parts) > 2 else "", parts[3] if len(parts) > 3 else "")
    elif parts[0] == "s" and len(parts) >= 3:
        if parts[1] != server_id:
            return
        _worker_pool.submit(answer_cb, cb_id, f"{display_name()}: {parts[2]}")
        execute_action(
            parts[2],
            parts[3] if len(parts) > 3 else "",
            parts[4] if len(parts) > 4 else "",
            edit_msg_id=msg_id,
        )

def poll_interval():
    # Adaptive polling: ultra-snappy (0.35-0.55s) for 25s after any tap/message, then 1.1-1.7s idle
    if time.time() - last_activity_ts < 25.0:
        return random.uniform(0.35, 0.55)
    return random.uniform(1.1, 1.7)

last_id = load_last_id()
if last_id == 0:
    try:
        r = api_call("getUpdates", {"limit": 50, "timeout": 0}, timeout=8, for_poll=True)
        updates = r.get("result") or []
        if updates:
            last_id = max(u.get("update_id", 0) for u in updates)
            save_last_id(last_id)
    except Exception:
        pass

while True:
    try:
        r = api_call("getUpdates", {"limit": 50, "timeout": 0}, timeout=8, for_poll=True)
        updates = r.get("result") or []
        if len(updates) >= 45:
            trim_offset = updates[-10].get("update_id", 0)
            if trim_offset > 0:
                try:
                    api_call("getUpdates", {"offset": trim_offset, "limit": 1, "timeout": 0}, timeout=6, for_poll=True)
                except Exception:
                    pass
        for u in updates:
            uid = u.get("update_id", 0)
            if uid <= last_id:
                continue
            last_id = uid
            save_last_id(last_id)
            mark_active()
            if "callback_query" in u:
                _worker_pool.submit(handle_callback, u["callback_query"])
                continue
            msg = u.get("message") or u.get("channel_post") or {}
            cid = str((msg.get("chat") or {}).get("id", ""))
            if cid != allowed_chat:
                continue
            text = (msg.get("text") or "").strip()
            if text:
                _worker_pool.submit(handle_message, text)
    except Exception:
        pass
    time.sleep(poll_interval())
PY
}
install_monitoring_services() (
    (( EUID == 0 )) || die 'Run with sudo to install monitoring & Telegram services.'
    require_systemd
    lock_changes /run/gre-tunnel-monitor.lock || die 'Could not lock monitoring setup.'
    local helper=$script_dir/monitor.sh stage='' helper_stage='' file
    for file in "$unit_dir/$watchdog_unit" "$unit_dir/$watchdog_timer" \
                "$unit_dir/$report_unit" "$unit_dir/$report_timer" \
                "$unit_dir/$tgbot_unit"; do
        [[ ! -e $file && ! -L $file ]] || managed_file "$file" || die "Monitoring setup cannot replace $file."
    done

    if cmp -s -- "${BASH_SOURCE[0]}" "$helper" &&
       managed_file "$unit_dir/$watchdog_timer" && systemctl is-active --quiet "$watchdog_timer" 2>/dev/null &&
       managed_file "$unit_dir/$report_timer" && systemctl is-active --quiet "$report_timer" 2>/dev/null &&
       managed_file "$unit_dir/$tgbot_unit" && systemctl is-active --quiet "$tgbot_unit" 2>/dev/null; then
        return 0
    fi

    trap '
        rm -f -- "$helper_stage"
        if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    ' EXIT
    install -d -m 0755 -- "$script_dir" "$watchdog_dir" /etc/gre-tunnel || return 1
    local main_src
    main_src=$(realpath -e -- "${BASH_SOURCE[0]}" 2>/dev/null || true)
    if [[ -n $main_src && $main_src != "$script_dir"/* ]]; then
        printf '%s\n' "$main_src" > /etc/gre-tunnel/script-path 2>/dev/null || true
    fi
    stage=$(mktemp -d -- "$unit_dir/.monitor.XXXXXX") || return 1
    helper_stage=$(mktemp -- "$helper.XXXXXX") || return 1
    install -m 0644 -- "${BASH_SOURCE[0]}" "$helper_stage" || return 1

    cat > "$stage/$watchdog_unit" <<EOF || return 1
$unit_marker
[Unit]
Description=GRE Tunnel Dead-Tunnel Watchdog & Auto-Recovery
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $helper _watchdog
EOF

    cat > "$stage/$watchdog_timer" <<EOF || return 1
$unit_marker
[Unit]
Description=Run GRE Tunnel watchdog every 60 seconds

[Timer]
OnBootSec=45s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF

    cat > "$stage/$report_unit" <<EOF || return 1
$unit_marker
[Unit]
Description=GRE Tunnel 6-Hour Tehran Checkup Report (Telegram)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $helper telegram-report
EOF

    # 00:00, 06:00, 12:00, 18:00 Asia/Tehran (UTC+03:30) == 20:30, 02:30, 08:30, 14:30 UTC
    cat > "$stage/$report_timer" <<EOF || return 1
$unit_marker
[Unit]
Description=Send GRE Tunnel Telegram checkup every 6 hours (Tehran time)

[Timer]
OnCalendar=*-*-* 02:30,08:30,14:30,20:30:00 UTC
RandomizedDelaySec=20s
Persistent=true

[Install]
WantedBy=timers.target
EOF

    cat > "$stage/$tgbot_unit" <<EOF || return 1
$unit_marker
[Unit]
Description=GRE Tunnel Telegram Status Bot Listener
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=/bin/bash $helper _telegram-bot
Restart=always
RestartSec=10s

[Install]
WantedBy=multi-user.target
EOF

    chmod 0644 "$stage/$watchdog_unit" "$stage/$watchdog_timer" "$stage/$report_unit" "$stage/$report_timer" "$stage/$tgbot_unit" &&
        mv -fT -- "$helper_stage" "$helper" &&
        mv -fT -- "$stage/$watchdog_unit" "$unit_dir/$watchdog_unit" &&
        mv -fT -- "$stage/$watchdog_timer" "$unit_dir/$watchdog_timer" &&
        mv -fT -- "$stage/$report_unit" "$unit_dir/$report_unit" &&
        mv -fT -- "$stage/$report_timer" "$unit_dir/$report_timer" &&
        mv -fT -- "$stage/$tgbot_unit" "$unit_dir/$tgbot_unit" &&
        systemctl daemon-reload &&
        systemctl enable --now "$watchdog_timer" "$report_timer" >/dev/null 2>&1 &&
        systemctl enable "$tgbot_unit" >/dev/null 2>&1 &&
        systemctl restart "$tgbot_unit" >/dev/null 2>&1 || die 'Could not activate monitoring services.'

    if [[ ${1-} != quiet ]]; then
        printf 'Monitoring active: Watchdog (60s), 6-hour Tehran Telegram checkup (00:00/06:00/12:00/18:00 IRST), and Telegram /status bot.\n'
    fi
)

doctor() {
    local ui_color='' plain=false edge mod loaded_mods=''
    local fw4 fw6 rpf cc qdisc ct_cur ct_max ufw_st nft_cnt mss_cnt ss_st
    local number data label state boot local_ep remote_ep in_loc in_peer mode
    local mtu_v qd_v ul_ok in_ok ipsec_st prof_v
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local -a mods=(ip_gre ip6_gre fou vxlan geneve l2tp_eth sit ipip ip6_tunnel)

    if [[ ${1-} == --plain ]]; then plain=true; fi
    if [[ $plain == false ]]; then ui_terminal_style; fi
    edge=$(ui_text heading '|')

    printf '\n  %s\n' "$(ui_text heading "+-- GRE Tunnel Doctor (${HOSTNAME:-Unknown}) --")"

    fw4=$(forwarding_state net.ipv4.ip_forward)
    fw6=$(forwarding_state net.ipv6.conf.all.forwarding)
    rpf=$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || printf '?')
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf '?')
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || printf '?')
    ct_cur=$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || printf '-')
    ct_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || printf '-')
    printf '  %s  %-16s %s\n' "$edge" 'Kernel' "$(uname -r 2>/dev/null || printf '?')"
    printf '  %s  %-16s IPv4=%s  IPv6=%s  rp_filter=%s\n' "$edge" 'Forwarding' "$fw4" "$fw6" "$rpf"
    printf '  %s  %-16s CC=%s  qdisc=%s  conntrack=%s/%s\n' "$edge" 'TCP / NAT' "$cc" "$qdisc" "$ct_cur" "$ct_max"

    for mod in "${mods[@]}"; do
        if grep -q "^${mod} " /proc/modules 2>/dev/null || modinfo "$mod" >/dev/null 2>&1; then
            loaded_mods+="${loaded_mods:+ }${mod}"
        else
            loaded_mods+="${loaded_mods:+ }!${mod}"
        fi
    done
    printf '  %s  %-16s %s\n' "$edge" 'Modules' "$loaded_mods"

    if ufw_is_active; then ufw_st='Active'; else ufw_st='Inactive'; fi
    nft_cnt=$(nft list tables 2>/dev/null | grep -c 'gre_ports_' || true)
    mss_cnt=$(iptables -t mangle -S 2>/dev/null | grep -c 'gre-tunnel-mss-' || true)
    if command -v ipsec >/dev/null 2>&1; then ss_st='Installed'; else ss_st='Not installed'; fi
    printf '  %s  %-16s UFW=%s  nft_port_tables=%s  MSS_rules=%s  strongSwan=%s\n' \
        "$edge" 'Firewall/IPsec' "$ufw_st" "$nft_cnt" "$mss_cnt" "$ss_st"

    local wd_st rp_st tb_st tr_st au_st
    wd_st=$(systemctl is-active "$watchdog_timer" 2>/dev/null || printf 'inactive')
    rp_st=$(systemctl is-active "$report_timer" 2>/dev/null || printf 'inactive')
    tb_st=$(systemctl is-active "$tgbot_unit" 2>/dev/null || printf 'inactive')
    tr_st=$(systemctl is-active "$traffic_timer" 2>/dev/null || printf 'inactive')
    au_st=$(auto_update_state)
    printf '  %s  %-16s Watchdog=%s  6h-Report=%s  TG-Bot=%s  Traffic=%s  AutoUpdate=%s\n' \
        "$edge" 'Services' "$wd_st" "$rp_st" "$tb_st" "$tr_st" "$au_st"

    printf '  %s\n' "$edge"
    local t_count=0
    for number in $(list_tunnels); do
        ((t_count += 1))
        (
            if [[ $number != legacy ]]; then select_peer "$number"; fi
            data=$(tunnel_info) || exit 0
            read -r label state boot local_ep remote_ep in_loc in_peer mode <<< "$data"
            read_saved_tunnel "$unit_file" || true
            prof_v=${saved_profile:-normal}
            mtu_v=$(link_mtu "$interface" 2>/dev/null || printf '-')
            qd_v=$(tc qdisc show dev "$interface" 2>/dev/null | awk 'NR==1 { print $2 }' || printf '-')
            ul_ok='FAIL'; in_ok='FAIL'
            if LC_ALL=C timeout -k 1s 2s ping -n -q -c 1 -W 1 "$remote_ep" >/dev/null 2>&1; then ul_ok='OK'; fi
            if [[ $state == Connected ]] && LC_ALL=C timeout -k 1s 2s ping -4 -n -q -I "$interface" -c 1 -W 1 "$in_peer" >/dev/null 2>&1; then in_ok='OK'; fi
            ipsec_st=''
            if [[ -n ${saved_ipsec:-} ]]; then
                local cname="gre_tunnel_${interface//-/_}"
                if command -v ipsec >/dev/null 2>&1 && ipsec status "$cname" 2>/dev/null | grep -q 'ESTABLISHED'; then
                    ipsec_st='  IPsec=ESTABLISHED'
                else
                    ipsec_st='  IPsec=DOWN'
                fi
            fi
            printf '  %s  #%-4s %-9s %-12s Profile=%-6s MTU=%-4s qdisc=%-8s Underlay=%-4s Tunnel=%-4s%s\n' \
                "$edge" "$label" "$mode" "$state" "$prof_v" "$mtu_v" "${qd_v:-none}" "$ul_ok" "$in_ok" "$ipsec_st"
        )
    done
    if (( t_count == 0 )); then
        printf '  %s  No tunnels configured yet.\n' "$edge"
    fi
    printf '  %s\n' "$(ui_text heading '+-------------------------------------------------------------------------')"
}

update_script() (
    local current download='' backup='' ref_data commit url
    local ref_url="https://api.github.com/repos/majicplay/gre-tunnel/git/ref/heads/main?update=$(date +%s)-$RANDOM"
    (( EUID == 0 )) || die 'Run the dashboard with sudo to update the script.'
    command -v curl >/dev/null || die 'Install curl to download script updates.'
    current=$(realpath -e -- "${BASH_SOURCE[0]}") || die 'Save gre-tunnel.sh as a local file before updating it.'
    [[ -f $current && -r $current ]] || die 'Run the update from your saved script file.'
    lock_changes /run/gre-tunnel-update.lock || die 'Could not lock the script update.'
    trap 'rm -f -- "$download" "$backup"' EXIT
    download=$(mktemp -- "$current.update.XXXXXX") || die 'Could not stage the download.'
    printf 'Downloading gre-tunnel.sh from majicplay/gre-tunnel...\n'
    ref_data=$(curl --fail --silent --show-error --proto '=https' --header 'Cache-Control: no-cache' \
        --connect-timeout 10 --max-time 15 "$ref_url") || die 'Could not look up the latest GitHub commit.'
    commit=$(sed -nE 's/^[[:blank:]]*"sha"[[:blank:]]*:[[:blank:]]*"([a-f0-9]{40})",?[[:space:]]*$/\1/p' <<< "$ref_data")
    [[ $commit =~ ^[a-f0-9]{40}$ ]] || die 'GitHub did not return a valid commit ID.'
    url=https://raw.githubusercontent.com/majicplay/gre-tunnel/$commit/gre-tunnel.sh
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --header 'Cache-Control: no-cache' \
        --connect-timeout 10 --max-time 60 --output "$download" "$url" || die 'Download failed. Try again later.'
    if ! grep -Fxq '#!/usr/bin/env bash' "$download" || ! grep -Fxq 'owner=gre-tunnel.sh' "$download" ||
       ! grep -Eq '^menu[[:blank:]]*\([[:blank:]]*\)[[:blank:]]*[{(]' "$download"; then
        die 'The download is missing the expected gre-tunnel.sh markers.'
    fi
    "$BASH" -n "$download" || die 'The downloaded script contains a Bash syntax error.'
    if cmp -s -- "$current" "$download"; then
        printf 'The script is already up to date.\n'
        "$BASH" "$current" setup-monitoring >/dev/null 2>&1 || true
        return 0
    fi
    backup=$(mktemp -- "$current.backup.XXXXXX") || die 'Could not prepare a backup.'
    cp -p -- "$current" "$backup" || die 'Could not back up the current script.'
    chown --reference="$current" -- "$download" && chmod --reference="$current" -- "$download" ||
        die 'Could not preserve the script ownership and permissions.'
    mv -fT -- "$backup" "$current.previous" || die 'Could not save the backup.'
    mv -fT -- "$download" "$current" || die 'Could not replace the script.'
    printf 'Updated %s\nBackup saved to %s.previous\n' "$current" "$current"
    "$BASH" "$current" setup-monitoring || true
)

auto_update_state() {
    if managed_file "$unit_dir/$auto_update_timer" &&
        systemctl is-enabled --quiet "$auto_update_timer" 2>/dev/null &&
        systemctl is-active --quiet "$auto_update_timer" 2>/dev/null; then
        printf 'On'
    else
        printf 'Off'
    fi
}

enable_auto_update() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to configure auto-update.'
    require_systemd
    command -v curl >/dev/null || die 'Install curl to enable automatic script updates.'
    local current stage='' file
    current=$(realpath -e -- "${BASH_SOURCE[0]}") || die 'Save gre-tunnel.sh as a local file before enabling auto-update.'
    [[ -f $current && -r $current ]] || die 'Run auto-update setup from your saved script file.'
    lock_changes /run/gre-tunnel-update.lock || die 'Could not lock script update settings.'
    for file in "$unit_dir/$auto_update_unit" "$unit_dir/$auto_update_timer"; do
        [[ ! -e $file && ! -L $file ]] || managed_file "$file" || die "Auto-update cannot replace $file."
    done
    trap 'if [[ -n $stage ]]; then rm -f -- "$stage/$auto_update_unit" "$stage/$auto_update_timer"; rmdir -- "$stage"; fi' EXIT
    stage=$(mktemp -d -- "$unit_dir/.update-timer.XXXXXX") || die 'Could not stage auto-update units.'
    cat > "$stage/$auto_update_unit" <<EOF || die 'Could not write the auto-update service.'
$unit_marker
[Unit]
Description=Daily auto-update for gre-tunnel.sh
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $current update-script
EOF
    cat > "$stage/$auto_update_timer" <<EOF || die 'Could not write the auto-update timer.'
$unit_marker
[Unit]
Description=Check for gre-tunnel.sh updates every 1 day

[Timer]
OnCalendar=daily
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 0644 "$stage/$auto_update_unit" "$stage/$auto_update_timer" &&
        mv -fT -- "$stage/$auto_update_unit" "$unit_dir/$auto_update_unit" &&
        mv -fT -- "$stage/$auto_update_timer" "$unit_dir/$auto_update_timer" &&
        systemctl daemon-reload &&
        systemctl enable --now "$auto_update_timer" || die 'Could not enable the daily auto-update timer.'
    printf 'Daily auto-update enabled (runs every 1 day for %s).\n' "$current"
)

disable_auto_update() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to configure auto-update.'
    require_systemd
    lock_changes /run/gre-tunnel-update.lock || die 'Could not lock script update settings.'
    local file
    if [[ ! -e $unit_dir/$auto_update_timer && ! -L $unit_dir/$auto_update_timer &&
          ! -e $unit_dir/$auto_update_unit && ! -L $unit_dir/$auto_update_unit ]]; then
        printf 'Auto-update timer is not installed.\n'
        return 0
    fi
    for file in "$unit_dir/$auto_update_unit" "$unit_dir/$auto_update_timer"; do
        [[ ! -e $file && ! -L $file ]] || managed_file "$file" || die "Auto-update cannot remove $file."
    done
    systemctl disable --now "$auto_update_timer" 2>/dev/null || true
    rm -f -- "$unit_dir/$auto_update_timer" "$unit_dir/$auto_update_unit" || die 'Could not remove auto-update files.'
    systemctl daemon-reload
    printf 'Daily auto-update disabled.\n'
)

auto_update_command() {
    case ${1:-status} in
        on) enable_auto_update ;;
        off) disable_auto_update ;;
        status)
            printf 'Daily auto-update (1 day): %s\n' "$(auto_update_state)"
            if [[ $(auto_update_state) == On ]]; then
                systemctl list-timers --no-pager --all "$auto_update_timer" 2>/dev/null || true
            fi
            ;;
        *) die 'Usage: auto-update [on|off|status]' ;;
    esac
}

auto_update_menu() {
    local choice state ui_selected_key=''
    state=$(auto_update_state)
    printf '\nAuto-update timer  /  %s\n  Status: %s (period: 1 day)\n' "${HOSTNAME:-Unknown}" "$state"
    ui_menu_select 'Auto-update options' \
        '1:Enable daily auto-update (every 1 day)' \
        '2:Disable auto-update' \
        '3:Check and update now' \
        '0:Back' || return 0
    choice=$ui_selected_key
    case $choice in
        1) enable_auto_update ;;
        2) disable_auto_update ;;
        3) update_script ;;
        0|'') return 0 ;;
        *) die 'Choose an auto-update option from the menu.' ;;
    esac
}

safe_reboot() {
    (( EUID == 0 )) || die 'Run the dashboard with sudo to reboot the server.'
    local answer
    if [[ -t 0 && ${1-} != --yes ]]; then
        printf '\nSafe reboot on %s:\n  - Saves latest tunnel traffic counters\n  - Syncs disk buffers\n  - Disconnects SSH and restarts the server\n' "${HOSTNAME:-this server}"
        read -r -p 'Reboot this server now? [y/N] ' answer || return 0
        [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
    fi
    printf 'Saving tunnel traffic counters and syncing disks...\n'
    collect_tunnel_counters 2>/dev/null || true
    sync || true
    printf 'Rebooting %s...\n' "${HOSTNAME:-this server}"
    if command -v systemctl >/dev/null && systemctl show --property=Version --value >/dev/null 2>&1; then
        systemctl reboot
    elif command -v reboot >/dev/null; then
        reboot
    else
        die 'Neither systemctl nor reboot is available on this server.'
    fi
}

managed_shortcut() {
    [[ -f $shortcut_file && ! -L $shortcut_file ]] && grep -Fxq "$shortcut_marker" "$shortcut_file"
}

shortcut_state() {
    if managed_shortcut && [[ -x $shortcut_file ]]; then
        printf 'On'
    else
        printf 'Off'
    fi
}

install_shortcut() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to install the global gre shortcut.'
    local current temp=''
    current=$(realpath -e -- "${BASH_SOURCE[0]}") || die 'Save gre-tunnel.sh as a local file before installing the shortcut.'
    [[ -f $current && -r $current ]] || die 'Run shortcut install from your saved script file.'
    lock_changes /run/gre-tunnel-shortcut.lock || die 'Could not lock shortcut settings.'
    if [[ -e $shortcut_file || -L $shortcut_file ]]; then
        managed_shortcut || die "$shortcut_file already exists and is managed outside this script."
    fi
    install -d -m 0755 -- "${shortcut_file%/*}" || die "Could not create ${shortcut_file%/*}."
    trap 'rm -f -- "$temp"' EXIT
    temp=$(mktemp -- "${shortcut_file}.XXXXXX") || die 'Could not stage the gre shortcut.'
    cat > "$temp" <<EOF || die 'Could not write the gre shortcut.'
#!/usr/bin/env bash
$shortcut_marker
set -euo pipefail
target=$(printf '%q' "$current")
if [[ ! -r \$target ]]; then
    printf 'Error: %s not found.\n' "\$target" >&2
    exit 1
fi
if (( EUID != 0 )) && [[ \${1-} != -h && \${1-} != --help ]]; then
    exec sudo bash "\$target" "\$@"
fi
exec bash "\$target" "\$@"
EOF
    chmod 0755 "$temp" && mv -fT -- "$temp" "$shortcut_file" || die "Could not install $shortcut_file."
    printf 'Global shortcut installed at %s -> %s\nYou can now run "gre" from any directory.\n' "$shortcut_file" "$current"
)

remove_shortcut() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to remove the global gre shortcut.'
    lock_changes /run/gre-tunnel-shortcut.lock || die 'Could not lock shortcut settings.'
    if [[ ! -e $shortcut_file && ! -L $shortcut_file ]]; then
        printf 'Global gre shortcut is not installed.\n'
        return 0
    fi
    managed_shortcut || die "$shortcut_file is managed outside this script."
    rm -f -- "$shortcut_file" || die "Could not remove $shortcut_file."
    printf 'Global gre shortcut removed.\n'
)

shortcut_command() {
    case ${1:-status} in
        install|on) install_shortcut ;;
        remove|off) remove_shortcut ;;
        status)
            printf 'Global gre shortcut (%s): %s\n' "$shortcut_file" "$(shortcut_state)"
            ;;
        *) die 'Usage: shortcut [install|remove|status]' ;;
    esac
}

shortcut_menu() {
    local choice state ui_selected_key=''
    state=$(shortcut_state)
    printf '\nGlobal gre shortcut  /  %s\n  Status: %s (%s)\n' "${HOSTNAME:-Unknown}" "$state" "$shortcut_file"
    ui_menu_select 'Shortcut options' \
        '1:Install global "gre" command' \
        '2:Remove global "gre" command' \
        '0:Back' || return 0
    choice=$ui_selected_key
    case $choice in
        1) install_shortcut ;;
        2) remove_shortcut ;;
        0|'') return 0 ;;
        *) die 'Choose a shortcut option from the menu.' ;;
    esac
}

auto_fix_ip_if_needed() {
    (( EUID == 0 )) || return 0
    local file family need_fix=false
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    for file in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        read_saved_tunnel "$file" || continue
        family=$(endpoint_family "$saved_local") || continue
        if [[ -z $(ip -o "$family" address show to "$saved_local" 2>/dev/null) ]]; then
            need_fix=true
            break
        fi
    done
    if [[ $need_fix == true ]]; then
        fix_ip_change --yes >/dev/null 2>&1 || true
    fi
}

ensure_auto_defaults() {
    (( EUID == 0 )) || return 0
    local current
    current=$(realpath -e -- "${BASH_SOURCE[0]}" 2>/dev/null) || return 0
    [[ -f $current && -r $current && $current != "$script_dir"/* ]] || return 0
    if ! { managed_shortcut && [[ -x $shortcut_file ]] && grep -Fq "target=$(printf '%q' "$current")" "$shortcut_file"; }; then
        install_shortcut >/dev/null 2>&1 || true
    fi
    if ! { [[ $(auto_update_state) == On ]] && managed_file "$unit_dir/$auto_update_unit" &&
        grep -Fxq "ExecStart=/bin/bash $current update-script" "$unit_dir/$auto_update_unit"; }; then
        enable_auto_update >/dev/null 2>&1 || true
    fi
    if compgen -G "$ports_dir/*.rules" >/dev/null 2>&1; then
        ensure_nftables_enabled
    fi
    ensure_speed_listeners || true
    ensure_ufw_rules || true
    auto_fix_ip_if_needed || true
    install_monitoring_services quiet || true
}

ensure_speed_listeners() {
    (( EUID == 0 )) || return 0
    command -v iperf3 >/dev/null 2>&1 || return 0
    command -v systemctl >/dev/null 2>&1 && systemctl show --property=Version --value >/dev/null 2>&1 || return 0
    local number peer_option
    for number in $(list_tunnels); do
        (
            peer_option=''
            if [[ $number != legacy ]]; then
                select_peer "$number"
                peer_option=" --peer $number"
            fi
            managed_file "$unit_file" || exit 0
            [[ -f $installed_script ]] || exit 0
            if ! { managed_file "$speed_unit_file" && systemctl is-enabled --quiet "$speed_service" 2>/dev/null && systemctl is-active --quiet "$speed_service" 2>/dev/null; }; then
                install_speed_service "$peer_option" >/dev/null 2>&1 || true
            fi
        ) || true
    done
}

fix_ip_one() (
    local new_local=$1 old_local=$2
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local staged='' backup='' script_tmp='' script_backup='' rules_staged='' rules_backup=''
    local was_active=false port_active=false speed_active=false rollback=false ports_updated=false
    local rules=$ports_dir/$interface.rules
    local -a args=()

    lock_changes /run/gre-tunnel-service.lock
    lock_changes /run/gre-tunnel-ports.lock
    read_saved_tunnel "$unit_file" || die "Could not read saved tunnel $service."
    [[ $saved_local == "$old_local" ]] || die "Saved local IP for $service changed; retry."
    args=("$saved_role" "$new_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu")
    if [[ $saved_type == vxlan || $saved_type == geneve ]]; then
        args+=("$saved_type" "$saved_vni" "$saved_port")
    elif [[ $saved_type == fou-gre || $saved_type == gue-ipip || $saved_type == l2tp ]]; then
        args+=("$saved_type" "$saved_port")
    elif [[ $saved_type == xgre || $saved_type == gretap || $saved_type == ipip || $saved_type == sit || $saved_type == isatap || $saved_type == erspan ]]; then
        args+=("$saved_type")
    fi
    if [[ -n $saved_a6 && -n $saved_b6 ]]; then
        args+=(ipv6 "$saved_a6" "$saved_b6")
    fi
    if [[ -n ${saved_ipsec:-} ]]; then
        args+=(ipsec "$saved_ipsec")
    fi
    if [[ ${saved_profile:-normal} == gaming ]]; then
        args+=(gaming)
    fi
    if systemctl is-active --quiet "$service"; then
        was_active=true
    elif systemctl is-enabled --quiet "$service" 2>/dev/null && check_traffic_limit 2>/dev/null; then
        was_active=true
    fi
    if systemctl is-active --quiet "$port_service" || systemctl is-enabled --quiet "$port_service" 2>/dev/null; then port_active=true; fi
    if systemctl is-active --quiet "$speed_service" || systemctl is-enabled --quiet "$speed_service" 2>/dev/null; then speed_active=true; fi
    (up --check "${args[@]}") || return 1

    trap '
        if [[ $rollback == true ]]; then
            systemctl stop "$service" 2>/dev/null || true
            (remove_interface) >/dev/null 2>&1 || true
            if [[ -n $script_backup && -f $script_backup ]]; then
                mv -fT -- "$script_backup" "$installed_script" 2>/dev/null || true
            fi
            if [[ $ports_updated == true && -n $rules_backup && -f $rules_backup ]]; then
                mv -fT -- "$rules_backup" "$rules" 2>/dev/null || true
            fi
            if cp -p -- "$backup" "$staged" && mv -fT -- "$staged" "$unit_file" &&
                systemctl daemon-reload &&
                { [[ $was_active == false ]] || systemctl start "$service"; } &&
                { [[ $port_active == false ]] || systemctl start "$port_service"; } &&
                { [[ $speed_active == false ]] || systemctl start "$speed_service"; }; then
                printf "Restored previous IP settings for %s.\n" "$service" >&2
            fi
        fi
        rm -f -- "$staged" "$backup" "$script_tmp" "$script_backup" "$rules_staged" "$rules_backup"
    ' EXIT

    staged=$(mktemp -- "$unit_file.ipfix.XXXXXX") || return 1
    backup=$(mktemp -- "$unit_file.rollback.XXXXXX") || return 1
    cp -p -- "$unit_file" "$backup" || return 1
    awk -v settings="${args[*]}" '
        /^ExecStart=.* up / {
            sub(/ up .*/, " up " settings)
            replaced++
        }
        { print }
        END { if (replaced != 1) exit 1 }
    ' "$backup" > "$staged" && chmod --reference="$backup" "$staged" || die "Could not stage IP update for $service."

    install -d -m 0755 -- "${installed_script%/*}" || die 'Could not create the service script directory.'
    if [[ -f $installed_script ]]; then
        script_backup=$(mktemp -- "${installed_script}.rollback.XXXXXX") || return 1
        cp -p -- "$installed_script" "$script_backup" || return 1
    fi
    script_tmp=$(mktemp -- "${installed_script}.XXXXXX") || return 1
    install -m 0644 -- "${BASH_SOURCE[0]}" "$script_tmp" || die 'Could not stage the updated tunnel helper script.'

    if [[ -s $rules ]] && ipv4 "$old_local" && ipv4 "$new_local" &&
        awk -v old="$old_local" '$2 == old { found = 1 } END { exit !found }' "$rules"; then
        rules_backup=$(mktemp -- "$rules.rollback.XXXXXX") || return 1
        rules_staged=$(mktemp -- "$rules.ipfix.XXXXXX") || return 1
        cp -p -- "$rules" "$rules_backup" || return 1
        awk -v old="$old_local" -v new="$new_local" '{ if ($2 == old) $2 = new; print }' "$rules_backup" > "$rules_staged" || return 1
        chmod --reference="$rules_backup" "$rules_staged" || return 1
        ports_updated=true
    fi

    rollback=true
    if [[ $was_active == true ]]; then
        systemctl stop "$service" || true
    fi
    (remove_interface) >/dev/null 2>&1 || true
    mv -fT -- "$script_tmp" "$installed_script" || return 1
    mv -fT -- "$staged" "$unit_file" || return 1
    if [[ $ports_updated == true ]]; then
        mv -fT -- "$rules_staged" "$rules" || return 1
        rm -f -- "$ports_dir/$interface.undo" || true
    fi
    systemctl daemon-reload || die "Could not reload systemd for $service."
    if [[ $was_active == true ]]; then
        systemctl start "$service" &&
            { [[ $port_active == false ]] || systemctl reload-or-restart "$port_service"; } &&
            { [[ $speed_active == false ]] || systemctl start "$speed_service"; } ||
            die "Could not restart $service with new IP $new_local."
    fi
    rollback=false
    printf 'Tunnel #%s (%s): updated local IP %s -> %s%s.\n' "$peer_number" "$interface" "$old_local" "$new_local"         "$([[ $ports_updated == true ]] && printf ' (port forwarding rules updated)' || true)"
)

fix_ip_change() {
    (( EUID == 0 )) || die 'Run this command with sudo to auto-fix tunnel IPs.'
    require_systemd
    local auto_yes=false file number family detected candidates new_local answer
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port saved_a6 saved_b6 saved_ipsec saved_profile
    local total_saved=0 stale_count=0 fixed_count=0 failed=0
    local -a plan_numbers=() plan_old=() plan_new=()

    if [[ ${1-} == --yes ]]; then auto_yes=true; fi

    for file in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        read_saved_tunnel "$file" || continue
        ((total_saved += 1))
        if [[ $file == "$unit_dir/gre-tunnel.service" ]]; then
            number=legacy
        else
            number=${file##*iran}
            number=${number%.service}
            valid_peer_number "$number" || continue
        fi
        family=$(endpoint_family "$saved_local") || continue
        if [[ -n $(ip -o "$family" address show to "$saved_local" 2>/dev/null) ]]; then
            printf 'Tunnel #%s: local IP %s is still assigned (OK).\n' "$number" "$saved_local"
            continue
        fi
        ((stale_count += 1))
        detected=$(detect_endpoint "$family" "$saved_remote") || detected=''
        if [[ -z $detected ]]; then
            candidates=$(host_addresses "$family")
            detected=${candidates%%,*}
        fi
        if [[ -z $detected ]]; then
            printf 'Tunnel #%s: old IP %s is missing, and no replacement %s IP was found.\n'                 "$number" "$saved_local" "${family#-}" >&2
            failed=1
            continue
        fi
        plan_numbers+=("$number")
        plan_old+=("$saved_local")
        plan_new+=("$detected")
    done

    if (( total_saved == 0 )); then
        printf 'No saved tunnels found.\n'
        return 0
    fi
    if (( stale_count == 0 )); then
        printf '\nAll saved tunnel local IPs match this server. Nothing to fix.\n'
        return 0
    fi
    if (( ${#plan_numbers[@]} == 0 )); then
        die 'Could not detect a replacement IP for any affected tunnel.'
    fi

    printf '\nDetected IP change on %s tunnel(s):\n' "${#plan_numbers[@]}"
    local idx
    for idx in "${!plan_numbers[@]}"; do
        printf '  Tunnel #%-6s %s -> %s\n' "${plan_numbers[idx]}" "${plan_old[idx]}" "${plan_new[idx]}"
    done
    if [[ $auto_yes == false ]]; then
        if [[ ! -t 0 ]]; then
            die 'Pass --yes in a non-interactive shell to apply detected IP updates.'
        fi
        read -r -p 'Apply these IP updates and restart affected tunnels? [y/N] ' answer || return 0
        [[ ${answer,,} == y || ${answer,,} == yes ]] || return 0
    fi

    for idx in "${!plan_numbers[@]}"; do
        number=${plan_numbers[idx]}
        if (
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            fix_ip_one "${plan_new[idx]}" "${plan_old[idx]}"
        ); then
            ((fixed_count += 1))
        else
            failed=1
        fi
    done

    printf '\nUpdated %s of %s tunnel(s).\n' "$fixed_count" "${#plan_numbers[@]}"
    if (( fixed_count > 0 )); then
        printf 'Remember to update the peer endpoint IP on the remote server(s) as well (Tunnel controls -> 10 Edit tunnel or 14 Peer setup preview).\n'
    fi
    (( failed == 0 ))
}


cleanup_dashboard() {
    if [[ -n $network_job ]]; then wait "$network_job" 2>/dev/null || true; fi
    if [[ -n $traffic_job ]]; then wait "$traffic_job" 2>/dev/null || true; fi
    if [[ -n ${defaults_job:-} ]]; then wait "$defaults_job" 2>/dev/null || true; fi
    if [[ -n $ping_dir ]]; then rm -rf -- "$ping_dir"; fi
    ui_tty_restore
}

# Previously installed updaters recognize this entry point literally.
menu() {
    dashboard_menu
}

dashboard_menu() (
    [[ -t 0 ]] || die 'Open the menu in a terminal or use explicit arguments. See --help.'
    local choice number suggested action result network_info='' network_job='' notice='' ui_color='' ping_dir='' pending=''
    local dashboard_refresh=10 frame refresh_started remaining redraw=false columns traffic_job='' defaults_job=''
    local action_idx=0 ui_selected_key='' key='' seq='' idx match_idx act_count
    local -a action_keys=(1 2 3 4 5 6 7 8 M 0)
    local -a action_labels=(
        'Add on Kharej'
        'Add on Iran'
        'Tunnel controls'
        'Port forwarding'
        'Remove tunnel'
        'Update script'
        'Optimize server'
        'Benchmark all protocols'
        'More actions'
        'Exit'
    )
    local -a args tunnels
    act_count=${#action_keys[@]}
    ui_tty_save
    ui_terminal_style
    if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
        redraw=true
    fi
    ping_dir=$(mktemp -d 2>/dev/null) || ping_dir=''
    if [[ -n $ping_dir ]]; then
        trap cleanup_dashboard EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        (
            server_network_info > "$ping_dir/network-info.next" &&
                mv -f -- "$ping_dir/network-info.next" "$ping_dir/network-info"
        ) >/dev/null 2>&1 &
        network_job=$!
    fi
    if (( EUID == 0 )); then
        (ensure_auto_defaults) >/dev/null 2>&1 &
        defaults_job=$!
    fi
    while true; do
        refresh_started=$SECONDS
        if [[ -n $ping_dir && -f $ping_dir/network-info ]]; then
            network_info=$(<"$ping_dir/network-info")
        fi
        mapfile -t tunnels < <(list_tunnels)
        if (( EUID == 0 && ${#tunnels[@]} > 0 )) && [[ -n $ping_dir && -z $traffic_job ]]; then
            (
                install_traffic_collector > "$ping_dir/traffic-log" 2>&1 ||
                    printf 'Traffic totals unavailable. Check the %s systemd timer.\n' "$traffic_timer" > "$ping_dir/traffic-error"
            ) &
            traffic_job=$!
        fi
        columns=$(stty size <&0 2>/dev/null) || columns=''
        columns=${columns##* }
        if [[ ! $columns =~ ^[1-9][0-9]{0,4}$ ]]; then columns=${COLUMNS:-0}; fi
        if [[ ! $columns =~ ^[1-9][0-9]{0,4}$ ]]; then columns=0; fi
        frame=$(dashboard "$network_info" "$columns" "${tunnels[@]}")
        if [[ $redraw == true ]]; then printf '\e[H\e[2J'; fi
        printf '%s\n' "$frame"
        printf '\n%s %s\n' "$(ui_text heading Actions)" "$(ui_text muted '(Up/Down + Enter | type 1-8 / M / 0 | R: Refresh | Q: Exit)')"
        if [[ $redraw == true ]]; then
            for ((idx=0; idx<act_count; idx++)); do
                if (( idx == action_idx )); then
                    printf '  \e[1;36m> %-2s  %s\e[0m\n' "${action_keys[idx]}" "${action_labels[idx]}"
                else
                    printf '    %-2s  %s\n' "${action_keys[idx]}" "${action_labels[idx]}"
                fi
            done
        else
            for ((idx=0; idx<act_count; idx++)); do
                printf '  %-2s  %s\n' "${action_keys[idx]}" "${action_labels[idx]}"
            done
        fi
        local extra_lines=0
        if [[ -n $notice ]]; then printf '\n  %s\n' "$notice"; notice=''; ((extra_lines += 2)); fi
        if [[ -n $ping_dir && -s $ping_dir/traffic-error ]]; then
            printf '\n  %s\n' "$(<"$ping_dir/traffic-error")"
            rm -f -- "$ping_dir/traffic-error" || true
            ((extra_lines += 2))
        fi
        choice=''
        if [[ $redraw == true ]]; then
            printf 'Select: %s' "$pending"
            while true; do
                remaining=$((dashboard_refresh - (SECONDS - refresh_started)))
                if (( remaining < 1 )); then
                    break
                fi
                key=''
                result=0
                IFS= read -rsn1 -t "$remaining" key || result=$?
                if (( result != 0 )); then
                    if (( result <= 128 )); then printf '\n'; return 0; fi
                    break
                fi
                case $key in
                    '')
                        printf '\n'
                        if [[ -n $pending ]]; then
                            choice=$pending
                        else
                            choice=${action_keys[action_idx]}
                        fi
                        pending=''
                        break
                        ;;
                    $'\e')
                        seq=''
                        IFS= read -rsn1 -t 0.05 seq || seq=''
                        if [[ $seq == '[' || $seq == 'O' ]]; then
                            IFS= read -rsn1 -t 0.05 seq || seq=''
                            case $seq in
                                A) action_idx=$(( (action_idx - 1 + act_count) % act_count )); pending='' ;;
                                B) action_idx=$(( (action_idx + 1) % act_count )); pending='' ;;
                            esac
                        fi
                        ;;
                    $'\x7f'|$'\b')
                        if [[ -n $pending ]]; then pending=${pending%?}; fi
                        ;;
                    r|R)
                        if [[ -z $pending ]]; then
                            break
                        fi
                        ;;
                    q|Q)
                        if [[ -z $pending ]]; then
                            printf '\n'
                            return 0
                        fi
                        ;;
                    k|K)
                        if [[ -z $pending ]]; then
                            action_idx=$(( (action_idx - 1 + act_count) % act_count ))
                        fi
                        ;;
                    j|J)
                        if [[ -z $pending ]]; then
                            action_idx=$(( (action_idx + 1) % act_count ))
                        fi
                        ;;
                    [0-9a-zA-Z])
                        if (( ${#pending} < 4 )); then
                            pending+=$key
                            match_idx=-1
                            for ((idx=0; idx<act_count; idx++)); do
                                if [[ ${action_keys[idx],,} == "${pending,,}" ]]; then
                                    match_idx=$idx
                                    break
                                fi
                            done
                            if (( match_idx >= 0 )); then
                                action_idx=$match_idx
                            fi
                        fi
                        ;;
                esac
                # Redraw only the Actions list & Select prompt in place (no full-screen flicker)
                printf '\r\e[2K\e[%dA' "$((act_count + extra_lines))"
                for ((idx=0; idx<act_count; idx++)); do
                    printf '\r\e[2K'
                    if (( idx == action_idx )); then
                        printf '  \e[1;36m> %-2s  %s\e[0m\n' "${action_keys[idx]}" "${action_labels[idx]}"
                    else
                        printf '    %-2s  %s\n' "${action_keys[idx]}" "${action_labels[idx]}"
                    fi
                done
                if (( extra_lines > 0 )); then
                    printf '\e[%dB' "$extra_lines"
                fi
                printf '\r\e[2KSelect: %s' "$pending"
            done
            if [[ -z $choice ]]; then
                continue
            fi
        else
            remaining=$((dashboard_refresh - (SECONDS - refresh_started)))
            if (( remaining < 1 )); then remaining=1; fi
            result=0
            read -r -t "$remaining" -p "Select: $pending" choice || result=$?
            choice=$pending$choice
            if (( result != 0 )); then
                if (( result <= 128 )); then return 0; fi
                pending=$choice
                continue
            fi
            pending=''
        fi
        case ${choice,,} in
            1) choice=add-kharej ;;
            2) choice=add-iran ;;
            3) choice=controls ;;
            4) choice=ports ;;
            5) choice=remove ;;
            6) choice=update-script ;;
            7) choice=optimize-server ;;
            8) choice=bench-protocols ;;
            m)
                if ! ui_menu_select 'More actions'                     '1:Bandwidth'                     '2:IP forwarding'                     '3:DNS settings'                     '4:IPv6 on/off'                     '5:Disk & log cleaner'                     '6:Benchmark (Bench.sh)'                     '7:Cloudflare WARP (warp-yg)'                     '8:LightKnightBBR'                     '9:Media IP Check'                     '10:Benchmark all protocols'                     '11:Doctor (full diagnostics)'                     '12:Send Telegram checkup now'                     '0:Back'; then
                    continue
                fi
                choice=$ui_selected_key
                case ${choice,,} in
                    1) choice=bandwidth ;;
                    2) choice=forwarding ;;
                    3) choice=dns ;;
                    4) choice=ipv6 ;;
                    5) choice=clean-disk ;;
                    6) choice=benchmark ;;
                    7) choice=cf-warp ;;
                    8) choice=lightknight-bbr ;;
                    9) choice=media-ip-check ;;
                    10) choice=bench-protocols ;;
                    11) choice=doctor ;;
                    12) choice=telegram-report ;;
                    0|'') continue ;;
                    *) notice='Choose an option from More actions.'; continue ;;
                esac
                ;;
            r) continue ;;
            0|q) return ;;
            *) notice='Choose an option from the menu.'; continue ;;
        esac
        case $choice in
            add-kharej) args=(install a) ;;
            add-iran) args=(install b) ;;
            controls)
                if ! ui_menu_select 'Tunnel controls'                     '1:Start'                     '2:Stop'                     '3:Restart'                     '4:Details'                     '5:Logs'                     '6:Ping peer'                     '7:Ping history'                     '8:Jitter & burst test'                     '9:Bidirectional speed test'                     '10:Edit tunnel'                     '11:Switch mode (all 12 kernel / Azumi protocols)'                     '12:Rename tunnel'                     '13:Traffic limit'                     '14:Peer setup preview'                     '15:Benchmark all protocols'                     '0:Back'; then
                    continue
                fi
                action=$ui_selected_key
                case $action in
                    1) args=(start --offer-ports) ;;
                    2) args=(down) ;;
                    3) args=(restart) ;;
                    4) args=(status brief) ;;
                    5) args=(logs) ;;
                    6) args=(test) ;;
                    7) choice=ping-history; args=() ;;
                    8) args=(jitter-test) ;;
                    9) args=(speed-test bidir) ;;
                    10) args=(edit) ;;
                    11) args=(switch-mode) ;;
                    12) args=(rename) ;;
                    13) args=(traffic-limit) ;;
                    14) args=(peer-preview) ;;
                    15) args=(bench-protocols) ;;
                    *) continue ;;
                esac
                ;;
            ports) args=(ports-menu) ;;
            bandwidth) args=(bandwidth) ;;
            remove) args=(uninstall) ;;
            forwarding)
                printf '\nServer-wide IP forwarding\n  IPv4 %s  |  IPv6 %s\n' \
                    "$(forwarding_state net.ipv4.ip_forward)" "$(forwarding_state net.ipv6.conf.all.forwarding)"
                if ! ui_menu_select 'IP forwarding options' \
                    '1:Enable IPv4 forwarding' \
                    '2:Enable IPv6 forwarding' \
                    '0:Back'; then
                    continue
                fi
                action=$ui_selected_key
                case $action in
                    1) args=(forwarding 4) ;;
                    2) args=(forwarding 6) ;;
                    *) continue ;;
                esac
                ;;
            benchmark|cf-warp|media-ip-check|bench-protocols|doctor|telegram-report) args=("$choice") ;;
            dns) args=(dns-menu) ;;
            lightknight-bbr) args=(lightknight-bbr) ;;
            ipv6) args=(ipv6-menu) ;;
            clean-disk)
                printf '\nClean old system logs (journalctl, rotated /var/log files) and APT cache on %s.\n' "${HOSTNAME:-this server}"
                read -r -p 'Start disk & log cleanup? [y/N] ' action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
                args=(clean-disk)
                ;;
            update-script) args=(update-script) ;;
            optimize-server)
                printf '\nOptimize %s in one step:\n' "${HOSTNAME:-this server}"
                printf '  1. Update server packages (APT)\n'
                printf '  2. Enable TCP BBR (fq + bbr)\n'
                printf '  3. Enable IPv4 and IPv6 forwarding\n'
                printf '  4. Set open files & process limits (1,048,576)\n'
                printf '  5. Enable TCP Fast Open, low-latency & faster cleanup\n'
                printf '  6. Tune TCP socket & NIC buffers (256 MiB max)\n'
                printf '  7. Set automatic MTU on managed tunnels\n'
                read -r -p 'Start server optimization? [y/N] ' action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
                args=(optimize-server)
                ;;
        esac
        if [[ $choice != optimize-server && $choice != update-script && $choice != forwarding &&
              $choice != dns && $choice != lightknight-bbr && $choice != benchmark && $choice != cf-warp &&
              $choice != media-ip-check && $choice != clean-disk && $choice != ipv6 && $choice != bench-protocols && $choice != doctor && $choice != telegram-report ]]; then
            if [[ $choice == add-* ]]; then
                suggested=$(next_peer_number) || { notice='No free tunnel numbers.'; continue; }
                read -r -p "Tunnel number, same on both servers [$suggested]: " number || return 0
                number=${number:-$suggested}
            else
                if (( ${#tunnels[@]} == 0 )); then
                    notice='No tunnels to select. Add one first.'
                    continue
                fi
                suggested=''
                if (( ${#tunnels[@]} == 1 )); then suggested=${tunnels[0]}; fi
                read -r -p "Tunnel (${tunnels[*]})${suggested:+ [$suggested]}, 0 to go back: " number || return 0
                number=${number:-$suggested}
                if [[ -z $number || $number == 0 ]]; then continue; fi
                if [[ " ${tunnels[*]} " != *" $number "* ]]; then
                    notice='Choose a tunnel from the list.'
                    continue
                fi
            fi
            if [[ $number != legacy ]]; then
                if ! valid_peer_number "$number"; then
                    notice='Use a tunnel number from 1 to 16384.'
                    continue
                fi
                args=(--peer "$number" "${args[@]}")
            fi
            if [[ $choice == remove ]]; then
                read -r -p "Remove tunnel $number from this server? [y/N] " action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
            fi
        fi
        result=0
        if [[ $choice == ping-history ]]; then
            (
                if [[ $number != legacy ]]; then select_peer "$number"; fi
                show_dashboard_ping_history "${ping_dir:+$ping_dir/$interface.history}"
            ) || result=$?
        else
            "$BASH" "${BASH_SOURCE[0]}" "${args[@]}" || result=$?
        fi
        if [[ -n $ping_dir && $result == 0 && $choice == remove ]]; then
            (
                if [[ $number != legacy ]]; then select_peer "$number"; fi
                rm -f -- "$ping_dir/$interface.history" "$ping_dir/$interface.history.last-reply"
            ) || true
        fi
        if (( result != 0 )); then
            printf '\nAction failed (exit %s). See the output above.\n' "$result"
        fi
        if [[ $choice != ports || $result != 0 ]]; then
            read -r -p 'Press Enter to return to the dashboard. ' action || return 0
        fi
        if [[ $choice == update-script && $result == 0 ]]; then
            cleanup_dashboard
            trap - EXIT
            exec "$BASH" "${BASH_SOURCE[0]}"
        fi
    done
)

orig_stty=''
ui_tty_save
trap ui_tty_restore EXIT

if [[ ${1-} == --peer ]]; then
    select_peer "${2-}"
    shift 2
    [[ $# -gt 0 ]] || die 'Specify a command after the tunnel number.'
fi

case ${1-} in
    -h|--help) usage; exit 0 ;;
esac
command -v ip >/dev/null || die 'Install iproute2 for the ip command.'

case ${1-} in
    '') menu ;;
    up) shift; up "$@" ;;
    install) shift; configure install_service "$@" ;;
    status) status "${2-}" ;;
    test) test_tunnel ;;
    jitter-test) jitter_test ;;
    bench-protocols) shift; bench_protocols "$@" ;;
    doctor) shift; doctor "$@" ;;
    setup-monitoring) shift; install_monitoring_services "$@" ;;
    telegram-report) telegram_checkup_report ;;
    _watchdog) watchdog_check_all ;;
    _telegram-bot) telegram_bot_loop ;;
    _tg-status) tg_build_status_text ;;
    _tg-tunnels) tg_list_tunnels_tsv ;;
    speed-listen) speed_test listen ;;
    speed-test) speed_test "${2-send}" "${3-}" ;;
    mtu-test) test_mtu ;;
    bandwidth) bandwidth ;;
    ports) ports_list ;;
    ports-menu) ports_menu ;;
    port-add) shift; edit_ports add "$@" ;;
    port-remove) shift; edit_ports remove "$@" ;;
    _apply-ports) apply_port_rules ;;
    _remove-ports) remove_port_table ;;
    _sample-traffic) sample_tunnel_traffic ;;
    _check-traffic-limit) check_traffic_limit ;;
    forwarding) shift; forwarding "$@" ;;
    ipv6) shift; ipv6_command "$@" ;;
    ipv6-menu) ipv6_menu ;;
    bbr) enable_bbr ;;
    file-limit) enable_file_limit ;;
    tcp-cleanup) enable_tcp_cleanup ;;
    socket-buffers) enable_socket_buffers ;;
    swap) shift; swap_command "$@" ;;
    swap-menu) swap_menu ;;
    clean-disk) clean_disk ;;
    auto-mtu) set_auto_mtu ;;
    dns-menu) dns_menu ;;
    dns-test) dns_speed_test ;;
    dns-set) shift; change_dns "${1-}" ;;
    lightknight-bbr) lightknight_bbr ;;
    benchmark|cf-warp|media-ip-check) run_server_tool "$1" ;;
    update-server) update_server ;;
    optimize-server) optimize_server ;;
    update-script) update_script ;;
    auto-update) shift; auto_update_command "$@" ;;
    auto-update-menu) auto_update_menu ;;
    shortcut) shift; shortcut_command "$@" ;;
    shortcut-menu) shortcut_menu ;;
    fix-ip) shift; fix_ip_change "$@" ;;
    reboot) shift; safe_reboot "$@" ;;
    upgrade) upgrade_saved_tunnels ;;
    _speed-server) speed_server ;;
    start|restart) manage_service "$@" ;;
    logs) service_logs ;;
    rename) rename_tunnel ;;
    rename-server) shift; rename_server "$@" ;;
    peer-preview) peer_setup_preview ;;
    edit) edit_tunnel ;;
    switch-mode) shift; switch_tunnel_mode "$@" ;;
    traffic-limit) traffic_limit_menu ;;
    down) down ;;
    uninstall) uninstall_service ;;
    _remove-interface) remove_interface ;;
    *) die 'Unknown command. See --help.' ;;
esac

