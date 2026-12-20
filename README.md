# IPv4 GRE tunnel

Connect one Kharej Linux server to multiple Iran servers with point-to-point GRE. Each numbered tunnel has its own IPv4 pair, interface, and systemd service. The server endpoints can both be IPv4 or both be IPv6.

## Run from GitHub

Run this command on each server.

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh
```

If you already have the file on the server, run `sudo bash gre-tunnel.sh`.

To refresh the services for existing tunnels, choose **10 Settings → 5 Upgrade saved**. The upgrade uses your saved tunnel numbers and addresses.

## Add an Iran server

1. Select **1** on Kharej and choose an unused tunnel number. On that Iran server, select **2** and enter the **same tunnel number**. Repeat with a new number for each additional Iran server.
2. Enter the other server's endpoint IP. Press Enter to accept the detected local IP or enter a different IP assigned to this server. Kharej can reuse its local endpoint for all of its Iran peers.
3. Accept the default inner IPv4 pair. For custom inner addresses, enter the same pair in Kharej-then-Iran order on both ends. Use unique inner addresses across all tunnels.

| Tunnel number | Kharej IPv4 | Iran IPv4 |
| --- | --- | --- |
| 1 | `10.200.0.1` | `10.200.0.2` |
| 2 | `10.200.0.5` | `10.200.0.6` |
| 3 | `10.200.0.9` | `10.200.0.10` |

Setup starts each tunnel immediately, enables its service at boot, and pings the peer. Starting a tunnel enables server-wide IPv4 and IPv6 forwarding where supported. The original single tunnel appears as `legacy`.

## GRE Client

Use **3 Select tunnel** to change the active row marked `>`. The connection actions below apply to that row.

| Menu | What it shows or changes |
| --- | --- |
| **4 Ping** | Three pings to the tunnel peer, with packet loss and latency. |
| **5 Connect / 6 Disconnect** | Start the saved tunnel or stop it until the next boot. |
| **7 Details** | View the selected tunnel's endpoints and private IP addresses. |
| **8 Traffic** | View live RX/TX rates and interface totals. |
| **9 Remove** | Remove the selected tunnel and its services on this server. |
| **10 Settings** | Restart, view logs, enable forwarding, or upgrade saved tunnels. |

## Command line

Use `bash gre-tunnel.sh --help` for command-line options. For example, these commands run against tunnel 2.

```bash
sudo bash gre-tunnel.sh --peer 2 test
sudo bash gre-tunnel.sh --peer 2 speed-test send
sudo bash gre-tunnel.sh --peer 2 mtu-test
```

The speed test runs from Kharej against Iran's tunnel-bound listener. Setup and upgrade install `iperf3` on Iran through APT or DNF, and Kharej installs it on its first test. Automatic MTU uses the route and GRE overhead. The CLI MTU test checks the running tunnel up to its configured MTU.
