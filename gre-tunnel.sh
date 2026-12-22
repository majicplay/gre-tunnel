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
dns_config=/etc/systemd/resolved.conf.d/90-gre-tunnel-dns.conf
ports_dir=/etc/gre-tunnel/ports
names_dir=/etc/gre-tunnel/names
traffic_dir=/var/lib/gre-tunnel/traffic
traffic_unit=gre-tunnel-traffic.service
traffic_timer=gre-tunnel-traffic.timer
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
default_vni=88
default_vxlan_port=4789

usage() {
    cat <<'EOF'
Usage:
  sudo bash gre-tunnel.sh
  sudo bash gre-tunnel.sh up ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4 [MTU [vxlan VNI UDP_PORT]]]
  sudo bash gre-tunnel.sh install [ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4 [MTU [vxlan VNI UDP_PORT]]]]
  sudo bash gre-tunnel.sh install ROLE
  bash gre-tunnel.sh status
  bash gre-tunnel.sh test
  sudo bash gre-tunnel.sh speed-listen
  sudo bash gre-tunnel.sh speed-test [send|receive]
  sudo bash gre-tunnel.sh mtu-test
  bash gre-tunnel.sh bandwidth
  sudo bash gre-tunnel.sh ports
  sudo bash gre-tunnel.sh port-add {tcp|udp|both} LISTEN_IPV4 PORT[,PORT...] [PEER_PORT]
  sudo bash gre-tunnel.sh port-remove {tcp|udp|both} LISTEN_IPV4 PORT
  sudo bash gre-tunnel.sh forwarding [4|6]
  sudo bash gre-tunnel.sh bbr
  sudo bash gre-tunnel.sh auto-mtu
  sudo bash gre-tunnel.sh optimize-server
  sudo bash gre-tunnel.sh upgrade
  sudo bash gre-tunnel.sh update-script
  sudo bash gre-tunnel.sh start
  sudo bash gre-tunnel.sh restart
  sudo bash gre-tunnel.sh logs
  sudo bash gre-tunnel.sh rename
  bash gre-tunnel.sh peer-preview
  sudo bash gre-tunnel.sh edit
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
Guided setup offers GRE and unicast VXLAN. For VXLAN, use the same VNI and
UDP port on both ends. The default UDP port is 4789.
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
    local block=$(( (peer_number - 1) * 4 ))
    default_a="10.200.$((block / 256)).$((block % 256 + 1))"
    default_b="10.200.$((block / 256)).$((block % 256 + 2))"
    default_vni=$((87 + peer_number))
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
    local family=$1 local_ip=$2 remote_ip=$3 device=$4 route=$5 mode=$6
    local path_mtu route_mtu='[[:space:]]mtu[[:space:]]+(lock[[:space:]]+)?([0-9]+)'
    local overhead=24 ping_headers=28 low high trial probes
    # Default IP6GRE adds IPv6, GRE, and the encapsulation-limit option.
    if [[ $family == -6 ]]; then
        overhead=52
        ping_headers=48
    fi
    if [[ $mode == vxlan ]]; then
        overhead=$((ping_headers + 22)) # IP, UDP, VXLAN, and the inner Ethernet header.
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

test_tunnel() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    require_running_tunnel
    command -v ping >/dev/null || die 'Install iputils-ping to test tunnel connectivity.'
    printf '\nPing | %s -> %s\n' "$tunnel_ipv4" "$tunnel_peer_ipv4"
    if ping -n -q -4 -I "$interface" -c 3 -W 2 "$tunnel_peer_ipv4"; then
        printf 'Peer replied.\n'
    else
        printf 'Ping failed. Check the other end and retry.\n' >&2
        return 1
    fi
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

speed_test() {
    local direction=$1 tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -a bind_device=() reverse=()
    local result options peer_route
    case $direction in
        listen|send) ;;
        receive) reverse=(-R) ;;
        *) die 'Choose send or receive.' ;;
    esac
    require_running_tunnel
    (( EUID == 0 )) || die 'Use sudo to bind the speed test to the tunnel.'
    command -v iperf3 >/dev/null || die 'The optional speed test requires iperf3 on both servers.'
    options=$(iperf3 --help 2>&1) || options=''
    if [[ $options == *--bind-dev* ]]; then
        bind_device=(--bind-dev "$interface")
    elif [[ $direction != listen ]]; then
        peer_route=$(ip -o -4 route get "$tunnel_peer_ipv4" from "$tunnel_ipv4") || die 'The speed-test peer has no route.'
        [[ " $peer_route " == *" dev $interface "* ]] || die 'The speed-test route does not use the selected tunnel.'
    fi
    if [[ $direction == listen ]]; then
        if managed_file "$speed_unit_file" && systemctl is-active --quiet "$speed_service"; then
            printf 'Automatic speed listener is active on %s:%s.\n' "$tunnel_ipv4" "$speed_port"
            return 0
        fi
        printf '\nSpeed listener | %s:%s\nStart Send or Receive on the peer within 2 minutes.\n' "$tunnel_ipv4" "$speed_port"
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

    printf '\nSpeed test | %s | 10 seconds | peer %s\n' "$direction" "$tunnel_peer_ipv4"
    if ! timeout -k 2 25 iperf3 -c "$tunnel_peer_ipv4" -B "$tunnel_ipv4" "${bind_device[@]}" \
        -p "$speed_port" --connect-timeout 2500 -t 10 -f m "${reverse[@]}"; then
        printf 'Speed test failed. Check tunnel ping and that Iran is running the updated setup.\n' >&2
        return 1
    fi
}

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
    config=$sysctl_dir/99-z-gre-tunnel-ipv$version-forwarding.conf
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
    local config=$sysctl_dir/99-z-gre-tunnel-bbr.conf temp='' available current_qdisc qdisc_applied=false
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

set_auto_mtu_one() (
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
            if [[ $saved_type == vxlan ]]; then
                new_args+=(vxlan "$saved_vni" "$saved_port")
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
        new_mtu=$(auto_mtu "$family" "$tunnel_local" "$tunnel_remote" "$underlay" "$peer_route" "$tunnel_mode") || return 1
        old_mtu=$(link_mtu "$interface") || die "Could not read current MTU for $interface."
        if [[ $old_mtu != "$new_mtu" ]]; then
            ip link set dev "$interface" mtu "$new_mtu" || die "Could not set MTU $new_mtu on $interface."
            printf 'Tunnel %s: MTU updated %s -> %s bytes (auto).\n' "$interface" "$old_mtu" "$new_mtu"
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
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
    data=$(tunnel_info) || die 'The selected tunnel is no longer configured.'
    read -r label state boot local_address remote_address inside_local inside_peer mode <<< "$data"
    printf '\nConnection %s\n %-13s %s\n %-13s %s\n %-13s %s\n %-13s %s\n %-13s %s\n' \
        "$label" 'Type' "$mode" 'State' "$state" 'Start on boot' "$boot" 'Endpoints' "$local_address -> $remote_address" 'Tunnel IPv4' "$inside_local -> $inside_peer"
    if [[ $mode == VXLAN ]] && read_saved_tunnel "$unit_file" && [[ $saved_type == vxlan ]]; then
        printf ' %-13s %s\n %-13s %s\n' 'VXLAN VNI' "$saved_vni" 'VXLAN UDP port' "$saved_port"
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
    lock_changes /run/gre-tunnel.lock
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "$net_dir/$interface/ifalias") == "$owner "* ]] || die "$interface is managed outside this script."
        ip link delete dev "$interface"
    fi
    printf 'Tunnel %s is down.\n' "$interface"
}

up() {
    local check_only=false
    if [[ ${1-} == --check ]]; then check_only=true; shift; fi
    (( $# == 3 || $# == 5 || $# == 6 || $# == 9 )) || die 'See --help for the up command.'
    local role=$1 local_endpoint=$2 peer_endpoint=$3
    local a_ipv4=${4-$default_a} b_ipv4=${5-$default_b} requested_mtu=${6-auto}
    local inner_local inner_peer family mode local_addresses peer_route underlay mtu signature details
    local vni=${8-} vxlan_port=${9-}
    local device_pattern='[[:space:]]dev[[:space:]]+([^[:space:]]+)'

    ipv4 "$a_ipv4" && ipv4 "$b_ipv4" || die 'Both inner addresses must be unicast IPv4 addresses without a prefix.'
    [[ $a_ipv4 != "$b_ipv4" ]] || die 'Choose two different inner IPv4 addresses.'
    if [[ $requested_mtu != auto ]]; then
        [[ $requested_mtu =~ ^[1-9][0-9]{2,4}$ ]] && (( requested_mtu >= 576 && requested_mtu <= 65535 )) ||
            die 'Enter auto or an MTU from 576 to 65535 bytes.'
    fi
    case ${role,,} in
        a|kharej) inner_local=$a_ipv4; inner_peer=$b_ipv4 ;;
        b|iran) inner_local=$b_ipv4; inner_peer=$a_ipv4 ;;
        *) die 'Use role a (Kharej) or b (Iran).' ;;
    esac

    family=$(endpoint_family "$local_endpoint") || die 'Enter a valid local IPv4 or IPv6 endpoint without a prefix or scope ID.'
    [[ $family == "$(endpoint_family "$peer_endpoint")" ]] || die 'Use two IPv4 endpoints or two IPv6 endpoints.'
    mode=gre
    if (( $# == 9 )); then
        [[ $7 == vxlan ]] || die 'Use vxlan followed by the VNI and UDP port.'
        validate_vxlan "$vni" "$vxlan_port"
        mode=vxlan
    elif [[ $family == -6 ]]; then
        mode=ip6gre
    fi
    [[ $local_endpoint != "$peer_endpoint" ]] || die 'Choose two different endpoints.'
    if [[ $family == -4 && ( $a_ipv4 == "$local_endpoint" || $a_ipv4 == "$peer_endpoint" || $b_ipv4 == "$local_endpoint" || $b_ipv4 == "$peer_endpoint" ) ]]; then
        die 'Choose inner IPv4 addresses different from the server endpoints.'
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
        mtu=$(auto_mtu "$family" "$local_endpoint" "$peer_endpoint" "$underlay" "$peer_route" "$mode")
    fi

    lock_changes /run/gre-tunnel.lock || die 'Could not lock tunnel changes.'
    assert_unique "$a_ipv4" "$b_ipv4" "$local_endpoint" "$peer_endpoint" "$mode" "$vni" "$vxlan_port" "$family"
    if [[ $check_only == true ]]; then return 0; fi
    signature="$owner $mode $local_endpoint $peer_endpoint $inner_local $inner_peer"
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "$net_dir/$interface/ifalias") == "$signature" ]] || die "$interface already exists with a different configuration. Check its details and stop it before reconfiguring."
        if [[ $mode == vxlan ]]; then
            details=$(ip -d -o link show dev "$interface")
            [[ " $details " == *" vxlan id $vni "* && " $details " == *" dstport $vxlan_port "* ]] ||
                die 'Stop the existing VXLAN tunnel before changing its VNI or UDP port.'
        fi
        ip link set dev "$interface" mtu "$mtu"
        ip -4 address replace "$inner_local" peer "$inner_peer/32" dev "$interface"
        ip link set dev "$interface" up
    else
        if [[ $mode == vxlan ]]; then
            ip link add "$interface" type vxlan id "$vni" local "$local_endpoint" remote "$peer_endpoint" \
                dev "$underlay" dstport "$vxlan_port" nolearning || die 'Could not create VXLAN. Check kernel support and whether this VNI and port are already in use.'
        else
            ip "$family" tunnel add "$interface" mode "$mode" local "$local_endpoint" remote "$peer_endpoint" || die 'Could not create GRE. Check for an existing tunnel using these endpoints and GRE support on this server.'
        fi
        if ! ip link set dev "$interface" mtu "$mtu" ||
           ! ip -4 address add "$inner_local" peer "$inner_peer/32" dev "$interface" ||
           ! ip link set dev "$interface" up ||
           ! ip link set dev "$interface" alias "$signature"; then
            ip link delete dev "$interface"
            die 'Could not configure the new GRE interface.'
        fi
    fi

    enable_tunnel_forwarding
    printf 'Tunnel %s ready. Local IPv4 %s, peer IPv4 %s. MTU %s bytes (%s).\n' "$interface" "$inner_local" "$inner_peer" "$mtu" "$requested_mtu"
    if [[ $mode == vxlan ]]; then
        printf 'VXLAN VNI %s, UDP port %s. Use these values on the peer.\n' "$vni" "$vxlan_port"
    fi
}

managed_file() {
    local file=${1:-$unit_file} first_line
    [[ -f $file && ! -L $file ]] &&
        IFS= read -r first_line < "$file" && [[ $first_line == "$unit_marker" ]]
}

read_saved_tunnel() {
    local file=$1 line
    managed_file "$file" || return 1
    while IFS= read -r line; do
        if [[ $line == ExecStart=*' up '* ]]; then
            IFS=' ' read -r saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port <<< "${line#* up }"
            saved_a=${saved_a:-10.200.0.1}
            saved_b=${saved_b:-10.200.0.2}
            saved_mtu=${saved_mtu:-auto}
            saved_type=${saved_type:-gre}
            return 0
        fi
    done < "$file"
    return 1
}

assert_unique() {
    local a_ipv4=$1 b_ipv4=$2 local_endpoint=$3 peer_endpoint=$4 entry
    local mode=$5 vni=$6 vxlan_port=$7 family=$8
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4

    for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        [[ $entry != "$unit_file" ]] && read_saved_tunnel "$entry" || continue
        if [[ $a_ipv4 == "$saved_a" || $a_ipv4 == "$saved_b" || $b_ipv4 == "$saved_a" || $b_ipv4 == "$saved_b" ]]; then
            die "An inner IPv4 address is already reserved by ${entry##*/}. Choose a different tunnel number or IPv4 pair."
        fi
        if [[ $mode == vxlan && $saved_type == vxlan && $vni == "$saved_vni" && $vxlan_port == "$saved_port" &&
              $family == "$(endpoint_family "$saved_local")" ]]; then
            die "VXLAN VNI $vni and UDP port $vxlan_port are already reserved by ${entry##*/}."
        fi
        if [[ $mode != vxlan && $saved_type != vxlan && $local_endpoint == "$saved_local" && $peer_endpoint == "$saved_remote" ]]; then
            die "These endpoints already belong to ${entry##*/}."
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
    systemctl daemon-reload && systemctl enable --now "$speed_service" || die 'Could not start the speed listener service.'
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

valid_port_rule() {
    [[ $1 == tcp || $1 == udp ]] && ipv4 "$2" && port_number "$3" && port_number "$4" &&
        [[ -z $6 && ( -z $5 || $5 == paused ) ]]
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
        printf 'add rule ip %s incoming iifname != "%s" ip daddr %s fib daddr type local %s dport %s counter dnat to %s:%s\n' \
            "$port_table" "$interface" "$address" "$proto" "$public_port" "$tunnel_peer_ipv4" "$peer_port"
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
    nft -f - <<< "$batch"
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
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
                    index(line, " dnat to " peer ":" dest " ") { incoming = 1 }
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
    local protocol=$1 address=$2 port=$3 file sockets flag=t
    for file in "$ports_dir"/*.rules; do
        [[ -f $file && $file != "$ports_dir/$interface.rules" ]] || continue
        if awk -v proto="$protocol" -v addr="$address" -v port="$port" \
            '$1 == proto && $2 == addr && $3 == port { found = 1 } END { exit !found }' "$file"; then
            die "Port $port/$protocol on $address belongs to another tunnel."
        fi
    done
    if [[ ${4-} == paused ]]; then return 0; fi
    if [[ $protocol == udp ]]; then flag=u; fi
    sockets=$(ss -H "-ln$flag" "sport = :$port") || die 'Could not check local listeners.'
    if awk -v addr="$address:$port" -v port=":$port" \
        '$4 == addr || $4 == "0.0.0.0" port || $4 == "*" port || $4 == "[::]" port || $4 == "::" port { found = 1 } END { exit !found }' <<< "$sockets"; then
        die "A local service is listening on $address:$port/$protocol. Choose a free port."
    fi
}

load_port_service() {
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
    ipv4 "$address" && [[ $incoming =~ ^[0-9]+(,[0-9]+)*$ ]] ||
        die 'Enter a local IPv4 address and ports from 1 to 65535.'
    IFS=, read -r -a public_ports <<< "$incoming"
    if (( $# == 4 )); then
        ((${#public_ports[@]} == 1)) && port_number "$peer_port" ||
            die 'Specify a peer port from 1 to 65535 for a single incoming port.'
    fi
    if [[ $action != add && ${#public_ports[@]} != 1 ]]; then
        die 'Select one incoming port to edit or remove.'
    fi
    for port in "${public_ports[@]}"; do
        port_number "$port" || die 'Enter ports from 1 to 65535.'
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
        read -r -p "Incoming port [$default_port]: " public_port || return 0
    else
        read -r -p 'Incoming port(s), comma-separated: ' public_port || return 0
    fi
    public_port=${public_port:-$default_port}
    local -a args=("${protocol:-$default_protocol}" "${address:-$default_address}" "$public_port")
    if [[ $public_port != *,* && -n $public_port ]]; then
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
    local choice number rule answer verb proto address public_port peer_port rule_state
    local -a rules
    while true; do
        rules=()
        if [[ -s $ports_dir/$interface.rules ]]; then
            mapfile -t rules < "$ports_dir/$interface.rules"
        fi
        ports_list --snapshot "${rules[@]}"
        printf '\n  1  Add ports          4  Refresh\n  2  Edit by number     5  Pause / resume by number\n  3  Remove by number   6  Undo last rule change\n  0  Back\n'
        read -r -p 'Select: ' choice || return 0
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
    local fragment script_tmp='' unit_tmp='' peer_option='' speed_ready=true
    fragment=$(systemctl show --property=FragmentPath --value "$service" 2>/dev/null) || fragment=''
    if [[ -e $unit_file || -L $unit_file || -n $fragment ]]; then
        [[ -z $fragment || $fragment == "$unit_file" ]] && managed_file || die "$service is managed outside this script."
    fi

    if (( $# == 3 )); then
        set -- "$@" "$default_a" "$default_b"
    fi
    if [[ $peer_number != legacy ]]; then
        peer_option=" --peer $peer_number"
    fi
    # Reuse the normal setup path to validate the arguments and check the live tunnel.
    (up "$@")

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
    systemctl enable --now "$service"
    printf '%s is enabled at boot.\n' "$service"
    case ${1,,} in
        b|iran)
            if ! command -v iperf3 >/dev/null; then
                remove_speed_service
            elif ! install_speed_service "$peer_option"; then
                printf 'Tunnel saved. The automatic speed listener needs attention before speed tests.\n' >&2
                speed_ready=false
            fi
            ;;
        a|kharej) remove_speed_service ;;
    esac
    if [[ $peer_number != legacy ]]; then
        printf 'Use tunnel number %s on the other server.\n' "$peer_number"
    fi
    if (test_tunnel); then
        if [[ $ask_ports == true && -t 0 ]]; then
            offer_port_forwarding
        fi
    else
        printf 'Setup is saved. You can retry the ping test from the dashboard.\n'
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
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port peer_role
    local -a command=(sudo bash gre-tunnel.sh)
    read_saved_tunnel "$unit_file" || die 'Install the tunnel as a boot service to preview the other end.'
    case ${saved_role,,} in
        a|kharej) peer_role=b ;;
        b|iran) peer_role=a ;;
        *) die 'The saved tunnel has an unknown server role.' ;;
    esac
    if [[ $peer_number != legacy ]]; then command+=(--peer "$peer_number"); fi
    command+=(install "$peer_role" "$saved_remote" "$saved_local" "$saved_a" "$saved_b" "$saved_mtu")
    if [[ $saved_type == vxlan ]]; then command+=(vxlan "$saved_vni" "$saved_port"); fi
    printf '\nPeer setup preview\nRun on the other server from the directory containing gre-tunnel.sh.\n\n'
    printf '%q ' "${command[@]}"
    printf '\n'
}

edit_tunnel() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to edit tunnels.'
    require_systemd
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
    local staged='' backup='' rollback=false port_active=false speed_active=false index value answer fragment
    local -a labels=('Local endpoint' 'Peer endpoint' 'Kharej tunnel IPv4' 'Iran tunnel IPv4' 'MTU' 'Tunnel type (gre/vxlan)')
    local -a settings args old_args
    local original

    original=$(cat -- "$unit_file" 2>/dev/null) || die 'Install the tunnel as a boot service before editing it.'
    read_saved_tunnel "$unit_file" || die 'Could not read the saved tunnel settings.'
    settings=("$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" "$saved_type")
    old_args=("$saved_role" "${settings[@]:0:5}")
    if [[ $saved_type == vxlan ]]; then old_args+=(vxlan "$saved_vni" "$saved_port"); fi
    printf '\nEdit tunnel #%s\nPress Enter to keep a value. The tunnel will restart when you apply changes.\n' "$peer_number"
    for index in "${!labels[@]}"; do
        read -r -p "${labels[index]} [${settings[index]}]: " value || return 0
        settings[index]=${value:-${settings[index]}}
    done
    args=("$saved_role" "${settings[@]:0:5}")
    case ${settings[5],,} in
        gre) ;;
        vxlan)
            saved_vni=${saved_vni:-$default_vni}
            saved_port=${saved_port:-$default_vxlan_port}
            read -r -p "VXLAN VNI [$saved_vni]: " value || return 0
            args+=(vxlan "${value:-$saved_vni}")
            read -r -p "VXLAN UDP port [$saved_port]: " value || return 0
            args+=("${value:-$saved_port}")
            ;;
        *) die 'Choose GRE or VXLAN.' ;;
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
    rm -f -- "$unit_file" "$installed_script" "$names_dir/$interface.name" "$ports_dir/$interface.undo"
    clear_tunnel_traffic || printf 'Could not clear saved traffic totals.\n' >&2
    remove_traffic_limit_guard || printf 'Could not remove the traffic limit startup check.\n' >&2
    systemctl daemon-reload
    printf '%s was removed.\n' "$service"
}

upgrade_saved_tunnels() {
    local file number found=false result=0
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
        if [[ $saved_type == vxlan ]]; then
            args+=(vxlan "$saved_vni" "$saved_port")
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
        local role=${1-} local_name peer_name local_endpoint peer_endpoint family detected candidates a_ipv4 b_ipv4 type vni port
        local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
        if ! read_saved_tunnel "$unit_file"; then
            saved_a=$default_a saved_b=$default_b saved_mtu=auto saved_type=gre saved_vni='' saved_port=''
        fi
        if [[ -z $role ]]; then
            read -r -p 'This server (a for Kharej, b for Iran): ' role
        fi
        case ${role,,} in
            a|kharej) local_name=Kharej; peer_name=Iran ;;
            b|iran) local_name=Iran; peer_name=Kharej ;;
            *) die 'Use role a (Kharej) or b (Iran).' ;;
        esac
        printf '\nConfigure %s -> %s (tunnel %s)\n' "$local_name" "$peer_name" "$peer_number"
        read -r -p "Tunnel type (gre/vxlan) [$saved_type]: " type
        type=${type:-$saved_type}
        case ${type,,} in
            gre) type=gre ;;
            vxlan)
                type=vxlan
                saved_vni=${saved_vni:-$default_vni}
                saved_port=${saved_port:-$default_vxlan_port}
                read -r -p "VXLAN VNI [$saved_vni]: " vni
                read -r -p "VXLAN UDP port [$saved_port]: " port
                vni=${vni:-$saved_vni}
                port=${port:-$saved_port}
                validate_vxlan "$vni" "$port"
                ;;
            *) die 'Choose GRE or VXLAN.' ;;
        esac
        read -r -p "$peer_name endpoint IPv4 or IPv6: " peer_endpoint
        family=$(endpoint_family "$peer_endpoint") || die 'Enter the peer endpoint as an IPv4 or IPv6 address.'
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
        set -- "$role" "$local_endpoint" "$peer_endpoint" "${a_ipv4:-$saved_a}" "${b_ipv4:-$saved_b}" "$saved_mtu"
        if [[ $type == vxlan ]]; then
            set -- "$@" vxlan "$vni" "$port"
        fi
        set -- --offer-ports "$@"
    fi
    "$action" "$@"
}

tunnel_info() {
    local boot_state='Manual' tunnel_state=Disconnected has_saved=false
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
    if [[ $tunnel_mode == vxlan ]]; then
        tunnel_mode=VXLAN
    else
        tunnel_mode=GRE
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

sample_tunnel_traffic() (
    local file device result=0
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
)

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
    local choice summary
    while true; do
        summary=$(traffic_limit_summary "$interface")
        printf '\nTraffic limit / Tunnel #%s\n  %s\n' "$peer_number" "${summary:-No limit set}"
        printf '\n  1  Set / edit limit     4  Start tunnel\n  2  Reset limit usage    5  Reset displayed totals\n  3  Remove limit         0  Back\n'
        read -r -p 'Select: ' choice || return 0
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

dashboard_traffic() {
    local file=$traffic_dir/$1 day day_rx=0 day_tx=0 month_rx=0 month_tx=0
    local epoch offset_rx offset_tx
    local -a traffic_state=()
    if [[ ! -f $file ]] || ! read_traffic_state "$file" 2>/dev/null; then
        printf '  %-9s %s\n  %-9s %s\n' 'Today' 'No samples' 'Month' 'No samples'
        return
    fi
    printf -v day '%(%F)T' -1
    if [[ $day == "${traffic_state[2]}" ]]; then day_rx=${traffic_state[5]} day_tx=${traffic_state[6]}; fi
    if [[ ${day%-*} == "${traffic_state[2]%-*}" ]]; then month_rx=${traffic_state[7]} month_tx=${traffic_state[8]}; fi
    if [[ -f $file.daily-display ]] && read -r epoch offset_rx offset_tx 2>/dev/null < "$file.daily-display" &&
        [[ $epoch == "$day" && $offset_rx =~ ^(0|[1-9][0-9]{0,17})$ && $offset_tx =~ ^(0|[1-9][0-9]{0,17})$ ]]; then
        day_rx=$((day_rx > offset_rx ? day_rx - offset_rx : 0)) day_tx=$((day_tx > offset_tx ? day_tx - offset_tx : 0))
    fi
    if [[ -f $file.monthly-display ]] && read -r epoch offset_rx offset_tx 2>/dev/null < "$file.monthly-display" &&
        [[ $epoch == "${day%-*}" && $offset_rx =~ ^(0|[1-9][0-9]{0,17})$ && $offset_tx =~ ^(0|[1-9][0-9]{0,17})$ ]]; then
        month_rx=$((month_rx > offset_rx ? month_rx - offset_rx : 0)) month_tx=$((month_tx > offset_tx ? month_tx - offset_tx : 0))
    fi
    LC_ALL=C awk -v dr="$day_rx" -v dt="$day_tx" -v mr="$month_rx" -v mt="$month_tx" '
        function size(bytes, unit) {
            unit = 1
            while (bytes >= 1024 && unit < 5) { bytes /= 1024; unit++ }
            return sprintf(unit == 1 ? "%.0f %s" : "%.1f %s", bytes, units[unit])
        }
        BEGIN {
            split("B KiB MiB GiB TiB", units, " ")
            printf "  %-9s RX %s / TX %s\n", "Today", size(dr), size(dt)
            printf "  %-9s RX %s / TX %s\n", "Month", size(mr), size(mt)
        }
    '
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
            good:*|'status:Link up'|status:Active|status:Enabled|status:On|status:*' ms') color=$'\e[1;32m' ;;
            down:*|'status:Link down'|'status:Tunnel down'|'status:Not loaded'|status:Paused|status:Unverified|status:Off|status:Unavailable|'status:No reply'|status:*' Reached')
                color=$'\e[1;33m' ;;
            mode:GRE) color=$'\e[1;34m' ;;
            mode:VXLAN) color=$'\e[1;35m' ;;
        esac
    fi
    if [[ -n $color ]]; then
        printf '%s%s\e[0m' "$color" "$label"
    else
        printf '%s' "$label"
    fi
}

server_network_info() {
    local response org city region country location='' pattern='^AS[0-9]+ [^[:cntrl:]]+$'
    local -a fields
    command -v curl >/dev/null || return 0
    response=$(curl --fail --silent --connect-timeout 1 --max-time 2 --max-filesize 2048 https://ipinfo.io/json 2>/dev/null) || return 0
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

dashboard_tunnel_activity() {
    local device=$1 result=$2
    local proto address incoming destination extra ports='' rules=$ports_dir/$device.rules
    local -A seen_ports=()
    printf '  %-9s %s\n' 'Ping' "$(ui_text status "$result")"
    if [[ -s $rules ]]; then
        while read -r proto address incoming destination extra; do
            [[ $proto == tcp || $proto == udp ]] && ipv4 "$address" && port_number "$incoming" &&
                port_number "$destination" && [[ -z $extra ]] || continue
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

dashboard() {
    local network_info=$1 columns=$2
    shift 2
    local host_ipv4 host_ipv6 data number label state boot local_address remote_address inside_local inside_peer mode
    local ipv4_forward ipv6_forward bbr_status server_edge device result up=0 total up_segments up_bar down_bar
    local left_card='' card name quota
    local -a rows=()
    local -A probes=()
    host_ipv4=$(host_addresses -4)
    host_ipv6=$(host_addresses -6)
    ipv4_forward=$(forwarding_state net.ipv4.ip_forward)
    ipv6_forward=$(forwarding_state net.ipv6.conf.all.forwarding)
    bbr_status=$(bbr_state)
    server_edge=$(ui_text heading '|')
    printf '\n%s  /  %s  |  Updated %(%H:%M:%S)T\n' "$(ui_text heading 'Tunnel dashboard')" "${HOSTNAME:-Unknown}" -1
    printf '  %s\n' "$(ui_text heading '+-- Server status ----------------')"
    printf '  %s  IPv4           %s\n  %s  IPv6           %s\n' \
        "$server_edge" "${host_ipv4:-None}" "$server_edge" "${host_ipv6:-None}"
    if [[ -n $network_info ]]; then
        while read -r label data; do
            printf '  %s  %-14s %s\n' "$server_edge" "$label" "$data"
        done <<< "$network_info"
    fi
    printf '  %s  IP forwarding  IPv4 %s  |  IPv6 %s\n' "$server_edge" \
        "$(ui_text status "$ipv4_forward")" "$(ui_text status "$ipv6_forward")"
    printf '  %s  TCP BBR        %s\n' "$server_edge" "$(ui_text status "$bbr_status")"
    printf '  %s\n' "$(ui_text heading '+---------------------------------')"
    for number in "$@"; do
        data=$(
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            tunnel_info
        ) || continue
        rows+=("$data")
        read -r label state _ _ _ _ inside_peer _ <<< "$data"
        if [[ $state == Connected ]]; then
            ((up += 1))
            if [[ -n ${ping_dir:-} ]]; then
                device=gre-tunnel
                if [[ $label != legacy ]]; then device=gre-iran$label; fi
                sample_dashboard_ping "$device" "$inside_peer" > "$ping_dir/$device" &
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
        read -r label state boot local_address remote_address inside_local inside_peer mode <<< "$data"
        device=gre-tunnel
        if [[ $label != legacy ]]; then device=gre-iran$label; fi
        case $state in
            Connected)
                state='Link up'
                if [[ -n ${probes[$device]:-} ]]; then
                    if ! wait "${probes[$device]}" || ! read -r result < "$ping_dir/$device" || [[ -z $result ]]; then
                        result='Unavailable'
                    fi
                else
                    result=$(sample_dashboard_ping "$device" "$inside_peer")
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
            printf '%s   %s   %s\n' "$(ui_text heading "#$label${name:+ $name}")" "$(ui_text mode "$mode")" \
                "$(ui_text status "$state")"
            printf '  %-9s %s\n  %-9s %s -> %s\n  %-9s %s\n' \
                'Peer' "$remote_address" 'Tunnel IP' "$inside_local" "$inside_peer" 'Boot' "$boot"
            dashboard_tunnel_activity "$device" "$result"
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

update_server() {
    (( EUID == 0 )) || die 'Run the dashboard with sudo to update the server.'
    command -v apt >/dev/null || die 'Update server requires APT on this server.'
    apt update && apt upgrade -y && apt full-upgrade -y && apt autoremove -y || return "$?"
    printf '\nServer update complete.\n'
}

optimize_server() (
    (( EUID == 0 )) || die 'Run this command with sudo to optimize the server.'
    local update_status='OK' bbr_status='OK' forward_status='OK' mtu_status='OK'
    local result=0

    printf '\n=== Server Optimization ===\n'

    printf '\n[1/4] Updating server packages...\n'
    if ! (update_server); then
        update_status='Failed'
        result=1
    fi

    printf '\n[2/4] Enabling TCP BBR...\n'
    if ! (enable_bbr); then
        bbr_status='Failed'
        result=1
    fi

    printf '\n[3/4] Enabling IP forwarding...\n'
    if ! (enable_all_forwarding); then
        forward_status='Failed'
        result=1
    fi

    printf '\n[4/4] Setting automatic tunnel MTU...\n'
    if ! (set_auto_mtu); then
        mtu_status='Failed'
        result=1
    fi

    printf '\nOptimization summary\n'
    printf '  %-18s %s\n' 'Server update' "$update_status"
    printf '  %-18s %s\n' 'TCP BBR' "$bbr_status"
    printf '  %-18s %s\n' 'IP forwarding' "$forward_status"
    printf '  %-18s %s\n' 'Auto MTU' "$mtu_status"

    return "$result"
)

require_dns_resolver() {
    require_systemd
    command -v resolvectl >/dev/null && systemctl is-active --quiet systemd-resolved.service ||
        die 'DNS settings require an active systemd-resolved service.'
    [[ $(realpath -e /etc/resolv.conf 2>/dev/null) == /run/systemd/resolve/stub-resolv.conf ]] ||
        die 'This server uses a different DNS setup. Use its network manager to change DNS.'
}

change_dns() (
    local provider=$1 addresses='' staged='' backup='' configured
    require_dns_resolver
    lock_changes /run/gre-tunnel-dns.lock || die 'Could not lock DNS settings.'
    case $provider in
        Quad9) addresses='9.9.9.9 149.112.112.112' ;;
        Cloudflare) addresses='1.1.1.1 1.0.0.1' ;;
        Google) addresses='8.8.8.8 8.8.4.4' ;;
        restore) ;;
        *) die 'Unknown DNS preset.' ;;
    esac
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
)

dns_menu() {
    local choice provider
    require_dns_resolver
    printf '\nDNS settings  /  %s\n' "${HOSTNAME:-Unknown}"
    resolvectl dns || return 1
    cat <<'EOF'

  1  Quad9       9.9.9.9 / 149.112.112.112  (malware blocking)
  2  Cloudflare  1.1.1.1 / 1.0.0.1
  3  Google      8.8.8.8 / 8.8.4.4
  4  Test current DNS
  5  Restore previous DNS setup
  0  Back
EOF
    read -r -p 'Select: ' choice || return 0
    case $choice in
        1) provider=Quad9 ;;
        2) provider=Cloudflare ;;
        3) provider=Google ;;
        4) timeout 12s resolvectl query example.com; return $? ;;
        5) provider=restore ;;
        0|'') return 0 ;;
        *) die 'Choose a DNS option from the menu.' ;;
    esac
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
        return 0
    fi
    backup=$(mktemp -- "$current.backup.XXXXXX") || die 'Could not prepare a backup.'
    cp -p -- "$current" "$backup" || die 'Could not back up the current script.'
    chown --reference="$current" -- "$download" && chmod --reference="$current" -- "$download" ||
        die 'Could not preserve the script ownership and permissions.'
    mv -fT -- "$backup" "$current.previous" || die 'Could not save the backup.'
    mv -fT -- "$download" "$current" || die 'Could not replace the script.'
    printf 'Updated %s\nBackup saved to %s.previous\n' "$current" "$current"
)

cleanup_dashboard() {
    if [[ -n $network_job ]]; then wait "$network_job" 2>/dev/null || true; fi
    if [[ -n $traffic_job ]]; then wait "$traffic_job" 2>/dev/null || true; fi
    if [[ -n $ping_dir ]]; then rm -rf -- "$ping_dir"; fi
}

# Previously installed updaters recognize this entry point literally.
menu() {
    dashboard_menu
}

dashboard_menu() (
    [[ -t 0 ]] || die 'Open the menu in a terminal or use explicit arguments. See --help.'
    local choice number suggested action result network_info='' network_job='' notice='' ui_color='' ping_dir='' pending=''
    local dashboard_refresh=10 frame refresh_started remaining redraw=false columns traffic_job=''
    local -a args tunnels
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
        printf '\n%s\n' "$(ui_text heading Actions)"
        cat <<'EOF'
  1  Add on Kharej
  2  Add on Iran
  3  Tunnel controls
  4  Port forwarding
  5  Remove tunnel
  6  Update server
  7  Update script
  8  Optimize server
  M  More actions
  0  Exit
EOF
        if [[ -n $notice ]]; then printf '\n  %s\n' "$notice"; notice=''; fi
        if [[ -n $ping_dir && -s $ping_dir/traffic-error ]]; then
            printf '\n  %s\n' "$(<"$ping_dir/traffic-error")"
            rm -f -- "$ping_dir/traffic-error" || true
        fi
        remaining=$((dashboard_refresh - (SECONDS - refresh_started)))
        if (( remaining < 1 )); then remaining=1; fi
        choice=''
        result=0
        # Keep the refresh timer independent of Readline and ANSI redraw.
        read -r -t "$remaining" -p "Select: $pending" choice || result=$?
        choice=$pending$choice
        if (( result != 0 )); then
            if (( result <= 128 )); then return 0; fi
            pending=$choice
            continue
        fi
        pending=''
        case ${choice,,} in
            1) choice=add-kharej ;;
            2) choice=add-iran ;;
            3) choice=controls ;;
            4) choice=ports ;;
            5) choice=remove ;;
            6) choice=update-server ;;
            7) choice=update-script ;;
            8) choice=optimize-server ;;
            m)
                printf '\n%s\n' "$(ui_text heading 'More actions')"
                cat <<'EOF'
  1  Bandwidth
  2  IP forwarding
  3  Benchmark (Bench.sh)
  4  Cloudflare WARP (warp-yg)
  5  DNS settings
  6  LightKnightBBR
  7  Media IP Check
  0  Back
EOF
                read -r -p 'Select: ' choice || return 0
                case ${choice,,} in
                    1) choice=bandwidth ;;
                    2) choice=forwarding ;;
                    3) choice=benchmark ;;
                    4) choice=cf-warp ;;
                    5) choice=dns ;;
                    6) choice=lightknight-bbr ;;
                    7) choice=media-ip-check ;;
                    0|'') continue ;;
                    *) notice='Choose an option from More actions.'; continue ;;
                esac
                ;;
            0) return ;;
            *) notice='Choose an option from the menu.'; continue ;;
        esac
        case $choice in
            add-kharej) args=(install a) ;;
            add-iran) args=(install b) ;;
            controls)
                cat <<'EOF'

Tunnel controls
  1   Start         6   Ping peer
  2   Stop          7   Rename tunnel
  3   Restart       8   Ping history
  4   Logs          9   Peer setup preview
  5   Details      10   Edit tunnel
                   11   Traffic limit
  0   Back
EOF
                read -r -p 'Select: ' action || return 0
                case $action in
                    1) args=(start --offer-ports) ;;
                    2) args=(down) ;;
                    3) args=(restart) ;;
                    4) args=(logs) ;;
                    5) args=(status brief) ;;
                    6) args=(test) ;;
                    7) args=(rename) ;;
                    8) choice=ping-history; args=() ;;
                    9) args=(peer-preview) ;;
                    10) args=(edit) ;;
                    11) args=(traffic-limit) ;;
                    *) continue ;;
                esac
                ;;
            ports) args=(ports-menu) ;;
            bandwidth) args=(bandwidth) ;;
            remove) args=(uninstall) ;;
            forwarding)
                printf '\nServer-wide IP forwarding\n  IPv4 %s  |  IPv6 %s\n\n  1  Enable IPv4   2  Enable IPv6   0  Back\n' \
                    "$(forwarding_state net.ipv4.ip_forward)" "$(forwarding_state net.ipv6.conf.all.forwarding)"
                read -r -p 'Select: ' action || return 0
                case $action in
                    1) args=(forwarding 4) ;;
                    2) args=(forwarding 6) ;;
                    *) continue ;;
                esac
                ;;
            benchmark|cf-warp|media-ip-check) args=("$choice") ;;
            dns) args=(dns-menu) ;;
            lightknight-bbr) args=(lightknight-bbr) ;;
            update-script) args=(update-script) ;;
            update-server)
                printf '\nUpdate packages on %s. APT may remove packages during the upgrade and cleanup.\n' "${HOSTNAME:-this server}"
                read -r -p 'Start server update? [y/N] ' action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
                args=(update-server)
                ;;
            optimize-server)
                printf '\nOptimize %s in one step:\n' "${HOSTNAME:-this server}"
                printf '  1. Update server packages (APT)\n'
                printf '  2. Enable TCP BBR (fq + bbr)\n'
                printf '  3. Enable IPv4 and IPv6 forwarding\n'
                printf '  4. Set automatic MTU on managed tunnels\n'
                read -r -p 'Start server optimization? [y/N] ' action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
                args=(optimize-server)
                ;;
        esac
        if [[ $choice != update-server && $choice != optimize-server && $choice != update-script && $choice != forwarding &&
              $choice != dns && $choice != lightknight-bbr && $choice != benchmark && $choice != cf-warp &&
              $choice != media-ip-check ]]; then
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
    speed-listen) speed_test listen ;;
    speed-test) speed_test "${2-send}" ;;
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
    bbr) enable_bbr ;;
    auto-mtu) set_auto_mtu ;;
    dns-menu) dns_menu ;;
    lightknight-bbr) lightknight_bbr ;;
    benchmark|cf-warp|media-ip-check) run_server_tool "$1" ;;
    update-server) update_server ;;
    optimize-server) optimize_server ;;
    update-script) update_script ;;
    upgrade) upgrade_saved_tunnels ;;
    _speed-server) speed_server ;;
    start|restart) manage_service "$@" ;;
    logs) service_logs ;;
    rename) rename_tunnel ;;
    peer-preview) peer_setup_preview ;;
    edit) edit_tunnel ;;
    traffic-limit) traffic_limit_menu ;;
    down) down ;;
    uninstall) uninstall_service ;;
    _remove-interface) remove_interface ;;
    *) die 'Unknown command. See --help.' ;;
esac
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
dns_config=/etc/systemd/resolved.conf.d/90-gre-tunnel-dns.conf
ports_dir=/etc/gre-tunnel/ports
names_dir=/etc/gre-tunnel/names
traffic_dir=/var/lib/gre-tunnel/traffic
traffic_unit=gre-tunnel-traffic.service
traffic_timer=gre-tunnel-traffic.timer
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
default_vni=88
default_vxlan_port=4789

usage() {
    cat <<'EOF'
Usage:
  sudo bash gre-tunnel.sh
  sudo bash gre-tunnel.sh up ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4 [MTU [vxlan VNI UDP_PORT]]]
  sudo bash gre-tunnel.sh install [ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4 [MTU [vxlan VNI UDP_PORT]]]]
  sudo bash gre-tunnel.sh install ROLE
  bash gre-tunnel.sh status
  bash gre-tunnel.sh test
  sudo bash gre-tunnel.sh speed-listen
  sudo bash gre-tunnel.sh speed-test [send|receive]
  sudo bash gre-tunnel.sh mtu-test
  bash gre-tunnel.sh bandwidth
  sudo bash gre-tunnel.sh ports
  sudo bash gre-tunnel.sh port-add {tcp|udp|both} LISTEN_IPV4 PORT[,PORT...] [PEER_PORT]
  sudo bash gre-tunnel.sh port-remove {tcp|udp|both} LISTEN_IPV4 PORT
  sudo bash gre-tunnel.sh forwarding [4|6]
  sudo bash gre-tunnel.sh bbr
  sudo bash gre-tunnel.sh auto-mtu
  sudo bash gre-tunnel.sh optimize-server
  sudo bash gre-tunnel.sh upgrade
  sudo bash gre-tunnel.sh update-script
  sudo bash gre-tunnel.sh start
  sudo bash gre-tunnel.sh restart
  sudo bash gre-tunnel.sh logs
  sudo bash gre-tunnel.sh rename
  bash gre-tunnel.sh peer-preview
  sudo bash gre-tunnel.sh edit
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
Guided setup offers GRE and unicast VXLAN. For VXLAN, use the same VNI and
UDP port on both ends. The default UDP port is 4789.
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
    local block=$(( (peer_number - 1) * 4 ))
    default_a="10.200.$((block / 256)).$((block % 256 + 1))"
    default_b="10.200.$((block / 256)).$((block % 256 + 2))"
    default_vni=$((87 + peer_number))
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
    local family=$1 local_ip=$2 remote_ip=$3 device=$4 route=$5 mode=$6
    local path_mtu route_mtu='[[:space:]]mtu[[:space:]]+(lock[[:space:]]+)?([0-9]+)'
    local overhead=24 ping_headers=28 low high trial probes
    # Default IP6GRE adds IPv6, GRE, and the encapsulation-limit option.
    if [[ $family == -6 ]]; then
        overhead=52
        ping_headers=48
    fi
    if [[ $mode == vxlan ]]; then
        overhead=$((ping_headers + 22)) # IP, UDP, VXLAN, and the inner Ethernet header.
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

test_tunnel() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    require_running_tunnel
    command -v ping >/dev/null || die 'Install iputils-ping to test tunnel connectivity.'
    printf '\nPing | %s -> %s\n' "$tunnel_ipv4" "$tunnel_peer_ipv4"
    if ping -n -q -4 -I "$interface" -c 3 -W 2 "$tunnel_peer_ipv4"; then
        printf 'Peer replied.\n'
    else
        printf 'Ping failed. Check the other end and retry.\n' >&2
        return 1
    fi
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

speed_test() {
    local direction=$1 tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local -a bind_device=() reverse=()
    local result options peer_route
    case $direction in
        listen|send) ;;
        receive) reverse=(-R) ;;
        *) die 'Choose send or receive.' ;;
    esac
    require_running_tunnel
    (( EUID == 0 )) || die 'Use sudo to bind the speed test to the tunnel.'
    command -v iperf3 >/dev/null || die 'The optional speed test requires iperf3 on both servers.'
    options=$(iperf3 --help 2>&1) || options=''
    if [[ $options == *--bind-dev* ]]; then
        bind_device=(--bind-dev "$interface")
    elif [[ $direction != listen ]]; then
        peer_route=$(ip -o -4 route get "$tunnel_peer_ipv4" from "$tunnel_ipv4") || die 'The speed-test peer has no route.'
        [[ " $peer_route " == *" dev $interface "* ]] || die 'The speed-test route does not use the selected tunnel.'
    fi
    if [[ $direction == listen ]]; then
        if managed_file "$speed_unit_file" && systemctl is-active --quiet "$speed_service"; then
            printf 'Automatic speed listener is active on %s:%s.\n' "$tunnel_ipv4" "$speed_port"
            return 0
        fi
        printf '\nSpeed listener | %s:%s\nStart Send or Receive on the peer within 2 minutes.\n' "$tunnel_ipv4" "$speed_port"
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

    printf '\nSpeed test | %s | 10 seconds | peer %s\n' "$direction" "$tunnel_peer_ipv4"
    if ! timeout -k 2 25 iperf3 -c "$tunnel_peer_ipv4" -B "$tunnel_ipv4" "${bind_device[@]}" \
        -p "$speed_port" --connect-timeout 2500 -t 10 -f m "${reverse[@]}"; then
        printf 'Speed test failed. Check tunnel ping and that Iran is running the updated setup.\n' >&2
        return 1
    fi
}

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
    config=$sysctl_dir/99-z-gre-tunnel-ipv$version-forwarding.conf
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
    local config=$sysctl_dir/99-z-gre-tunnel-bbr.conf temp='' available current_qdisc qdisc_applied=false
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

set_auto_mtu_one() (
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
            if [[ $saved_type == vxlan ]]; then
                new_args+=(vxlan "$saved_vni" "$saved_port")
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
        new_mtu=$(auto_mtu "$family" "$tunnel_local" "$tunnel_remote" "$underlay" "$peer_route" "$tunnel_mode") || return 1
        old_mtu=$(link_mtu "$interface") || die "Could not read current MTU for $interface."
        if [[ $old_mtu != "$new_mtu" ]]; then
            ip link set dev "$interface" mtu "$new_mtu" || die "Could not set MTU $new_mtu on $interface."
            printf 'Tunnel %s: MTU updated %s -> %s bytes (auto).\n' "$interface" "$old_mtu" "$new_mtu"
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
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
    data=$(tunnel_info) || die 'The selected tunnel is no longer configured.'
    read -r label state boot local_address remote_address inside_local inside_peer mode <<< "$data"
    printf '\nConnection %s\n %-13s %s\n %-13s %s\n %-13s %s\n %-13s %s\n %-13s %s\n' \
        "$label" 'Type' "$mode" 'State' "$state" 'Start on boot' "$boot" 'Endpoints' "$local_address -> $remote_address" 'Tunnel IPv4' "$inside_local -> $inside_peer"
    if [[ $mode == VXLAN ]] && read_saved_tunnel "$unit_file" && [[ $saved_type == vxlan ]]; then
        printf ' %-13s %s\n %-13s %s\n' 'VXLAN VNI' "$saved_vni" 'VXLAN UDP port' "$saved_port"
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
    lock_changes /run/gre-tunnel.lock
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "$net_dir/$interface/ifalias") == "$owner "* ]] || die "$interface is managed outside this script."
        ip link delete dev "$interface"
    fi
    printf 'Tunnel %s is down.\n' "$interface"
}

up() {
    local check_only=false
    if [[ ${1-} == --check ]]; then check_only=true; shift; fi
    (( $# == 3 || $# == 5 || $# == 6 || $# == 9 )) || die 'See --help for the up command.'
    local role=$1 local_endpoint=$2 peer_endpoint=$3
    local a_ipv4=${4-$default_a} b_ipv4=${5-$default_b} requested_mtu=${6-auto}
    local inner_local inner_peer family mode local_addresses peer_route underlay mtu signature details
    local vni=${8-} vxlan_port=${9-}
    local device_pattern='[[:space:]]dev[[:space:]]+([^[:space:]]+)'

    ipv4 "$a_ipv4" && ipv4 "$b_ipv4" || die 'Both inner addresses must be unicast IPv4 addresses without a prefix.'
    [[ $a_ipv4 != "$b_ipv4" ]] || die 'Choose two different inner IPv4 addresses.'
    if [[ $requested_mtu != auto ]]; then
        [[ $requested_mtu =~ ^[1-9][0-9]{2,4}$ ]] && (( requested_mtu >= 576 && requested_mtu <= 65535 )) ||
            die 'Enter auto or an MTU from 576 to 65535 bytes.'
    fi
    case ${role,,} in
        a|kharej) inner_local=$a_ipv4; inner_peer=$b_ipv4 ;;
        b|iran) inner_local=$b_ipv4; inner_peer=$a_ipv4 ;;
        *) die 'Use role a (Kharej) or b (Iran).' ;;
    esac

    family=$(endpoint_family "$local_endpoint") || die 'Enter a valid local IPv4 or IPv6 endpoint without a prefix or scope ID.'
    [[ $family == "$(endpoint_family "$peer_endpoint")" ]] || die 'Use two IPv4 endpoints or two IPv6 endpoints.'
    mode=gre
    if (( $# == 9 )); then
        [[ $7 == vxlan ]] || die 'Use vxlan followed by the VNI and UDP port.'
        validate_vxlan "$vni" "$vxlan_port"
        mode=vxlan
    elif [[ $family == -6 ]]; then
        mode=ip6gre
    fi
    [[ $local_endpoint != "$peer_endpoint" ]] || die 'Choose two different endpoints.'
    if [[ $family == -4 && ( $a_ipv4 == "$local_endpoint" || $a_ipv4 == "$peer_endpoint" || $b_ipv4 == "$local_endpoint" || $b_ipv4 == "$peer_endpoint" ) ]]; then
        die 'Choose inner IPv4 addresses different from the server endpoints.'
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
        mtu=$(auto_mtu "$family" "$local_endpoint" "$peer_endpoint" "$underlay" "$peer_route" "$mode")
    fi

    lock_changes /run/gre-tunnel.lock || die 'Could not lock tunnel changes.'
    assert_unique "$a_ipv4" "$b_ipv4" "$local_endpoint" "$peer_endpoint" "$mode" "$vni" "$vxlan_port" "$family"
    if [[ $check_only == true ]]; then return 0; fi
    signature="$owner $mode $local_endpoint $peer_endpoint $inner_local $inner_peer"
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "$net_dir/$interface/ifalias") == "$signature" ]] || die "$interface already exists with a different configuration. Check its details and stop it before reconfiguring."
        if [[ $mode == vxlan ]]; then
            details=$(ip -d -o link show dev "$interface")
            [[ " $details " == *" vxlan id $vni "* && " $details " == *" dstport $vxlan_port "* ]] ||
                die 'Stop the existing VXLAN tunnel before changing its VNI or UDP port.'
        fi
        ip link set dev "$interface" mtu "$mtu"
        ip -4 address replace "$inner_local" peer "$inner_peer/32" dev "$interface"
        ip link set dev "$interface" up
    else
        if [[ $mode == vxlan ]]; then
            ip link add "$interface" type vxlan id "$vni" local "$local_endpoint" remote "$peer_endpoint" \
                dev "$underlay" dstport "$vxlan_port" nolearning || die 'Could not create VXLAN. Check kernel support and whether this VNI and port are already in use.'
        else
            ip "$family" tunnel add "$interface" mode "$mode" local "$local_endpoint" remote "$peer_endpoint" || die 'Could not create GRE. Check for an existing tunnel using these endpoints and GRE support on this server.'
        fi
        if ! ip link set dev "$interface" mtu "$mtu" ||
           ! ip -4 address add "$inner_local" peer "$inner_peer/32" dev "$interface" ||
           ! ip link set dev "$interface" up ||
           ! ip link set dev "$interface" alias "$signature"; then
            ip link delete dev "$interface"
            die 'Could not configure the new GRE interface.'
        fi
    fi

    enable_tunnel_forwarding
    printf 'Tunnel %s ready. Local IPv4 %s, peer IPv4 %s. MTU %s bytes (%s).\n' "$interface" "$inner_local" "$inner_peer" "$mtu" "$requested_mtu"
    if [[ $mode == vxlan ]]; then
        printf 'VXLAN VNI %s, UDP port %s. Use these values on the peer.\n' "$vni" "$vxlan_port"
    fi
}

managed_file() {
    local file=${1:-$unit_file} first_line
    [[ -f $file && ! -L $file ]] &&
        IFS= read -r first_line < "$file" && [[ $first_line == "$unit_marker" ]]
}

read_saved_tunnel() {
    local file=$1 line
    managed_file "$file" || return 1
    while IFS= read -r line; do
        if [[ $line == ExecStart=*' up '* ]]; then
            IFS=' ' read -r saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port <<< "${line#* up }"
            saved_a=${saved_a:-10.200.0.1}
            saved_b=${saved_b:-10.200.0.2}
            saved_mtu=${saved_mtu:-auto}
            saved_type=${saved_type:-gre}
            return 0
        fi
    done < "$file"
    return 1
}

assert_unique() {
    local a_ipv4=$1 b_ipv4=$2 local_endpoint=$3 peer_endpoint=$4 entry
    local mode=$5 vni=$6 vxlan_port=$7 family=$8
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4

    for entry in "$unit_dir"/gre-tunnel.service "$unit_dir"/gre-tunnel-iran*.service; do
        [[ $entry != "$unit_file" ]] && read_saved_tunnel "$entry" || continue
        if [[ $a_ipv4 == "$saved_a" || $a_ipv4 == "$saved_b" || $b_ipv4 == "$saved_a" || $b_ipv4 == "$saved_b" ]]; then
            die "An inner IPv4 address is already reserved by ${entry##*/}. Choose a different tunnel number or IPv4 pair."
        fi
        if [[ $mode == vxlan && $saved_type == vxlan && $vni == "$saved_vni" && $vxlan_port == "$saved_port" &&
              $family == "$(endpoint_family "$saved_local")" ]]; then
            die "VXLAN VNI $vni and UDP port $vxlan_port are already reserved by ${entry##*/}."
        fi
        if [[ $mode != vxlan && $saved_type != vxlan && $local_endpoint == "$saved_local" && $peer_endpoint == "$saved_remote" ]]; then
            die "These endpoints already belong to ${entry##*/}."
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
    systemctl daemon-reload && systemctl enable --now "$speed_service" || die 'Could not start the speed listener service.'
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

valid_port_rule() {
    [[ $1 == tcp || $1 == udp ]] && ipv4 "$2" && port_number "$3" && port_number "$4" &&
        [[ -z $6 && ( -z $5 || $5 == paused ) ]]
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
        printf 'add rule ip %s incoming iifname != "%s" ip daddr %s fib daddr type local %s dport %s counter dnat to %s:%s\n' \
            "$port_table" "$interface" "$address" "$proto" "$public_port" "$tunnel_peer_ipv4" "$peer_port"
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
    nft -f - <<< "$batch"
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
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
                    index(line, " dnat to " peer ":" dest " ") { incoming = 1 }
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
    local protocol=$1 address=$2 port=$3 file sockets flag=t
    for file in "$ports_dir"/*.rules; do
        [[ -f $file && $file != "$ports_dir/$interface.rules" ]] || continue
        if awk -v proto="$protocol" -v addr="$address" -v port="$port" \
            '$1 == proto && $2 == addr && $3 == port { found = 1 } END { exit !found }' "$file"; then
            die "Port $port/$protocol on $address belongs to another tunnel."
        fi
    done
    if [[ ${4-} == paused ]]; then return 0; fi
    if [[ $protocol == udp ]]; then flag=u; fi
    sockets=$(ss -H "-ln$flag" "sport = :$port") || die 'Could not check local listeners.'
    if awk -v addr="$address:$port" -v port=":$port" \
        '$4 == addr || $4 == "0.0.0.0" port || $4 == "*" port || $4 == "[::]" port || $4 == "::" port { found = 1 } END { exit !found }' <<< "$sockets"; then
        die "A local service is listening on $address:$port/$protocol. Choose a free port."
    fi
}

load_port_service() {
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
    ipv4 "$address" && [[ $incoming =~ ^[0-9]+(,[0-9]+)*$ ]] ||
        die 'Enter a local IPv4 address and ports from 1 to 65535.'
    IFS=, read -r -a public_ports <<< "$incoming"
    if (( $# == 4 )); then
        ((${#public_ports[@]} == 1)) && port_number "$peer_port" ||
            die 'Specify a peer port from 1 to 65535 for a single incoming port.'
    fi
    if [[ $action != add && ${#public_ports[@]} != 1 ]]; then
        die 'Select one incoming port to edit or remove.'
    fi
    for port in "${public_ports[@]}"; do
        port_number "$port" || die 'Enter ports from 1 to 65535.'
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
        read -r -p "Incoming port [$default_port]: " public_port || return 0
    else
        read -r -p 'Incoming port(s), comma-separated: ' public_port || return 0
    fi
    public_port=${public_port:-$default_port}
    local -a args=("${protocol:-$default_protocol}" "${address:-$default_address}" "$public_port")
    if [[ $public_port != *,* && -n $public_port ]]; then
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
    local choice number rule answer verb proto address public_port peer_port rule_state
    local -a rules
    while true; do
        rules=()
        if [[ -s $ports_dir/$interface.rules ]]; then
            mapfile -t rules < "$ports_dir/$interface.rules"
        fi
        ports_list --snapshot "${rules[@]}"
        printf '\n  1  Add ports          4  Refresh\n  2  Edit by number     5  Pause / resume by number\n  3  Remove by number   6  Undo last rule change\n  0  Back\n'
        read -r -p 'Select: ' choice || return 0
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
    local fragment script_tmp='' unit_tmp='' peer_option='' speed_ready=true
    fragment=$(systemctl show --property=FragmentPath --value "$service" 2>/dev/null) || fragment=''
    if [[ -e $unit_file || -L $unit_file || -n $fragment ]]; then
        [[ -z $fragment || $fragment == "$unit_file" ]] && managed_file || die "$service is managed outside this script."
    fi

    if (( $# == 3 )); then
        set -- "$@" "$default_a" "$default_b"
    fi
    if [[ $peer_number != legacy ]]; then
        peer_option=" --peer $peer_number"
    fi
    # Reuse the normal setup path to validate the arguments and check the live tunnel.
    (up "$@")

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
    systemctl enable --now "$service"
    printf '%s is enabled at boot.\n' "$service"
    case ${1,,} in
        b|iran)
            if ! command -v iperf3 >/dev/null; then
                remove_speed_service
            elif ! install_speed_service "$peer_option"; then
                printf 'Tunnel saved. The automatic speed listener needs attention before speed tests.\n' >&2
                speed_ready=false
            fi
            ;;
        a|kharej) remove_speed_service ;;
    esac
    if [[ $peer_number != legacy ]]; then
        printf 'Use tunnel number %s on the other server.\n' "$peer_number"
    fi
    if (test_tunnel); then
        if [[ $ask_ports == true && -t 0 ]]; then
            offer_port_forwarding
        fi
    else
        printf 'Setup is saved. You can retry the ping test from the dashboard.\n'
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
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port peer_role
    local -a command=(sudo bash gre-tunnel.sh)
    read_saved_tunnel "$unit_file" || die 'Install the tunnel as a boot service to preview the other end.'
    case ${saved_role,,} in
        a|kharej) peer_role=b ;;
        b|iran) peer_role=a ;;
        *) die 'The saved tunnel has an unknown server role.' ;;
    esac
    if [[ $peer_number != legacy ]]; then command+=(--peer "$peer_number"); fi
    command+=(install "$peer_role" "$saved_remote" "$saved_local" "$saved_a" "$saved_b" "$saved_mtu")
    if [[ $saved_type == vxlan ]]; then command+=(vxlan "$saved_vni" "$saved_port"); fi
    printf '\nPeer setup preview\nRun on the other server from the directory containing gre-tunnel.sh.\n\n'
    printf '%q ' "${command[@]}"
    printf '\n'
}

edit_tunnel() (
    (( EUID == 0 )) || die 'Run the dashboard with sudo to edit tunnels.'
    require_systemd
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
    local staged='' backup='' rollback=false port_active=false speed_active=false index value answer fragment
    local -a labels=('Local endpoint' 'Peer endpoint' 'Kharej tunnel IPv4' 'Iran tunnel IPv4' 'MTU' 'Tunnel type (gre/vxlan)')
    local -a settings args old_args
    local original

    original=$(cat -- "$unit_file" 2>/dev/null) || die 'Install the tunnel as a boot service before editing it.'
    read_saved_tunnel "$unit_file" || die 'Could not read the saved tunnel settings.'
    settings=("$saved_local" "$saved_remote" "$saved_a" "$saved_b" "$saved_mtu" "$saved_type")
    old_args=("$saved_role" "${settings[@]:0:5}")
    if [[ $saved_type == vxlan ]]; then old_args+=(vxlan "$saved_vni" "$saved_port"); fi
    printf '\nEdit tunnel #%s\nPress Enter to keep a value. The tunnel will restart when you apply changes.\n' "$peer_number"
    for index in "${!labels[@]}"; do
        read -r -p "${labels[index]} [${settings[index]}]: " value || return 0
        settings[index]=${value:-${settings[index]}}
    done
    args=("$saved_role" "${settings[@]:0:5}")
    case ${settings[5],,} in
        gre) ;;
        vxlan)
            saved_vni=${saved_vni:-$default_vni}
            saved_port=${saved_port:-$default_vxlan_port}
            read -r -p "VXLAN VNI [$saved_vni]: " value || return 0
            args+=(vxlan "${value:-$saved_vni}")
            read -r -p "VXLAN UDP port [$saved_port]: " value || return 0
            args+=("${value:-$saved_port}")
            ;;
        *) die 'Choose GRE or VXLAN.' ;;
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
    rm -f -- "$unit_file" "$installed_script" "$names_dir/$interface.name" "$ports_dir/$interface.undo"
    clear_tunnel_traffic || printf 'Could not clear saved traffic totals.\n' >&2
    remove_traffic_limit_guard || printf 'Could not remove the traffic limit startup check.\n' >&2
    systemctl daemon-reload
    printf '%s was removed.\n' "$service"
}

upgrade_saved_tunnels() {
    local file number found=false result=0
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
        if [[ $saved_type == vxlan ]]; then
            args+=(vxlan "$saved_vni" "$saved_port")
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
        local role=${1-} local_name peer_name local_endpoint peer_endpoint family detected candidates a_ipv4 b_ipv4 type vni port
        local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
        if ! read_saved_tunnel "$unit_file"; then
            saved_a=$default_a saved_b=$default_b saved_mtu=auto saved_type=gre saved_vni='' saved_port=''
        fi
        if [[ -z $role ]]; then
            read -r -p 'This server (a for Kharej, b for Iran): ' role
        fi
        case ${role,,} in
            a|kharej) local_name=Kharej; peer_name=Iran ;;
            b|iran) local_name=Iran; peer_name=Kharej ;;
            *) die 'Use role a (Kharej) or b (Iran).' ;;
        esac
        printf '\nConfigure %s -> %s (tunnel %s)\n' "$local_name" "$peer_name" "$peer_number"
        read -r -p "Tunnel type (gre/vxlan) [$saved_type]: " type
        type=${type:-$saved_type}
        case ${type,,} in
            gre) type=gre ;;
            vxlan)
                type=vxlan
                saved_vni=${saved_vni:-$default_vni}
                saved_port=${saved_port:-$default_vxlan_port}
                read -r -p "VXLAN VNI [$saved_vni]: " vni
                read -r -p "VXLAN UDP port [$saved_port]: " port
                vni=${vni:-$saved_vni}
                port=${port:-$saved_port}
                validate_vxlan "$vni" "$port"
                ;;
            *) die 'Choose GRE or VXLAN.' ;;
        esac
        read -r -p "$peer_name endpoint IPv4 or IPv6: " peer_endpoint
        family=$(endpoint_family "$peer_endpoint") || die 'Enter the peer endpoint as an IPv4 or IPv6 address.'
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
        set -- "$role" "$local_endpoint" "$peer_endpoint" "${a_ipv4:-$saved_a}" "${b_ipv4:-$saved_b}" "$saved_mtu"
        if [[ $type == vxlan ]]; then
            set -- "$@" vxlan "$vni" "$port"
        fi
        set -- --offer-ports "$@"
    fi
    "$action" "$@"
}

tunnel_info() {
    local boot_state='Manual' tunnel_state=Disconnected has_saved=false
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local saved_role saved_local saved_remote saved_a saved_b saved_mtu saved_type saved_vni saved_port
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
    if [[ $tunnel_mode == vxlan ]]; then
        tunnel_mode=VXLAN
    else
        tunnel_mode=GRE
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

sample_tunnel_traffic() (
    local file device result=0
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
)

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
    local choice summary
    while true; do
        summary=$(traffic_limit_summary "$interface")
        printf '\nTraffic limit / Tunnel #%s\n  %s\n' "$peer_number" "${summary:-No limit set}"
        printf '\n  1  Set / edit limit     4  Start tunnel\n  2  Reset limit usage    5  Reset displayed totals\n  3  Remove limit         0  Back\n'
        read -r -p 'Select: ' choice || return 0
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

dashboard_traffic() {
    local file=$traffic_dir/$1 day day_rx=0 day_tx=0 month_rx=0 month_tx=0
    local epoch offset_rx offset_tx
    local -a traffic_state=()
    if [[ ! -f $file ]] || ! read_traffic_state "$file" 2>/dev/null; then
        printf '  %-9s %s\n  %-9s %s\n' 'Today' 'No samples' 'Month' 'No samples'
        return
    fi
    printf -v day '%(%F)T' -1
    if [[ $day == "${traffic_state[2]}" ]]; then day_rx=${traffic_state[5]} day_tx=${traffic_state[6]}; fi
    if [[ ${day%-*} == "${traffic_state[2]%-*}" ]]; then month_rx=${traffic_state[7]} month_tx=${traffic_state[8]}; fi
    if [[ -f $file.daily-display ]] && read -r epoch offset_rx offset_tx 2>/dev/null < "$file.daily-display" &&
        [[ $epoch == "$day" && $offset_rx =~ ^(0|[1-9][0-9]{0,17})$ && $offset_tx =~ ^(0|[1-9][0-9]{0,17})$ ]]; then
        day_rx=$((day_rx > offset_rx ? day_rx - offset_rx : 0)) day_tx=$((day_tx > offset_tx ? day_tx - offset_tx : 0))
    fi
    if [[ -f $file.monthly-display ]] && read -r epoch offset_rx offset_tx 2>/dev/null < "$file.monthly-display" &&
        [[ $epoch == "${day%-*}" && $offset_rx =~ ^(0|[1-9][0-9]{0,17})$ && $offset_tx =~ ^(0|[1-9][0-9]{0,17})$ ]]; then
        month_rx=$((month_rx > offset_rx ? month_rx - offset_rx : 0)) month_tx=$((month_tx > offset_tx ? month_tx - offset_tx : 0))
    fi
    LC_ALL=C awk -v dr="$day_rx" -v dt="$day_tx" -v mr="$month_rx" -v mt="$month_tx" '
        function size(bytes, unit) {
            unit = 1
            while (bytes >= 1024 && unit < 5) { bytes /= 1024; unit++ }
            return sprintf(unit == 1 ? "%.0f %s" : "%.1f %s", bytes, units[unit])
        }
        BEGIN {
            split("B KiB MiB GiB TiB", units, " ")
            printf "  %-9s RX %s / TX %s\n", "Today", size(dr), size(dt)
            printf "  %-9s RX %s / TX %s\n", "Month", size(mr), size(mt)
        }
    '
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
            good:*|'status:Link up'|status:Active|status:Enabled|status:On|status:*' ms') color=$'\e[1;32m' ;;
            down:*|'status:Link down'|'status:Tunnel down'|'status:Not loaded'|status:Paused|status:Unverified|status:Off|status:Unavailable|'status:No reply'|status:*' Reached')
                color=$'\e[1;33m' ;;
            mode:GRE) color=$'\e[1;34m' ;;
            mode:VXLAN) color=$'\e[1;35m' ;;
        esac
    fi
    if [[ -n $color ]]; then
        printf '%s%s\e[0m' "$color" "$label"
    else
        printf '%s' "$label"
    fi
}

server_network_info() {
    local response org city region country location='' pattern='^AS[0-9]+ [^[:cntrl:]]+$'
    local -a fields
    command -v curl >/dev/null || return 0
    response=$(curl --fail --silent --connect-timeout 1 --max-time 2 --max-filesize 2048 https://ipinfo.io/json 2>/dev/null) || return 0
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

dashboard_tunnel_activity() {
    local device=$1 result=$2
    local proto address incoming destination extra ports='' rules=$ports_dir/$device.rules
    local -A seen_ports=()
    printf '  %-9s %s\n' 'Ping' "$(ui_text status "$result")"
    if [[ -s $rules ]]; then
        while read -r proto address incoming destination extra; do
            [[ $proto == tcp || $proto == udp ]] && ipv4 "$address" && port_number "$incoming" &&
                port_number "$destination" && [[ -z $extra ]] || continue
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

dashboard() {
    local network_info=$1 columns=$2
    shift 2
    local host_ipv4 host_ipv6 data number label state boot local_address remote_address inside_local inside_peer mode
    local ipv4_forward ipv6_forward bbr_status server_edge device result up=0 total up_segments up_bar down_bar
    local left_card='' card name quota
    local -a rows=()
    local -A probes=()
    host_ipv4=$(host_addresses -4)
    host_ipv6=$(host_addresses -6)
    ipv4_forward=$(forwarding_state net.ipv4.ip_forward)
    ipv6_forward=$(forwarding_state net.ipv6.conf.all.forwarding)
    bbr_status=$(bbr_state)
    server_edge=$(ui_text heading '|')
    printf '\n%s  /  %s  |  Updated %(%H:%M:%S)T\n' "$(ui_text heading 'Tunnel dashboard')" "${HOSTNAME:-Unknown}" -1
    printf '  %s\n' "$(ui_text heading '+-- Server status ----------------')"
    printf '  %s  IPv4           %s\n  %s  IPv6           %s\n' \
        "$server_edge" "${host_ipv4:-None}" "$server_edge" "${host_ipv6:-None}"
    if [[ -n $network_info ]]; then
        while read -r label data; do
            printf '  %s  %-14s %s\n' "$server_edge" "$label" "$data"
        done <<< "$network_info"
    fi
    printf '  %s  IP forwarding  IPv4 %s  |  IPv6 %s\n' "$server_edge" \
        "$(ui_text status "$ipv4_forward")" "$(ui_text status "$ipv6_forward")"
    printf '  %s  TCP BBR        %s\n' "$server_edge" "$(ui_text status "$bbr_status")"
    printf '  %s\n' "$(ui_text heading '+---------------------------------')"
    for number in "$@"; do
        data=$(
            if [[ $number != legacy ]]; then
                select_peer "$number"
            fi
            tunnel_info
        ) || continue
        rows+=("$data")
        read -r label state _ _ _ _ inside_peer _ <<< "$data"
        if [[ $state == Connected ]]; then
            ((up += 1))
            if [[ -n ${ping_dir:-} ]]; then
                device=gre-tunnel
                if [[ $label != legacy ]]; then device=gre-iran$label; fi
                sample_dashboard_ping "$device" "$inside_peer" > "$ping_dir/$device" &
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
        read -r label state boot local_address remote_address inside_local inside_peer mode <<< "$data"
        device=gre-tunnel
        if [[ $label != legacy ]]; then device=gre-iran$label; fi
        case $state in
            Connected)
                state='Link up'
                if [[ -n ${probes[$device]:-} ]]; then
                    if ! wait "${probes[$device]}" || ! read -r result < "$ping_dir/$device" || [[ -z $result ]]; then
                        result='Unavailable'
                    fi
                else
                    result=$(sample_dashboard_ping "$device" "$inside_peer")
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
            printf '%s   %s   %s\n' "$(ui_text heading "#$label${name:+ $name}")" "$(ui_text mode "$mode")" \
                "$(ui_text status "$state")"
            printf '  %-9s %s\n  %-9s %s -> %s\n  %-9s %s\n' \
                'Peer' "$remote_address" 'Tunnel IP' "$inside_local" "$inside_peer" 'Boot' "$boot"
            dashboard_tunnel_activity "$device" "$result"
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

update_server() {
    (( EUID == 0 )) || die 'Run the dashboard with sudo to update the server.'
    command -v apt >/dev/null || die 'Update server requires APT on this server.'
    apt update && apt upgrade -y && apt full-upgrade -y && apt autoremove -y || return "$?"
    printf '\nServer update complete.\n'
}

optimize_server() (
    (( EUID == 0 )) || die 'Run this command with sudo to optimize the server.'
    local update_status='OK' bbr_status='OK' forward_status='OK' mtu_status='OK'
    local result=0

    printf '\n=== Server Optimization ===\n'

    printf '\n[1/4] Updating server packages...\n'
    if ! (update_server); then
        update_status='Failed'
        result=1
    fi

    printf '\n[2/4] Enabling TCP BBR...\n'
    if ! (enable_bbr); then
        bbr_status='Failed'
        result=1
    fi

    printf '\n[3/4] Enabling IP forwarding...\n'
    if ! (enable_all_forwarding); then
        forward_status='Failed'
        result=1
    fi

    printf '\n[4/4] Setting automatic tunnel MTU...\n'
    if ! (set_auto_mtu); then
        mtu_status='Failed'
        result=1
    fi

    printf '\nOptimization summary\n'
    printf '  %-18s %s\n' 'Server update' "$update_status"
    printf '  %-18s %s\n' 'TCP BBR' "$bbr_status"
    printf '  %-18s %s\n' 'IP forwarding' "$forward_status"
    printf '  %-18s %s\n' 'Auto MTU' "$mtu_status"

    return "$result"
)

require_dns_resolver() {
    require_systemd
    command -v resolvectl >/dev/null && systemctl is-active --quiet systemd-resolved.service ||
        die 'DNS settings require an active systemd-resolved service.'
    [[ $(realpath -e /etc/resolv.conf 2>/dev/null) == /run/systemd/resolve/stub-resolv.conf ]] ||
        die 'This server uses a different DNS setup. Use its network manager to change DNS.'
}

change_dns() (
    local provider=$1 addresses='' staged='' backup='' configured
    require_dns_resolver
    lock_changes /run/gre-tunnel-dns.lock || die 'Could not lock DNS settings.'
    case $provider in
        Quad9) addresses='9.9.9.9 149.112.112.112' ;;
        Cloudflare) addresses='1.1.1.1 1.0.0.1' ;;
        Google) addresses='8.8.8.8 8.8.4.4' ;;
        restore) ;;
        *) die 'Unknown DNS preset.' ;;
    esac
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
)

dns_menu() {
    local choice provider
    require_dns_resolver
    printf '\nDNS settings  /  %s\n' "${HOSTNAME:-Unknown}"
    resolvectl dns || return 1
    cat <<'EOF'

  1  Quad9       9.9.9.9 / 149.112.112.112  (malware blocking)
  2  Cloudflare  1.1.1.1 / 1.0.0.1
  3  Google      8.8.8.8 / 8.8.4.4
  4  Test current DNS
  5  Restore previous DNS setup
  0  Back
EOF
    read -r -p 'Select: ' choice || return 0
    case $choice in
        1) provider=Quad9 ;;
        2) provider=Cloudflare ;;
        3) provider=Google ;;
        4) timeout 12s resolvectl query example.com; return $? ;;
        5) provider=restore ;;
        0|'') return 0 ;;
        *) die 'Choose a DNS option from the menu.' ;;
    esac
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
        return 0
    fi
    backup=$(mktemp -- "$current.backup.XXXXXX") || die 'Could not prepare a backup.'
    cp -p -- "$current" "$backup" || die 'Could not back up the current script.'
    chown --reference="$current" -- "$download" && chmod --reference="$current" -- "$download" ||
        die 'Could not preserve the script ownership and permissions.'
    mv -fT -- "$backup" "$current.previous" || die 'Could not save the backup.'
    mv -fT -- "$download" "$current" || die 'Could not replace the script.'
    printf 'Updated %s\nBackup saved to %s.previous\n' "$current" "$current"
)

cleanup_dashboard() {
    if [[ -n $network_job ]]; then wait "$network_job" 2>/dev/null || true; fi
    if [[ -n $traffic_job ]]; then wait "$traffic_job" 2>/dev/null || true; fi
    if [[ -n $ping_dir ]]; then rm -rf -- "$ping_dir"; fi
}

# Previously installed updaters recognize this entry point literally.
menu() {
    dashboard_menu
}

dashboard_menu() (
    [[ -t 0 ]] || die 'Open the menu in a terminal or use explicit arguments. See --help.'
    local choice number suggested action result network_info='' network_job='' notice='' ui_color='' ping_dir='' pending=''
    local dashboard_refresh=10 frame refresh_started remaining redraw=false columns traffic_job=''
    local -a args tunnels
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
        printf '\n%s\n' "$(ui_text heading Actions)"
        cat <<'EOF'
  1  Add on Kharej
  2  Add on Iran
  3  Tunnel controls
  4  Port forwarding
  5  Remove tunnel
  6  Update server
  7  Update script
  8  Optimize server
  M  More actions
  0  Exit
EOF
        if [[ -n $notice ]]; then printf '\n  %s\n' "$notice"; notice=''; fi
        if [[ -n $ping_dir && -s $ping_dir/traffic-error ]]; then
            printf '\n  %s\n' "$(<"$ping_dir/traffic-error")"
            rm -f -- "$ping_dir/traffic-error" || true
        fi
        remaining=$((dashboard_refresh - (SECONDS - refresh_started)))
        if (( remaining < 1 )); then remaining=1; fi
        choice=''
        result=0
        # Keep the refresh timer independent of Readline and ANSI redraw.
        read -r -t "$remaining" -p "Select: $pending" choice || result=$?
        choice=$pending$choice
        if (( result != 0 )); then
            if (( result <= 128 )); then return 0; fi
            pending=$choice
            continue
        fi
        pending=''
        case ${choice,,} in
            1) choice=add-kharej ;;
            2) choice=add-iran ;;
            3) choice=controls ;;
            4) choice=ports ;;
            5) choice=remove ;;
            6) choice=update-server ;;
            7) choice=update-script ;;
            8) choice=optimize-server ;;
            m)
                printf '\n%s\n' "$(ui_text heading 'More actions')"
                cat <<'EOF'
  1  Bandwidth
  2  IP forwarding
  3  Benchmark (Bench.sh)
  4  Cloudflare WARP (warp-yg)
  5  DNS settings
  6  LightKnightBBR
  7  Media IP Check
  0  Back
EOF
                read -r -p 'Select: ' choice || return 0
                case ${choice,,} in
                    1) choice=bandwidth ;;
                    2) choice=forwarding ;;
                    3) choice=benchmark ;;
                    4) choice=cf-warp ;;
                    5) choice=dns ;;
                    6) choice=lightknight-bbr ;;
                    7) choice=media-ip-check ;;
                    0|'') continue ;;
                    *) notice='Choose an option from More actions.'; continue ;;
                esac
                ;;
            0) return ;;
            *) notice='Choose an option from the menu.'; continue ;;
        esac
        case $choice in
            add-kharej) args=(install a) ;;
            add-iran) args=(install b) ;;
            controls)
                cat <<'EOF'

Tunnel controls
  1   Start         6   Ping peer
  2   Stop          7   Rename tunnel
  3   Restart       8   Ping history
  4   Logs          9   Peer setup preview
  5   Details      10   Edit tunnel
                   11   Traffic limit
  0   Back
EOF
                read -r -p 'Select: ' action || return 0
                case $action in
                    1) args=(start --offer-ports) ;;
                    2) args=(down) ;;
                    3) args=(restart) ;;
                    4) args=(logs) ;;
                    5) args=(status brief) ;;
                    6) args=(test) ;;
                    7) args=(rename) ;;
                    8) choice=ping-history; args=() ;;
                    9) args=(peer-preview) ;;
                    10) args=(edit) ;;
                    11) args=(traffic-limit) ;;
                    *) continue ;;
                esac
                ;;
            ports) args=(ports-menu) ;;
            bandwidth) args=(bandwidth) ;;
            remove) args=(uninstall) ;;
            forwarding)
                printf '\nServer-wide IP forwarding\n  IPv4 %s  |  IPv6 %s\n\n  1  Enable IPv4   2  Enable IPv6   0  Back\n' \
                    "$(forwarding_state net.ipv4.ip_forward)" "$(forwarding_state net.ipv6.conf.all.forwarding)"
                read -r -p 'Select: ' action || return 0
                case $action in
                    1) args=(forwarding 4) ;;
                    2) args=(forwarding 6) ;;
                    *) continue ;;
                esac
                ;;
            benchmark|cf-warp|media-ip-check) args=("$choice") ;;
            dns) args=(dns-menu) ;;
            lightknight-bbr) args=(lightknight-bbr) ;;
            update-script) args=(update-script) ;;
            update-server)
                printf '\nUpdate packages on %s. APT may remove packages during the upgrade and cleanup.\n' "${HOSTNAME:-this server}"
                read -r -p 'Start server update? [y/N] ' action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
                args=(update-server)
                ;;
            optimize-server)
                printf '\nOptimize %s in one step:\n' "${HOSTNAME:-this server}"
                printf '  1. Update server packages (APT)\n'
                printf '  2. Enable TCP BBR (fq + bbr)\n'
                printf '  3. Enable IPv4 and IPv6 forwarding\n'
                printf '  4. Set automatic MTU on managed tunnels\n'
                read -r -p 'Start server optimization? [y/N] ' action || return 0
                [[ ${action,,} == y || ${action,,} == yes ]] || continue
                args=(optimize-server)
                ;;
        esac
        if [[ $choice != update-server && $choice != optimize-server && $choice != update-script && $choice != forwarding &&
              $choice != dns && $choice != lightknight-bbr && $choice != benchmark && $choice != cf-warp &&
              $choice != media-ip-check ]]; then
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
    speed-listen) speed_test listen ;;
    speed-test) speed_test "${2-send}" ;;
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
    bbr) enable_bbr ;;
    auto-mtu) set_auto_mtu ;;
    dns-menu) dns_menu ;;
    lightknight-bbr) lightknight_bbr ;;
    benchmark|cf-warp|media-ip-check) run_server_tool "$1" ;;
    update-server) update_server ;;
    optimize-server) optimize_server ;;
    update-script) update_script ;;
    upgrade) upgrade_saved_tunnels ;;
    _speed-server) speed_server ;;
    start|restart) manage_service "$@" ;;
    logs) service_logs ;;
    rename) rename_tunnel ;;
    peer-preview) peer_setup_preview ;;
    edit) edit_tunnel ;;
    traffic-limit) traffic_limit_menu ;;
    down) down ;;
    uninstall) uninstall_service ;;
    _remove-interface) remove_interface ;;
    *) die 'Unknown command. See --help.' ;;
esac
