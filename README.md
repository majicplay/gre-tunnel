# IPv4 GRE tunnel

Set up a point-to-point GRE tunnel between two Linux servers running systemd. The tunnel uses `10.200.0.1` on Kharej (A) and `10.200.0.2` on Iran (B) by default. The server endpoints can both be IPv4 or both be IPv6.

## Run from GitHub

Run this command on each server.

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh
```

If you already have the file on the server, run `sudo bash gre-tunnel.sh`.

## Set up both servers

1. Select **1** on Kharej and **2** on Iran.
2. Enter the other server's endpoint IP. The script shows the local IP that Linux would use to reach it. Press Enter to accept it or type a different IP assigned to this server.
3. Press Enter at both inner IPv4 prompts to keep the defaults. For custom addresses, enter Kharej's IPv4 first and Iran's second on both servers.

Setup starts `gre-tunnel.service`, enables it at boot, and sends three pings over the tunnel. The results show replies, packet loss, and round-trip times when the peer responds. If the other side is still being configured, select **4** to retry after it is up.

The dashboard shows the host's IPv4 and IPv6 addresses, tunnel endpoints, and boot service status. It also lets you view tunnel details and service logs, stop or restart the tunnel, and uninstall the service. Use `bash gre-tunnel.sh --help` for non-interactive commands.
