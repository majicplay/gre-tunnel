# IPv4 GRE tunnel

[راهنمای فارسی](README.Farsi.md)

Connect one Kharej Linux server to multiple Iran servers with point-to-point GRE or VXLAN. Each numbered tunnel has its own IPv4 pair, interface, and systemd service. The server endpoints can both be IPv4 or both be IPv6.

## Run from GitHub

Run this command on each server.

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh
```

If you already have the file on the server, run `sudo bash gre-tunnel.sh`.

Choose **6 Update script** to download and check the latest dashboard script from GitHub. It replaces the local file and saves the previous version as `gre-tunnel.sh.previous` before reopening the dashboard. Run this on each server where you keep a copy.

To refresh the services for existing tunnels, run `sudo bash gre-tunnel.sh upgrade`. The upgrade uses your saved tunnel numbers and addresses.

## Add an Iran server

1. Select **1** on Kharej and choose an unused tunnel number. On that Iran server, select **2** and enter the **same tunnel number**. Repeat with a new number for each additional Iran server.
2. Choose GRE or VXLAN. For VXLAN, enter the same VNI and UDP port on both sides.
3. Enter the other server's endpoint IP. Press Enter to accept the detected local IP or enter a different IP assigned to this server. Kharej can reuse its local endpoint for all of its Iran peers.
4. Accept the default inner IPv4 pair. For custom inner addresses, enter the same pair in Kharej-then-Iran order on both ends. Use unique inner addresses across all tunnels.

| Tunnel number | Kharej IPv4 | Iran IPv4 |
| --- | --- | --- |
| 1 | `10.200.0.1` | `10.200.0.2` |
| 2 | `10.200.0.5` | `10.200.0.6` |
| 3 | `10.200.0.9` | `10.200.0.10` |

Setup starts each tunnel immediately, enables its service at boot, and pings the peer. Starting a tunnel enables server-wide IPv4 and IPv6 forwarding where supported. The original single tunnel appears as `legacy`.

## VXLAN

VXLAN follows [Azumi's point-to-point setup](https://github.com/Azumi67/6TO4-GRE-IPIP-SIT): a unicast Linux VXLAN interface with local and remote endpoint IPs. The first numbered tunnel defaults to VNI `88`, later numbers have distinct defaults, and the default UDP port is `4789`. Use matching settings on both ends.

Allow the selected UDP port from the peer address in both firewalls. VXLAN carries Ethernet frames over UDP without encryption. The script assigns private IPv4 addresses directly to the tunnel and adjusts automatic MTU for VXLAN overhead. [Linux VXLAN documentation](https://www.kernel.org/doc/html/latest/networking/vxlan.html)

For command-line setup, append `vxlan VNI UDP_PORT` after the MTU:

```bash
sudo bash gre-tunnel.sh --peer 2 install a 192.0.2.10 198.51.100.20 10.200.0.5 10.200.0.6 auto vxlan 89 4789
```

On Iran, use role `b`, reverse the endpoints, and keep the private IPv4 pair, VNI, and port in the same order.

## GRE dashboard

Choose an action, then enter the tunnel number when prompted.

| Menu | What it shows or changes |
| --- | --- |
| **3 Tunnel controls** | Start, stop, restart, or view service logs. Choose **4 Details** for tunnel addresses or **6 Ping peer** for packet loss and latency. |
| **4 Port forwarding** | View, add, edit, pause, resume, or remove TCP and UDP forwarding rules. |
| **5 Remove tunnel** | Remove the tunnel and its services on this server. |
| **6 Update script** | Download and replace the saved dashboard script. |
| **7 Optimize server** | Auto-repair stuck APT, run APT server update, enable TCP BBR (`fq` + `bbr`), enable IPv4/IPv6 forwarding, set `ulimit -n 100000`, enable faster TCP/conntrack cleanup, tune 16 MiB TCP socket/NIC buffers, set auto MTU, and prompt for a safe reboot. |
| **M → 1 Bandwidth** | View live RX/TX rates and interface totals. |
| **M → 2 IP forwarding** | Enable IPv4 or IPv6 forwarding for the server. |
| **M → 3 DNS settings** | Choose a DNS preset, test a lookup, or remove the script's DNS override. |
| **M → 4 IPv6 on/off** | Enable or disable server-wide IPv6 persistently (with safety checks for IPv6 SSH and IPv6 tunnels). |
| **M → 5 Disk & log cleaner** | Vacuum systemd journal logs, clean APT cache, and remove old rotated logs. |
| **M → 6 Benchmark (Bench.sh)** | Test server disk and network performance. |
| **M → 7 Cloudflare WARP (warp-yg)** | Open the upstream WARP setup tool. |
| **M → 8 LightKnightBBR** | Install or open LightKnightBBR. |
| **M → 9 Media IP Check** | Check regional media availability in English. |

**Link up** indicates that the local tunnel interface is up. Use **3 Tunnel controls → 6 Ping peer** to check whether the other server responds. When there is one tunnel, press Enter at the tunnel prompt to select it. Set `NO_COLOR=1` for a plain-text dashboard.

| Tunnel control | What it does |
| --- | --- |
| **7 Ping history** | Show the last 10 samples, loss over up to 30 samples, and the last reply in this dashboard session. Unavailable probes are excluded from loss. |
| **8 Jitter & burst test** | Send a 5-second burst of 25 pings (`0.2s` interval) to measure packet loss, min/avg/max latency, and jitter (`mdev`). |
| **9 Bidirectional speed test** | Run an 8-stream (customizable 1–32) Download + Upload `iperf3` test through the tunnel (auto-installs `iperf3` if missing; speed listeners run automatically on both Kharej and Iran). |
| **10 Edit tunnel** | Edit the saved endpoints, tunnel IPs, MTU, or tunnel type and VXLAN settings. The active boot service restarts and rolls back if the new settings fail validation. |
| **11 Switch mode (GRE/VXLAN/IPIP/SIT/ERSPAN)** | Switch a tunnel between GRE, VXLAN, IPIP, SIT (6to4 proto 41 + nested `ipip6` for full IPv4/iperf3/port-forwarding support), and ERSPAN/IP6ERSPAN using Up/Down arrow keys while keeping IPs, IPsec, and port forwarding intact. |
| **12 Rename tunnel** | Save a local dashboard name up to 24 characters. Enter `/` to clear the name. |
| **13 Traffic limit** | Cap daily, monthly, or manual tunnel traffic in GiB (RX, TX, or both). |
| **14 Peer setup preview** | Print the install command for the other server using the saved role, endpoints, tunnel IPs, MTU, and any VXLAN settings. |

Use an SSH or console connection independent of the tunnel when editing it. Coordinate changes to matching settings on both servers so the peer can reply after the restart.

While the main menu is idle, the tunnel cards refresh about every 10 seconds and show the latest ping and a quality badge (`[Good]`, `[Fair]`, or `[Unstable]`) based on latency and packet loss to the peer's private tunnel IPv4. The header shows when the dashboard last refreshed. Basic terminals append a plain-text view rather than clearing the screen. **Ports** lists unique incoming port numbers from enabled rules. Open **4 Port forwarding** to see the protocols, addresses, and loaded rule status.

**Today** and **Month** show received (RX) and transmitted (TX) traffic since local midnight and the start of the calendar month. Open the dashboard with `sudo` to start collection. A systemd timer samples the tunnel counters about every 10 seconds, even with the dashboard closed. Totals survive reboots and start at the first sample. Traffic between samples is counted in the period when it is next sampled, and traffic just before an interface reset may be missed.

### Per-tunnel traffic limits

Open **3 Tunnel controls → 13 Traffic limit** for a tunnel installed as a boot service. **Set / edit limit** lets you cap daily, monthly, or manually reset usage in GiB and count RX, TX, or both. Changing the size or direction of an existing limit preserves its usage. A new manual limit starts counting when you set it.

At the next sample at or above the limit, the script stops the selected tunnel. Traffic can exceed the cap between samples. The tunnel cannot start while the current quota is exhausted, including at boot. Use **Reset limit usage**, raise or remove the limit, or wait for the next daily or monthly period. Use **Start tunnel** afterward. **Reset displayed totals** clears Today, Month, or both dashboard counters without adjusting the limit. Configure a limit from an SSH or console connection that does not use the selected tunnel.

The dashboard asks [IPinfo](https://ipinfo.io/) for the ISP, city, region, and country of the server's public outgoing IP once per launch. The location is an estimate. Unavailable fields are hidden, and the lookup times out after four seconds.

### Server DNS

Open **M → 3 DNS settings** on each server you want to configure. The menu runs a quick side-by-side ping speed test across Quad9, Cloudflare, and Google DNS and recommends the fastest resolver before you pick (also available via `bash gre-tunnel.sh dns-test`). Choose [Quad9](https://quad9.net/service/service-addresses-and-features/) for malware blocking, [Cloudflare](https://developers.cloudflare.com/1.1.1.1/ip-addresses/) for standard DNS without filtering, or [Google Public DNS](https://developers.google.com/speed/public-dns/docs/using). Which resolver responds fastest depends on the server's network.

The presets require Ubuntu's `systemd-resolved` stub resolver. The script saves a system-wide drop-in, reloads the resolver with a service restart, and tests a lookup of `example.com`. If the check fails, it restores the previous settings. **Restore previous DNS setup** removes the script's drop-in so the server uses its other resolver settings again. Domain-specific DNS routes can still take precedence. [Ubuntu resolver documentation](https://manpages.ubuntu.com/manpages/noble/man8/systemd-resolved.service.8.html)

## Port forwarding

After setup or a dashboard start succeeds at pinging the peer, the script offers to forward TCP, UDP, or both. Open **4 Port forwarding** and select a tunnel to see its numbered rules. **Active** means the tunnel is up and both NAT rules are loaded in the kernel. Choose **Edit by number** to change a rule, **Remove by number** to delete it, or **Refresh** to check its current status. TCP and UDP are listed separately so you can manage them independently.

Choose **5 Pause / resume by number** to change one rule. Paused rules keep their addresses and ports, stay paused after a reboot, and still reserve their listen address, port, and protocol within the script. Pausing stops new flows from matching that rule. Existing flows may continue until their NAT entries expire. [nftables NAT behavior](https://wiki.nftables.org/wiki-nftables/index.php/Performing_Network_Address_Translation_%28NAT%29)

Choose **6 Undo last rule change** to preview and reverse the selected tunnel's most recent successful add, edit, removal, pause, or resume. One action can affect several rules. The script keeps one undo per tunnel, including after reboot, and checks for port conflicts before restoring it. An undo can restore the last removed rule even if the current rules list is empty.

Run the port forwarding setup on the server that receives incoming traffic. Choose one of its assigned IPv4 addresses and enter one port or a comma-separated list such as `80,443,8443`. The script forwards to the peer's private tunnel IPv4. A list keeps the same port numbers on the peer. For one port, you can also enter a different destination port.

Port forwarding requires `nftables` on the receiving server. The tunnel saves the rules and loads them when it starts. Allow the incoming IPv4 traffic in your provider firewall and allow forwarding to the tunnel in your host firewall. The peer sees connections from the receiving server's private tunnel IPv4 so replies return over the tunnel. Test the forwarded port from another machine.

```bash
# Send TCP and UDP on port 8443 to port 443 on the other end of tunnel 2.
sudo bash gre-tunnel.sh --peer 2 port-add both 192.0.2.10 8443 443
sudo bash gre-tunnel.sh --peer 2 port-add udp 192.0.2.10 51820,51821
sudo bash gre-tunnel.sh --peer 2 ports
sudo bash gre-tunnel.sh --peer 2 port-remove both 192.0.2.10 8443
```

## One-command server optimization

Optimize a server in one command (APT update/upgrade/autoremove, enable kernel TCP BBR with `fq`, enable IPv4/IPv6 forwarding, set `ulimit -n 100000`, enable faster TCP/conntrack connection cleanup, and apply automatic MTU to managed tunnels):

```bash
sudo bash gre-tunnel.sh optimize-server
```

You can also run it directly from GitHub on a fresh server:

```bash
curl -fsSLo gre-tunnel.sh 'https://raw.githubusercontent.com/majicplay/gre-tunnel/main/gre-tunnel.sh' && sudo bash gre-tunnel.sh optimize-server
```

Each step is also available individually (`sudo bash gre-tunnel.sh update-server`, `sudo bash gre-tunnel.sh bbr`, `sudo bash gre-tunnel.sh forwarding 4`, `sudo bash gre-tunnel.sh file-limit`, `sudo bash gre-tunnel.sh tcp-cleanup`, `sudo bash gre-tunnel.sh auto-mtu`), plus `sudo bash gre-tunnel.sh swap [auto|SIZE_MB|remove]` and `sudo bash gre-tunnel.sh clean-disk`, or from the dashboard via **7 Optimize server**. BBR settings are saved to `/etc/sysctl.d/99-z-gre-tunnel-bbr.conf` and survive reboots. For existing tunnels, `auto-mtu` updates any manual saved MTU to `auto` and recalculates/applies the optimal MTU live without recreating running interfaces.

## Command line

Use `bash gre-tunnel.sh --help` for command-line options. For example, these commands run against tunnel 2.

```bash
sudo bash gre-tunnel.sh --peer 2 test
sudo bash gre-tunnel.sh --peer 2 speed-test send
sudo bash gre-tunnel.sh --peer 2 mtu-test
```

Optional speed testing requires `iperf3` to be installed separately on both servers. When it is available on Iran, setup or upgrade configures the tunnel-bound listener. Automatic MTU uses the route and GRE overhead. The CLI MTU test checks the running tunnel up to its configured MTU.

## Tune GRE latency under load

Copy `network-optimize.sh` to both Linux servers. It uses CAKE to share tunnel bandwidth among flows and reduce queueing delay when large transfers compete with games or Instagram. A cap applies to all traffic leaving the selected GRE interface on that server. The script uses `iproute2` for `ip` and `tc` and requires CAKE support in the kernel (`sch_cake`). Omit `--peer 1` to use the legacy tunnel.

### Automatically measure and cap both directions

1. On **both servers**, install this script in the same root-owned location. Kharej also needs `iperf3`, `python3`, and the OpenSSH client. Leave the tunnel's existing Iran `iperf3` listener running.

   ```bash
   sudo install -o root -g root -m 0755 network-optimize.sh /usr/local/sbin/network-optimize
   ```

2. From Kharej, establish key-based SSH to the Iran server's **private GRE address** using your existing admin account, for example `ssh admin@10.200.0.2`. Verify the host key and record it in the same Kharej account that will run the optimizer. The Iran account needs non-interactive sudo permission to run the installed helper. If you already administer Iran directly as `root` over SSH, pass `root` as the account. An SSH port configured for the private IP in your SSH config is used automatically.
3. Run this from **Kharej**, replacing `admin` with that Iran SSH username.

   ```bash
   /usr/local/sbin/network-optimize --peer 1 auto admin
   ```

The command runs three 10-second TCP speed tests in each direction over the selected tunnel. Each cap is 90% of the slowest receiver result for that direction. Kharej gets the Kharej → Iran cap and Iran gets the Iran → Kharej cap. Run during a quiet period because the tests use the available tunnel bandwidth.

Automatic tuning starts with unshaped queues on both servers so a second benchmark can't measure an earlier cap and reduce it again. To take fresh measurements, run `sudo /usr/local/sbin/network-optimize --peer 1 rollback` on both servers first. If a benchmark fails, the script stops before changing either queue. If the Iran cap is confirmed and the Kharej apply fails, it attempts to roll back Iran.

### Measure and set caps manually

1. From Kharej, measure ping at idle, then repeat it while one of the TCP speed tests runs in a second terminal. `send` measures Kharej → Iran, and `receive` measures Iran → Kharej. Use the receiver throughput from several runs to estimate the stable capacity in each direction.

   ```bash
   bash network-optimize.sh --peer 1 test
   sudo bash gre-tunnel.sh --peer 1 speed-test send
   sudo bash gre-tunnel.sh --peer 1 speed-test receive
   ```

2. On the server that **sends** in the direction you measured, start at about 90% of the stable throughput. For example, use `45` if tests consistently deliver 50 Mbps. Apply a separate cap on each server if both directions need tuning. The supported starting queue is `noqueue`.

   ```bash
   sudo bash network-optimize.sh --peer 1 apply 45
   bash network-optimize.sh --peer 1 status
   ```

3. Repeat the loaded ping and check the actual app or game from the affected client. From Kharej, use the existing Iran speed listener to check UDP jitter and loss. The example sends 500 kbps of UDP test traffic for 10 seconds in each direction.

   ```bash
   bash network-optimize.sh --peer 1 udp send 500
   bash network-optimize.sh --peer 1 udp receive 500
   ```

4. Run `apply` again to adjust the cap, or use `rollback` on each server where you applied it. The cap also disappears when the tunnel interface is recreated or the server reboots.

   ```bash
   sudo bash network-optimize.sh --peer 1 rollback
   ```

CAKE helps when the cap moves the bottleneck queue onto the tunnel interface. Compare loaded latency and packet loss before and after tuning. Idle RTT still depends on the route, and congestion on a shared uplink or elsewhere along the path can still affect the connection. [Linux CAKE manual](https://man7.org/linux/man-pages/man8/tc-cake.8.html)

## LightKnightBBR

Open **M → 8 LightKnightBBR** to install or launch the upstream tool. The dashboard verifies the installer against a pinned checksum. The installer downloads the current upstream release. Configure congestion control inside the LightKnightBBR menu. [LightKnightBBR](https://github.com/kalilovers/LightKnightBBR)

## Benchmark, WARP, and Media IP Check

**M → 6** runs Bench.sh without root privileges in a temporary directory under `/var/tmp`. This tests the filesystem hosting that directory and uses network bandwidth. **M → 7** opens the third-party warp-yg Cloudflare WARP tool as root. Its setup can change routes and interrupt SSH. **M → 9** runs RegionRestrictionCheck in English (`-E en`) without root privileges. These tools launch when selected. The dashboard verifies the downloaded entry script, and the upstream tools may download additional files while running. [Bench.sh](https://bench.sh/) · [warp-yg](https://github.com/yonggekkk/warp-yg) · [RegionRestrictionCheck](https://github.com/lmc999/RegionRestrictionCheck)

## New Features & Full Protocol Suite

### 12 Kernel / Azumi Tunnel Protocols (Optional strongSwan IPsec & Inner IPv6)
* **GRE** — Standard IPv4/IPv6 GRE (24B overhead)
* **XGRE** — Keyed GRE (`ttl 255`, `tos inherit`, `nopmtudisc`, `ignore-df` on Iran)
* **FOU-GRE** — GRE-over-UDP (kernel FOU, default UDP `5555`)
* **GUE-IPIP** — IPIP-over-UDP (kernel GUE, default UDP `5556`)
* **VXLAN** — L2-over-UDP (custom VNI + UDP port `4789`)
* **GENEVE** — L2-over-UDP (custom VNI + UDP port `6081`)
* **GRETAP / IP6GRETAP** — Keyed L2 Ethernet-over-GRE
* **L2TPv3** — Ethernet-over-UDP (`l2tp_eth`, default UDP `5000`)
* **IPIP / IP6IP6** — Lightweight 20B IP-in-IP (`ttl 255`)
* **SIT (6to4)** — Proto 41 underlay + nested `ipip6` for inner IPv4
* **ISATAP** — Proto 41 ISATAP underlay + nested `ipip6` for inner IPv4
* **ERSPAN / IP6ERSPAN** — L2-over-GRE ERSPAN v1

### Gaming vs. Normal Profile (`gaming` / `normal`)
Guided setup asks whether to create a **Gaming** or **Normal** tunnel:
* **Gaming:** Applies `fq_codel` anti-bufferbloat qdisc on the tunnel interface and caps `auto` MTU with a safe low-jitter margin (`<= 1420` or `-20B`) to prevent packet fragmentation.
* **Normal:** Standard `auto` MTU for maximum bulk throughput.

### Port Ranges in `port-add` / `port-remove`
Forward single ports, comma-separated lists, or ranges (e.g., `443,8443,20000-20100`) in a single `nftables` rule with automatic UFW range rules (`20000:20100`).

### Dead-Tunnel Watchdog, 6-Hour Tehran Telegram Checkup & `/status` Bot
Automatically activated after `update-script` or tunnel installation (`sudo bash gre-tunnel.sh setup-monitoring`):
* **Watchdog (`gre-tunnel-watchdog.timer`, every 60s):** Pings every active tunnel; after 3 consecutive failures, restarts the tunnel (and IPsec SA) and sends a Telegram alert (plus a recovery alert when back online).
* **6-Hour Tehran Checkup (`gre-tunnel-report.timer`):** Runs at `00:00, 06:00, 12:00, 18:00 Asia/Tehran` (`20:30, 02:30, 08:30, 14:30 UTC`) and sends Ping, Jitter, Packet Loss, Download, and Upload for every tunnel.
* **Telegram Bot (`gre-tunnel-tgbot.service`):** Supports multi-server polling with a static bot token. Send `/status` (all servers), `/status <host|ip>`, `/checkup`, or `/doctor` in Telegram. The token is not in this script. The panel writes it to `/etc/gre-tunnel/telegram.conf` (`bot_token=...` and `chat_id=...`), or you can create that file yourself, readable only by root.

### One-Command Diagnostics (`doctor`)
```bash
sudo bash gre-tunnel.sh doctor
```
Checks kernel modules, IP forwarding, `rp_filter`, BBR/qdisc, `nf_conntrack`, UFW/nftables/TCPMSS rules, monitoring timers, and live underlay vs. inner tunnel ping for every tunnel.
