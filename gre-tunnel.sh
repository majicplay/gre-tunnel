#!/usr/bin/env bash
set -euo pipefail

interface=gre-tunnel
owner=gre-tunnel.sh
service=gre-tunnel.service
unit_file=/etc/systemd/system/$service
installed_script=/usr/local/lib/gre-tunnel/gre-tunnel.sh
unit_marker='# Installed by gre-tunnel.sh'

usage() {
    cat <<'EOF'
Usage:
  sudo bash gre-tunnel.sh
  sudo bash gre-tunnel.sh up ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4]
  sudo bash gre-tunnel.sh install [ROLE LOCAL_ENDPOINT PEER_ENDPOINT [A_IPV4 B_IPV4]]
  sudo bash gre-tunnel.sh install ROLE
  bash gre-tunnel.sh status
  bash gre-tunnel.sh test
  sudo bash gre-tunnel.sh start
  sudo bash gre-tunnel.sh restart
  sudo bash gre-tunnel.sh logs
  sudo bash gre-tunnel.sh down
  sudo bash gre-tunnel.sh uninstall

Use role a (Kharej) or b (Iran). Reverse the endpoint arguments on the
other server. Endpoints must both be IPv4 or both be routed IPv6.
The inner IPv4 addresses default to 10.200.0.1 (Kharej) and 10.200.0.2 (Iran).
If overriding them, pass A_IPV4 and B_IPV4 in the same order on both servers.
Use addresses that aren't already in use on either network.
Run without arguments to open the dashboard. Guided setup detects the local
endpoint from the route to the peer. Installation starts the tunnel, enables
it at boot on a systemd server, and tests ping to the peer's tunnel IPv4.
Use down to stop it for this boot, or uninstall to remove startup at boot.
EOF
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

detect_endpoint() {
    local route
    local source_pattern='[[:space:]]src[[:space:]]+([^[:space:]]+)'
    local device_pattern='[[:space:]]dev[[:space:]]+(lo|gre-tunnel)([[:space:]]|$)'
    route=$(ip "$1" -o route get "$2" 2>/dev/null) || return 1
    [[ ! $route =~ $device_pattern && $route =~ $source_pattern ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

host_addresses() {
    ip -o "$1" address show scope global | awk -v tunnel="$interface" '
        {
            split($2, name, "@")
            if (name[1] == tunnel) next
            sub(/\/.*/, "", $4)
            printf "%s%s", separator, $4
            separator = ", "
        }
    '
}

read_tunnel() {
    local marker
    IFS=' ' read -r marker tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4 \
        2>/dev/null < "/sys/class/net/$interface/ifalias" && [[ $marker == "$owner" ]]
}

test_tunnel() {
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    read_tunnel && ipv4 "$tunnel_peer_ipv4" || die 'Set up or start the GRE tunnel before testing.'
    command -v ping >/dev/null || die 'Install iputils-ping to test tunnel connectivity.'
    printf '\nPing test  %s -> %s  via %s\n' "$tunnel_ipv4" "$tunnel_peer_ipv4" "$interface"
    if ping -n -4 -I "$interface" -c 3 -W 2 "$tunnel_peer_ipv4"; then
        printf 'Result     Peer replied. See packet loss and round-trip times above.\n'
    else
        printf 'Result     Ping failed. Bring up the other side and run the test again.\n' >&2
        return 1
    fi
}

status() {
    dashboard
    if ip link show dev "$interface" >/dev/null 2>&1; then
        printf '\nInterface details\n'
        ip -d link show dev "$interface"
        ip -4 address show dev "$interface"
    fi
}

lock_changes() {
    (( EUID == 0 )) || die 'Run this command with sudo.'
    command -v flock >/dev/null || die 'Install util-linux for the flock command.'
    local lock_fd
    exec {lock_fd}>"$1"
    flock -x "$lock_fd"
}

remove_interface() {
    lock_changes /run/gre-tunnel.lock
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "/sys/class/net/$interface/ifalias") == "$owner "* ]] || die "$interface is managed outside this script."
        ip link delete dev "$interface"
    fi
    printf 'Tunnel %s is down.\n' "$interface"
}

up() {
    (( $# == 3 || $# == 5 )) || die 'See --help for the up command.'
    local role=$1 local_endpoint=$2 peer_endpoint=$3
    local a_ipv4=${4-10.200.0.1} b_ipv4=${5-10.200.0.2}
    local inner_local inner_peer family mode local_addresses peer_route signature

    ipv4 "$a_ipv4" && ipv4 "$b_ipv4" || die 'Both inner addresses must be unicast IPv4 addresses without a prefix.'
    [[ $a_ipv4 != "$b_ipv4" ]] || die 'Choose two different inner IPv4 addresses.'
    case ${role,,} in
        a|kharej) inner_local=$a_ipv4; inner_peer=$b_ipv4 ;;
        b|iran) inner_local=$b_ipv4; inner_peer=$a_ipv4 ;;
        *) die 'Use role a (Kharej) or b (Iran).' ;;
    esac

    family=$(endpoint_family "$local_endpoint") || die 'Enter a valid local IPv4 or IPv6 endpoint without a prefix or scope ID.'
    [[ $family == "$(endpoint_family "$peer_endpoint")" ]] || die 'Use two IPv4 endpoints or two IPv6 endpoints.'
    mode=gre
    if [[ $family == -6 ]]; then
        mode=ip6gre
    fi
    [[ $local_endpoint != "$peer_endpoint" ]] || die 'Choose two different endpoints.'
    if [[ $family == -4 && ( $a_ipv4 == "$local_endpoint" || $a_ipv4 == "$peer_endpoint" || $b_ipv4 == "$local_endpoint" || $b_ipv4 == "$peer_endpoint" ) ]]; then
        die 'Choose inner IPv4 addresses different from the server endpoints.'
    fi

    lock_changes /run/gre-tunnel.lock
    signature="$owner $mode $local_endpoint $peer_endpoint $inner_local $inner_peer"
    if ip link show dev "$interface" >/dev/null 2>&1; then
        [[ $(cat "/sys/class/net/$interface/ifalias") == "$signature" ]] || die "$interface already exists with a different configuration. Check status before removing it."
        ip -4 address replace "$inner_local" peer "$inner_peer/32" dev "$interface"
        ip link set dev "$interface" up
    else
        local_addresses=$(ip -o "$family" address show to "$local_endpoint")
        [[ -n $local_addresses ]] || die "$local_endpoint must be assigned to this server."
        peer_route=$(ip "$family" route get "$peer_endpoint" from "$local_endpoint") || die 'The peer endpoint needs an existing route from the local endpoint.'
        case " $peer_route " in
            *' dev lo '*|*' dev lo'$'\n'*) die 'The peer endpoint must be on the other server.' ;;
            *" dev $interface "*|*" dev $interface"$'\n'*) die 'The peer endpoint must be reachable outside the GRE tunnel.' ;;
        esac

        ip "$family" tunnel add "$interface" mode "$mode" local "$local_endpoint" remote "$peer_endpoint" || die 'Could not create GRE. Check for an existing tunnel using these endpoints and GRE support on this server.'
        if ! ip -4 address add "$inner_local" peer "$inner_peer/32" dev "$interface" ||
           ! ip link set dev "$interface" up ||
           ! ip link set dev "$interface" alias "$signature"; then
            ip link delete dev "$interface"
            die 'Could not configure the new GRE interface.'
        fi
    fi

    printf 'Tunnel %s ready. Local IPv4 %s, peer IPv4 %s.\n' "$interface" "$inner_local" "$inner_peer"
}

managed_unit() {
    local first_line
    [[ -f $unit_file && ! -L $unit_file ]] &&
        IFS= read -r first_line < "$unit_file" && [[ $first_line == "$unit_marker" ]]
}

require_systemd() {
    command -v systemctl >/dev/null && systemctl show --property=Version --value >/dev/null 2>&1 ||
        die 'This command requires a running systemd system manager.'
}

install_service() (
    lock_changes /run/gre-tunnel-service.lock
    require_systemd
    local fragment script_tmp='' unit_tmp=''
    fragment=$(systemctl show --property=FragmentPath --value "$service" 2>/dev/null) || fragment=''
    if [[ -e $unit_file || -L $unit_file || -n $fragment ]]; then
        [[ -z $fragment || $fragment == "$unit_file" ]] && managed_unit || die "$service is managed outside this script."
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
Description=Point-to-point GRE tunnel
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $installed_script up $*
ExecStop=/bin/bash $installed_script _remove-interface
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
    if ! (test_tunnel); then
        printf 'Setup is saved. You can retry the ping test from the dashboard.\n'
    fi
)

manage_service() {
    lock_changes /run/gre-tunnel-service.lock
    managed_unit || die 'Set up the boot service before using start or restart.'
    require_systemd
    systemctl "$1" "$service"
    printf '%s is active.\n' "$service"
}

service_logs() {
    managed_unit || die 'Set up the boot service before viewing logs.'
    journalctl --unit="$service" --lines=35 --no-pager
}

down() {
    lock_changes /run/gre-tunnel-service.lock
    if managed_unit; then
        require_systemd
        systemctl stop "$service"
    fi
    remove_interface
}

uninstall_service() {
    lock_changes /run/gre-tunnel-service.lock
    if [[ ! -e $unit_file && ! -L $unit_file ]]; then
        printf '%s is not installed by this script.\n' "$service"
        return
    fi
    managed_unit || die "$service is managed outside this script."
    require_systemd
    systemctl disable --now "$service"
    remove_interface
    rm -f -- "$unit_file" "$installed_script"
    systemctl daemon-reload
    printf '%s was removed.\n' "$service"
}

configure() {
    local action=$1
    shift
    if (( $# <= 1 )); then
        (( EUID == 0 )) || die 'Run this command with sudo.'
        [[ -t 0 ]] || die 'Use explicit arguments in a non-interactive shell. See --help.'
        local role=${1-} local_name peer_name local_endpoint peer_endpoint family detected candidates a_ipv4 b_ipv4
        if [[ -z $role ]]; then
            read -r -p 'This server (a for Kharej, b for Iran): ' role
        fi
        case ${role,,} in
            a|kharej) local_name=Kharej; peer_name=Iran ;;
            b|iran) local_name=Iran; peer_name=Kharej ;;
            *) die 'Use role a (Kharej) or b (Iran).' ;;
        esac
        printf '\nConfigure %s -> %s\n' "$local_name" "$peer_name"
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
        read -r -p 'Inner IPv4 for Kharej [10.200.0.1]: ' a_ipv4
        read -r -p 'Inner IPv4 for Iran [10.200.0.2]: ' b_ipv4
        set -- "$role" "$local_endpoint" "$peer_endpoint" "${a_ipv4:-10.200.0.1}" "${b_ipv4:-10.200.0.2}"
    fi
    "$action" "$@"
}

dashboard() {
    local host_ipv4 host_ipv6 boot_state='Not installed' tunnel_state='Down' live_link
    local tunnel_mode tunnel_local tunnel_remote tunnel_ipv4 tunnel_peer_ipv4
    local heading='' reset=''
    host_ipv4=$(host_addresses -4)
    host_ipv6=$(host_addresses -6)
    if managed_unit; then
        boot_state=$(systemctl is-enabled "$service" 2>/dev/null) || boot_state=${boot_state:-Unknown}
    fi
    live_link=$(ip -o link show up dev "$interface" 2>/dev/null) || live_link=''
    if [[ -n $live_link ]]; then
        tunnel_state=Up
    fi

    if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
        heading=$'\e[1;36m'
        reset=$'\e[0m'
    fi
    printf '\n%s%s\n GRE tunnel dashboard\n%s%s\n' "$heading" '============================================' '============================================' "$reset"
    printf ' %-12s %s\n' 'Host' "${HOSTNAME:-Unknown}" 'Host IPv4' "${host_ipv4:-None}" 'Host IPv6' "${host_ipv6:-None}" 'Tunnel' "$tunnel_state" 'Boot service' "$boot_state"
    if read_tunnel; then
        printf ' %-12s %s\n' 'Endpoints' "$tunnel_local -> $tunnel_remote ($tunnel_mode)" 'Tunnel IPv4' "$tunnel_ipv4 -> $tunnel_peer_ipv4"
    fi
}

menu() {
    [[ -t 0 ]] || die 'Open the menu in a terminal or use explicit arguments. See --help.'
    local choice
    local -a args
    while true; do
        dashboard
        cat <<'EOF'

  1) Set up Kharej (A)       6) Start saved tunnel
  2) Set up Iran (B)         7) Restart saved tunnel
  3) Show tunnel details     8) Show service logs
  4) Test tunnel ping        9) Uninstall tunnel
  5) Stop until reboot      0) Exit
EOF
        read -r -p 'Select an option: ' choice || return 0
        case $choice in
            1) args=(install a) ;;
            2) args=(install b) ;;
            3) args=(status) ;;
            4) args=(test) ;;
            5) args=(down) ;;
            6) args=(start) ;;
            7) args=(restart) ;;
            8) args=(logs) ;;
            9) args=(uninstall) ;;
            0) return ;;
            *) printf 'Choose an option from 0 to 9.\n'; continue ;;
        esac
        if ! "$BASH" "${BASH_SOURCE[0]}" "${args[@]}"; then
            printf 'The command failed. Check the message above.\n' >&2
        fi
    done
}

case ${1-} in
    -h|--help) usage; exit 0 ;;
esac
command -v ip >/dev/null || die 'Install iproute2 for the ip command.'

case ${1-} in
    '') menu ;;
    up) shift; up "$@" ;;
    install) shift; configure install_service "$@" ;;
    status) status ;;
    test) test_tunnel ;;
    start|restart) manage_service "$1" ;;
    logs) service_logs ;;
    down) down ;;
    uninstall) uninstall_service ;;
    _remove-interface) remove_interface ;;
    *) die 'Unknown command. See --help.' ;;
esac
