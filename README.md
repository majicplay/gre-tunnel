# IPv4 GRE tunnel

Connect one Kharej Linux server to multiple Iran servers with point-to-point GRE. Each numbered tunnel has its own IPv4 pair, interface, and systemd service. The server endpoints can both be IPv4 or both be IPv6.

## Run from GitHub

Run this command on each server.

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh
```

If you already have the file on the server, run `sudo bash gre-tunnel.sh`.

## Add an Iran server

1. Select **1** on Kharej and choose an unused tunnel number. On that Iran server, select **2** and enter the **same tunnel number**. Repeat with a new number for each additional Iran server.
2. Enter the other server's endpoint IP. Press Enter to accept the detected local IP or enter a different IP assigned to this server. Kharej can reuse its local endpoint for all of its Iran peers.
3. Accept the default inner IPv4 pair and automatic MTU. For custom inner addresses, enter the same pair in Kharej-then-Iran order on both ends. Use unique inner addresses across all tunnels.

| Tunnel number | Kharej IPv4 | Iran IPv4 |
| --- | --- | --- |
| 1 | `10.200.0.1` | `10.200.0.2` |
| 2 | `10.200.0.5` | `10.200.0.6` |
| 3 | `10.200.0.9` | `10.200.0.10` |

Setup starts each tunnel immediately, enables its own service at boot, and pings the peer three times. Select **4** and enter a tunnel number to retest it. Use **9** to remove that tunnel and its boot service. Run removal on both ends if you want it gone from both servers. The original single tunnel, if present, appears as `legacy`. Use a different pair from `legacy` when adding a numbered tunnel.

## Automatic MTU

Each tunnel starts with the outgoing route's MTU and allows for GRE overhead. When the public peer answers ICMP, bounded probes can lower that estimate for a smaller path. The dashboard shows the applied MTU, and automatic sizing runs again when the tunnel starts. To override it, enter a size in bytes during setup. The tunnel ping test reports reachability, loss, and round-trip time.

Use `bash gre-tunnel.sh --help` for non-interactive commands. For example, `sudo bash gre-tunnel.sh --peer 2 test` tests only tunnel 2.
