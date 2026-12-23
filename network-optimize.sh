#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

interface=gre-tunnel
handle=dca1:
installed_script=/usr/local/sbin/network-optimize
peer_args=()

usage() {
    cat <<'EOF'
Usage: bash network-optimize.sh [--peer NUMBER] COMMAND

  status                     Show link and queue statistics.
  test                       Measure tunnel RTT, variation and packet loss.
  udp {send|receive} KBPS    Measure UDP jitter and loss from Kharej for 10 seconds.
  auto IRAN_SSH_USER         From Kharej, measure and set both egress caps over SSH.
  apply MBPS                 Set a CAKE egress cap in Mbps on this server (sudo).
  rollback                   Remove this script's CAKE queue (sudo).

Both rates take positive whole numbers. Without --peer, use the legacy tunnel.
The cap is temporary and disappears when the tunnel interface is recreated.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

need() {
    command -v "$1" >/dev/null || die "Install $1 on the Linux server."
}

read_tunnel() {
    local owner ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
    ip link show dev "$interface" >/dev/null 2>&1 || die "Start $interface with gre-tunnel.sh first."
    IFS=' ' read -r owner mode _ _ local_ip peer_ip \
        2>/dev/null < "/sys/class/net/$interface/ifalias" || die "Cannot read the alias for $interface."
    [[ $owner == gre-tunnel.sh && $peer_ip =~ $ipv4 && $local_ip =~ $ipv4 ]] || die "$interface has no managed IPv4 tunnel pair."
}

tune_queue() {
    local action=$1 rate=${2-} queue queue_action overhead
    local default_root='^qdisc noqueue 0: root([[:space:]]|$)'
    local managed_root="^qdisc cake $handle root([[:space:]]|$)"

    queue=$(tc qdisc show dev "$interface" root) || die "Cannot read the root queue on $interface."
    if [[ $action == check-unshaped || $action == apply-fresh ]]; then
        [[ $queue =~ $default_root ]] || die "$interface must have a noqueue root before automatic tuning. Check status and roll back an existing optimizer cap first."
        [[ $action != check-unshaped ]] || return 0
    fi
    if [[ $action == rollback && $queue =~ $default_root ]]; then
        printf 'Default queue is already active on %s.\n' "$interface"
        return
    fi
    if [[ $queue =~ $managed_root ]]; then
        if [[ $action == rollback ]]; then
            tc qdisc del dev "$interface" root handle "$handle" cake || die "Could not remove CAKE from $interface."
            printf 'Removed CAKE from %s.\n' "$interface"
            return
        fi
        queue_action=change
    elif [[ $queue =~ $default_root ]]; then
        queue_action=add
    else
        printf '%s\n' "$queue" >&2
        die "Unexpected root queue on $interface."
    fi

    case $mode in
        gre) overhead=24 ;;
        ip6gre) overhead=52 ;;
        *) die "Unsupported tunnel mode '$mode'." ;;
    esac
    tc qdisc "$queue_action" dev "$interface" root handle "$handle" cake \
        bandwidth "$rate" besteffort flows raw overhead "$overhead" ||
        die 'Could not configure CAKE. Check the kernel sch_cake module, iproute2 support and network administration permissions.'
    printf 'CAKE egress cap on %s is %s.\n' "$interface" "$rate"
}

check_tunnel_route() {
    local route
    route=$(ip -o -4 route get "$peer_ip" from "$local_ip") || die 'The tunnel peer has no route.'
    [[ " $route " == *" dev $interface "* ]] || die 'The route to the test peer uses another interface.'
}

iperf_test() {
    local direction=$1
    shift
    local -a reverse=()
    [[ $direction == send ]] || reverse=(-R)
    check_tunnel_route
    timeout -k 2 25 iperf3 -c "$peer_ip" -B "$local_ip" -p 5202 --connect-timeout 2500 \
        -t 10 "${reverse[@]}" "$@"
}

receiver_bps() {
    python3 -c '
import json
import math
import sys

try:
    report = json.load(sys.stdin)
    if "error" in report:
        raise ValueError(report["error"])
    bps = report["end"]["sum_received"]["bits_per_second"]
    if type(bps) not in (int, float) or not math.isfinite(bps) or not 1 <= bps < 10**12:
        raise ValueError("invalid receiver throughput")
    print(int(bps))
except (KeyError, TypeError, ValueError, OverflowError) as exc:
    sys.exit(f"Could not read iperf3 TCP receiver throughput: {exc}")
'
}

measure_cap() {
    local direction=$1 label=$2 sample bps slowest=0
    for sample in 1 2 3; do
        printf 'Testing %s (%s/3) ...\n' "$label" "$sample" >&2
        bps=$(iperf_test "$direction" -J | receiver_bps) || die "The $label speed test failed. Check the Iran listener on port 5202."
        printf '  Receiver throughput: %s kbps\n' "$((bps / 1000))" >&2
        if (( slowest == 0 || bps < slowest )); then
            slowest=$bps
        fi
    done
    local cap=$((slowest * 9 / 10000))
    (( cap > 0 )) || die "Measured throughput for $label is too low to set a cap."
    printf '%s\n' "$cap"
}

iran_optimizer() {
    local iran_user=$1
    shift
    local -a iran_admin=()
    [[ $iran_user == root ]] || iran_admin=(sudo -n --)
    timeout -k 2 20 ssh -4 -n -T -S none -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 \
        -o ClearAllForwardings=yes \
        -b "$local_ip" -l "$iran_user" -- "$peer_ip" \
        "${iran_admin[@]}" "$installed_script" "${peer_args[@]}" "$@"
}

auto_tune() {
    local iran_user=$1 kharej_cap iran_cap
    local -a local_admin=()
    need ssh
    need iperf3
    need timeout
    need python3
    [[ -x $installed_script ]] || die "Install the script at $installed_script on both servers."
    if (( EUID != 0 )); then
        need sudo
        local_admin=(sudo --)
    fi
    check_tunnel_route
    "${local_admin[@]}" "$installed_script" "${peer_args[@]}" check-unshaped "$local_ip" "$peer_ip" || die 'Kharej preflight failed.'
    iran_optimizer "$iran_user" check-unshaped "$peer_ip" "$local_ip" || die 'Iran preflight failed. Check SSH access, sudo permissions and the installed script.'

    kharej_cap=$(measure_cap send 'Kharej → Iran') || exit 1
    iran_cap=$(measure_cap receive 'Iran → Kharej') || exit 1
    printf 'Selected egress caps: Kharej %s kbps, Iran %s kbps.\n' "$kharej_cap" "$iran_cap"

    if ! iran_optimizer "$iran_user" apply-fresh "$iran_cap" "$peer_ip" "$local_ip"; then
        die 'Iran did not confirm the cap. Kharej is untouched. Check status on Iran before retrying.'
    fi
    if ! "${local_admin[@]}" "$installed_script" "${peer_args[@]}" apply-fresh "$kharej_cap" "$local_ip" "$peer_ip"; then
        if iran_optimizer "$iran_user" rollback "$peer_ip" "$local_ip"; then
            die 'Kharej apply failed. Rolled back the Iran cap.'
        fi
        die 'Kharej apply failed and Iran rollback was not confirmed. Check status on Iran and roll back if needed.'
    fi
    printf 'Applied egress caps on Kharej and Iran.\n'
}

case ${1-} in
    -h|--help|'') usage; exit 0 ;;
    --peer)
        [[ ${2-} =~ ^[1-9][0-9]{0,4}$ ]] && (( $2 <= 16384 )) || die 'Use a tunnel number from 1 to 16384.'
        interface=gre-iran$2
        peer_args=(--peer "$2")
        shift 2
        ;;
esac

command_name=${1-}
case $command_name in
    -h|--help) usage; exit 0 ;;
    status|test) (( $# == 1 )) || die "Usage: $command_name" ;;
    auto)
        [[ $# == 2 && $2 =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || die 'Usage: auto IRAN_SSH_USER'
        ;;
    rollback|check-unshaped)
        if [[ $command_name == check-unshaped || $# != 1 ]]; then
            (( $# == 3 )) || die 'Both tunnel addresses are required for coordinated tuning.'
            expected_local=$2 expected_peer=$3
        fi
        ;;
    apply-fresh)
        [[ $# == 4 && $2 =~ ^[1-9][0-9]{0,8}$ ]] || die 'Invalid automatic cap or missing tunnel addresses.'
        expected_local=$3 expected_peer=$4
        ;;
    apply)
        [[ $# == 2 && $2 =~ ^[1-9][0-9]{0,6}$ ]] || die 'Usage: apply MBPS (a positive whole number).'
        ;;
    udp)
        [[ $# == 3 && $2 =~ ^(send|receive)$ && $3 =~ ^[1-9][0-9]{0,8}$ ]] || die 'Usage: udp {send|receive} KBPS (a positive whole number).'
        ;;
    *) usage >&2; exit 2 ;;
esac

if [[ $command_name == apply || $command_name == rollback || $command_name == apply-fresh || $command_name == check-unshaped ]]; then
    (( EUID == 0 )) || die 'Run this command with sudo.'
    need flock
    exec {lock_fd}>/run/gre-tunnel.lock
    flock -x "$lock_fd" || die 'Could not lock GRE tunnel changes.'
fi

need ip
read_tunnel
if [[ -v expected_local ]]; then
    [[ $local_ip == "$expected_local" && $peer_ip == "$expected_peer" ]] || die "The addresses on $interface differ from the expected tunnel pair."
fi
case $command_name in
    status)
        need tc
        printf 'Tunnel: %s (%s to %s)\n' "$interface" "$local_ip" "$peer_ip"
        ip -s link show dev "$interface"
        tc -s qdisc show dev "$interface"
        ;;
    test)
        need ping
        ping -4 -n -I "$interface" -c 10 -W 1 -w 12 "$peer_ip"
        ;;
    udp)
        need iperf3
        need timeout
        iperf_test "$2" -u -b "${3}K" -l 1000
        ;;
    auto) auto_tune "$2" ;;
    apply|apply-fresh|rollback|check-unshaped)
        need tc
        case $command_name in
            apply) tune_queue apply "${2}mbit" ;;
            apply-fresh) tune_queue apply-fresh "${2}kbit" ;;
            *) tune_queue "$command_name" ;;
        esac
        ;;
esac
