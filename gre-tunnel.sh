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
  sudo bash gre-tunnel.sh down
  sudo bash gre-tunnel.sh uninstall

Use role a on server A and role b on server B. Reverse the endpoint
arguments on server B. Endpoints must both be IPv4 or both be routed IPv6.
The inner IPv4 addresses default to 10.200.0.1 (A) and 10.200.0.2 (B).
If overriding them, pass A_IPV4 and B_IPV4 in the same order on both servers.
Use addresses that aren't already in use on either network.
Run without arguments to open the menu, or use install ROLE for a guided setup.
Use install to start the tunnel now and at boot on a systemd server.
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

status() {
    ip -d link show dev "$interface"
    ip -4 address show dev "$interface"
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
    case $role in
        a|A) inner_local=$a_ipv4; inner_peer=$b_ipv4 ;;
        b|B) inner_local=$b_ipv4; inner_peer=$a_ipv4 ;;
        *) die 'Use role a or b.' ;;
    esac

    family=-4
    mode=gre
    if [[ $local_endpoint == *:* && $peer_endpoint == *:* ]]; then
        [[ $local_endpoint =~ ^[[:xdigit:]:.]+$ && $peer_endpoint =~ ^[[:xdigit:]:.]+$ ]] || die 'Enter IPv6 endpoint addresses without a prefix or scope ID.'
        family=-6
        mode=ip6gre
    else
        ipv4 "$local_endpoint" && ipv4 "$peer_endpoint" || die 'Use two IPv4 endpoints or two IPv6 endpoints.'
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
        esac

        ip "$family" tunnel add "$interface" mode "$mode" local "$local_endpoint" remote "$peer_endpoint" || die 'Could not create GRE. Check for an existing tunnel using these endpoints and GRE support on this server.'
        if ! ip -4 address add "$inner_local" peer "$inner_peer/32" dev "$interface" ||
           ! ip link set dev "$interface" up ||
           ! ip link set dev "$interface" alias "$signature"; then
            ip link delete dev "$interface"
            die 'Could not configure the new GRE interface.'
        fi
    fi

    printf 'Tunnel %s ready. Test after both servers are configured with:\n  ping -4 -I %s %s\n' "$interface" "$interface" "$inner_peer"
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
)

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
        local role=${1-} local_endpoint peer_endpoint a_ipv4 b_ipv4
        if [[ -z $role ]]; then
            read -r -p 'This server (a or b): ' role
        fi
        read -r -p 'This server endpoint IP: ' local_endpoint
        read -r -p 'Peer server endpoint IP: ' peer_endpoint
        read -r -p 'Inner IPv4 for server A [10.200.0.1]: ' a_ipv4
        read -r -p 'Inner IPv4 for server B [10.200.0.2]: ' b_ipv4
        set -- "$role" "$local_endpoint" "$peer_endpoint" "${a_ipv4:-10.200.0.1}" "${b_ipv4:-10.200.0.2}"
    fi
    "$action" "$@"
}

menu() {
    [[ -t 0 ]] || die 'Open the menu in a terminal or use explicit arguments. See --help.'
    local choice
    local -a args
    while true; do
        cat <<'EOF'

GRE tunnel
  1) Set up server A and enable at boot
  2) Set up server B and enable at boot
  3) Show tunnel status
  4) Stop tunnel until reboot
  5) Uninstall tunnel and boot service
  0) Exit
EOF
        read -r -p 'Select an option: ' choice || return 0
        case $choice in
            1) args=(install a) ;;
            2) args=(install b) ;;
            3) args=(status) ;;
            4) args=(down) ;;
            5) args=(uninstall) ;;
            0) return ;;
            *) printf 'Choose an option from 0 to 5.\n'; continue ;;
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
    down) down ;;
    uninstall) uninstall_service ;;
    _remove-interface) remove_interface ;;
    *) die 'Unknown command. See --help.' ;;
esac
