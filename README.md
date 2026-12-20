# IPv4 GRE tunnel

Connect one Kharej Linux server to multiple Iran servers with point-to-point GRE. Each numbered tunnel has its own IPv4 pair, interface, and systemd service. The server endpoints can both be IPv4 or both be IPv6.

## Run from GitHub

Run this command on each server.

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh
```

If you already have the file on the server, run `sudo bash gre-tunnel.sh`.

For existing tunnels, download the update once on Kharej and each Iran server, then select **11 → Upgrade & start saved tunnels** on each server. The upgrade uses your saved tunnel numbers, addresses, and MTU settings.

## Add an Iran server

1. Select **1** on Kharej and choose an unused tunnel number. On that Iran server, select **2** and enter the **same tunnel number**. Repeat with a new number for each additional Iran server.
2. Enter the other server's endpoint IP. Press Enter to accept the detected local IP or enter a different IP assigned to this server. Kharej can reuse its local endpoint for all of its Iran peers.
3. Accept the default inner IPv4 pair and automatic MTU. For custom inner addresses, enter the same pair in Kharej-then-Iran order on both ends. Use unique inner addresses across all tunnels.

| Tunnel number | Kharej IPv4 | Iran IPv4 |
| --- | --- | --- |
| 1 | `10.200.0.1` | `10.200.0.2` |
| 2 | `10.200.0.5` | `10.200.0.6` |
| 3 | `10.200.0.9` | `10.200.0.10` |

Setup starts each tunnel immediately, enables its own service at boot, and pings the peer three times. Starting a tunnel also enables server-wide IPv4 and IPv6 forwarding where the kernel supports them and saves the settings for boot. Select **4** to retest a tunnel or **9** to remove it and its services on this server. The original single tunnel, if present, appears as `legacy`.

## Dashboard tools

| Menu | What it shows or changes |
| --- | --- |
| **4 Ping** | Three pings to the tunnel peer, with packet loss and latency. |
| **5 Tunnel controls** | Start, stop, restart, or view service logs. |
| **6 Speed test** | Send or receive a 10-second TCP test from Kharej. |
| **7 MTU test** | Largest IPv4 packet confirmed without fragmentation, up to the current tunnel MTU. |
| **8 Bandwidth** | Three live RX/TX samples in Mbps and interface totals. |
| **10 IP forwarding** | Enable IPv4 or IPv6 forwarding for the whole server and keep it enabled after reboot. |
| **11 Upgrade & start** | Update the services for all saved tunnels on this server and start them. |

Iran installs `iperf3` during setup or upgrade and starts a listener on the tunnel's private IPv4 (TCP `5202`). The listener follows that tunnel at boot, restart, and stop. From Kharej, choose **6 → Send** or **Receive** and select the tunnel number. Kharej installs `iperf3` on its first test if needed. Automatic package installation uses APT or DNF.

Automatic MTU uses the outgoing route and GRE overhead. If the peer answers ICMP, probes can lower that estimate. The separate MTU test checks the running tunnel and reports the largest size it confirmed. Enter a size in bytes during setup to override automatic MTU.

Use `bash gre-tunnel.sh --help` for non-interactive commands. For example, `sudo bash gre-tunnel.sh --peer 2 test` tests only tunnel 2.
