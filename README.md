# IPv4 GRE tunnel

Set up a point-to-point GRE tunnel between two Linux servers running systemd. The tunnel uses `10.200.0.1` on server A and `10.200.0.2` on server B by default. The server endpoints can both be IPv4 or both be IPv6.

## Run from GitHub

Run this command on each server.

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh
```

If you already have the file on the server, run `sudo bash gre-tunnel.sh`.

## Set up both servers

1. Select **1** on server A and **2** on server B.
2. On each server, enter its own endpoint IP first and the other server's endpoint IP second.
3. Press Enter at both inner IPv4 prompts to keep the defaults. If you customize them, enter A's and B's inner IPv4 addresses in the same order on both servers.

Setup starts `gre-tunnel.service` immediately and enables it at boot. After setup on both sides, test from server A with `ping -4 -I gre-tunnel 10.200.0.2`.

The menu also shows the tunnel status, stops the tunnel until reboot, or removes the boot service and tunnel. Use `bash gre-tunnel.sh --help` for non-interactive commands.
