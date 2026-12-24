#!/usr/bin/env python3
import asyncio
import base64
import glob
import hashlib
import json
import os
import py_compile
import re
import secrets
from collections import deque
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

CONF_PATH = os.environ.get("GRE_AGENT_CONF", "/etc/gre-panel/agent.json")
GRE_SCRIPT = os.environ.get("GRE_SCRIPT_PATH", "/usr/local/lib/gre-panel/gre-tunnel.sh")

MODE_LABELS = {
    "vxlan": "VXLAN",
    "geneve": "GENEVE",
    "gretap": "GRETAP",
    "ip6gretap": "GRETAP",
    "l2tp": "L2TP",
    "xgre": "XGRE",
    "ip6xgre": "XGRE",
    "fou-gre": "FOU-GRE",
    "gue-ipip": "GUE-IPIP",
    "ipip": "IPIP",
    "ip6tnl": "IPIP",
    "sit": "SIT",
    "isatap": "ISATAP",
    "erspan": "ERSPAN",
    "ip6erspan": "ERSPAN",
}

_prev_tunnel_net: Dict[str, Tuple[int, int, float]] = {}
_ping_history: Dict[str, deque] = {}
_ping_latest: Dict[str, Dict[str, Any]] = {}
_RTT_RE = re.compile(r"=\s*[0-9.]+/([0-9.]+)/|time=([0-9.]+)\s*ms")


async def _probe_single_tunnel(dev: str, peer_in: str) -> None:
    rtt: Optional[float] = None
    try:
        proc = await asyncio.create_subprocess_exec(
            "ping", "-4", "-n", "-q", "-c", "1", "-W", "1", "-I", dev, peer_in,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
        try:
            stdout_b, _ = await asyncio.wait_for(proc.communicate(), timeout=2.5)
        except asyncio.TimeoutError:
            try:
                proc.kill()
            except Exception:
                pass
            stdout_b = b""
        if proc.returncode == 0 and stdout_b:
            m = _RTT_RE.search(stdout_b.decode("utf-8", errors="ignore"))
            if m:
                val = m.group(1) or m.group(2)
                if val:
                    rtt = round(float(val), 1)
    except Exception:
        rtt = None

    hist = _ping_history.get(dev)
    if hist is None:
        hist = deque(maxlen=12)
        _ping_history[dev] = hist
    hist.append(rtt)

    total = len(hist)
    ok_vals = [v for v in hist if v is not None]
    missed = total - len(ok_vals)
    loss_pct = int(round((missed * 100.0) / total)) if total > 0 else 100
    recent = list(hist)[-3:]
    recent_ok = [v for v in recent if v is not None]
    if rtt is not None:
        cur_ms: Optional[float] = rtt
    elif recent_ok:
        cur_ms = round(sum(recent_ok) / len(recent_ok), 1)
    else:
        cur_ms = None
    _ping_latest[dev] = {
        "ping_ms": cur_ms,
        "loss_pct": loss_pct,
        "probes": total,
    }


async def probe_connected_tunnels() -> None:
    tunnels = list_tunnels()
    active_devs = set()
    tasks = []
    for t in tunnels:
        dev = t["dev"]
        if t.get("state") == "Connected" and t.get("peer_in"):
            active_devs.add(dev)
            tasks.append(_probe_single_tunnel(dev, t["peer_in"]))
    for stale in list(_ping_history.keys()):
        if stale not in active_devs:
            _ping_history.pop(stale, None)
            _ping_latest.pop(stale, None)
    if tasks:
        await asyncio.gather(*tasks, return_exceptions=True)


def load_conf() -> Dict[str, Any]:
    p = Path(CONF_PATH)
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_conf(cfg: Dict[str, Any]) -> None:
    p = Path(CONF_PATH)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, p)


def get_public_ip() -> str:
    try:
        out = subprocess.check_output(["hostname", "-I"], text=True, timeout=3).strip()
        for tok in out.split():
            if ":" not in tok and not tok.startswith(("127.", "172.17.", "10.")):
                return tok
        for tok in out.split():
            if ":" not in tok and not tok.startswith("127."):
                return tok
    except Exception:
        pass
    return ""


def read_cpu_sample() -> Tuple[int, int]:
    with open("/proc/stat", "r", encoding="utf-8") as f:
        parts = [int(x) for x in f.readline().split()[1:8]]
    return sum(parts), parts[3] + parts[4]


def read_net_bytes() -> Tuple[int, int]:
    rx = tx = 0
    try:
        with open("/proc/net/dev", "r", encoding="utf-8") as f:
            for line in f.readlines()[2:]:
                if ":" not in line:
                    continue
                iface, rest = line.split(":", 1)
                iface = iface.strip()
                if iface == "lo" or iface.startswith(("gre-", "sit-", "isatap-", "docker", "veth", "br-")):
                    continue
                cols = rest.split()
                rx += int(cols[0])
                tx += int(cols[8])
    except Exception:
        pass
    return rx, tx


def read_iface_stats(dev: str) -> Tuple[int, int, str, str]:
    """Passively read per-interface RX/TX byte counters and compute Mbps rate."""
    rx_p = Path(f"/sys/class/net/{dev}/statistics/rx_bytes")
    tx_p = Path(f"/sys/class/net/{dev}/statistics/tx_bytes")
    if not (rx_p.is_file() and tx_p.is_file()):
        return 0, 0, "0.00", "0.00"
    try:
        rx = int(rx_p.read_text(encoding="utf-8").strip())
        tx = int(tx_p.read_text(encoding="utf-8").strip())
    except Exception:
        return 0, 0, "0.00", "0.00"
    now = time.monotonic()
    prev = _prev_tunnel_net.get(dev)
    rx_mbps = tx_mbps = "0.00"
    if prev and now > prev[2]:
        elapsed = now - prev[2]
        rx_mbps = f"{max(0, rx - prev[0]) * 8 / (elapsed * 1e6):.2f}"
        tx_mbps = f"{max(0, tx - prev[1]) * 8 / (elapsed * 1e6):.2f}"
    _prev_tunnel_net[dev] = (rx, tx, now)
    return rx, tx, rx_mbps, tx_mbps


def collect_metrics(
    prev_cpu: Optional[Tuple[int, int]],
    prev_net: Optional[Tuple[int, int, float]],
) -> Tuple[Dict[str, str], Tuple[int, int], Tuple[int, int, float]]:
    now = time.monotonic()
    cpu_now = read_cpu_sample()
    net_now = read_net_bytes()

    cpu_pct = "0.0%"
    if prev_cpu:
        dt = max(1, cpu_now[0] - prev_cpu[0])
        di = max(0, cpu_now[1] - prev_cpu[1])
        cpu_pct = f"{max(0.0, min(100.0, (dt - di) * 100.0 / dt)):.1f}%"

    rx_mbps = tx_mbps = "0.00"
    if prev_net and now > prev_net[2]:
        elapsed = now - prev_net[2]
        rx_mbps = f"{max(0, net_now[0] - prev_net[0]) * 8 / (elapsed * 1e6):.2f}"
        tx_mbps = f"{max(0, net_now[1] - prev_net[1]) * 8 / (elapsed * 1e6):.2f}"

    mem_total = mem_avail = 0
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    mem_total = int(line.split()[1])
                elif line.startswith("MemAvailable:"):
                    mem_avail = int(line.split()[1])
    except Exception:
        pass
    ram_pct = f"{int(((mem_total - mem_avail) * 100) / mem_total + 0.5)}%" if mem_total > 0 else "0%"

    try:
        du = shutil.disk_usage("/")
        disk_pct = f"{int(du.used * 100 / du.total)}%" if du.total > 0 else "0%"
    except Exception:
        disk_pct = "0%"

    up_str = "-"
    try:
        sec = int(float(Path("/proc/uptime").read_text(encoding="utf-8").split()[0]))
        d, rem = divmod(sec, 86400)
        h, rem = divmod(rem, 3600)
        m = rem // 60
        up_str = f"{d}d {h}h {m}m" if d else (f"{h}h {m}m" if h else f"{m}m")
    except Exception:
        pass

    return (
        {
            "cpu": cpu_pct,
            "ram_pct": ram_pct,
            "disk_pct": disk_pct,
            "rx_mbps": rx_mbps,
            "tx_mbps": tx_mbps,
            "uptime": up_str,
        },
        cpu_now,
        (net_now[0], net_now[1], now),
    )


def _parse_unit(path: str) -> Optional[Dict[str, Any]]:
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
        if not lines or lines[0].strip() != "# Installed by gre-tunnel.sh":
            return None
        for line in lines:
            if line.startswith("ExecStart=") and " up " in line:
                toks = line.split(" up ", 1)[1].split()
                if len(toks) < 3:
                    return None
                role = toks[0].lower()
                local_ep, remote_ep = toks[1], toks[2]
                a_ip = toks[3] if len(toks) > 3 else "10.200.0.1"
                b_ip = toks[4] if len(toks) > 4 else "10.200.0.2"
                t_type = "gre"
                idx = 6
                while idx < len(toks):
                    tk = toks[idx]
                    if tk in ("xgre", "gretap", "ipip", "sit", "isatap", "erspan"):
                        t_type = tk
                        idx += 1
                    elif tk in ("fou-gre", "gue-ipip", "l2tp"):
                        t_type = tk
                        idx += 2
                    elif tk in ("vxlan", "geneve"):
                        t_type = tk
                        idx += 3
                    elif tk == "ipv6":
                        idx += 3
                    elif tk == "ipsec":
                        idx += 2
                    else:
                        idx += 1
                in_loc, in_peer = (a_ip, b_ip) if role in ("a", "kharej") else (b_ip, a_ip)
                return {"type": t_type, "remote": remote_ep, "local_in": in_loc, "peer_in": in_peer}
    except Exception:
        return None
    return None


def list_tunnels() -> List[Dict[str, Any]]:
    nums: List[str] = []
    if Path("/etc/systemd/system/gre-tunnel.service").is_file() or Path("/sys/class/net/gre-tunnel").is_dir():
        nums.append("legacy")
    num_ints = set()
    for p in glob.glob("/etc/systemd/system/gre-tunnel-iran*.service"):
        base = os.path.basename(p)
        tok = base[len("gre-tunnel-iran") : -len(".service")]
        if tok.isdigit() and 1 <= int(tok) <= 16384:
            num_ints.add(int(tok))
    for p in glob.glob("/sys/class/net/gre-iran*"):
        tok = os.path.basename(p)[len("gre-iran") :]
        if tok.isdigit() and 1 <= int(tok) <= 16384:
            num_ints.add(int(tok))
    nums.extend(str(n) for n in sorted(num_ints))

    out: List[Dict[str, Any]] = []
    for num in nums:
        dev = "gre-tunnel" if num == "legacy" else f"gre-iran{num}"
        unit = "/etc/systemd/system/gre-tunnel.service" if num == "legacy" else f"/etc/systemd/system/gre-tunnel-iran{num}.service"
        saved = _parse_unit(unit)
        alias_path = Path(f"/sys/class/net/{dev}/ifalias")
        flags_path = Path(f"/sys/class/net/{dev}/flags")
        live = None
        if alias_path.is_file():
            try:
                parts = alias_path.read_text(encoding="utf-8").strip().split()
                if len(parts) >= 6 and parts[0] == "gre-tunnel.sh":
                    is_up = False
                    if flags_path.is_file():
                        is_up = bool(int(flags_path.read_text(encoding="utf-8").strip(), 16) & 1)
                    live = {
                        "mode": parts[1],
                        "remote": parts[3],
                        "local_in": parts[4],
                        "peer_in": parts[5],
                        "up": is_up,
                    }
            except Exception:
                pass
        if not live and not saved:
            continue
        state = "Connected" if (live and live["up"]) else "Disconnected"
        raw_mode = live["mode"] if live else saved["type"]
        t_name = ""
        name_file = Path(f"/etc/gre-tunnel/names/{dev}.name")
        if name_file.is_file():
            try:
                t_name = name_file.read_text(encoding="utf-8").strip()
            except Exception:
                pass
        rx_b, tx_b, rx_m, tx_m = read_iface_stats(dev)
        pinfo = _ping_latest.get(dev) or {}
        out.append({
            "num": num,
            "dev": dev,
            "name": t_name,
            "state": state,
            "mode": MODE_LABELS.get(raw_mode, "GRE"),
            "remote": live["remote"] if live else saved["remote"],
            "local_in": live["local_in"] if live else saved["local_in"],
            "peer_in": live["peer_in"] if live else saved["peer_in"],
            "rx_bytes": rx_b,
            "tx_bytes": tx_b,
            "rx_mbps": rx_m,
            "tx_mbps": tx_m,
            "ping_ms": pinfo.get("ping_ms"),
            "loss_pct": pinfo.get("loss_pct"),
            "probes": pinfo.get("probes", 0),
        })
    return out


def register_node(cfg: Dict[str, Any]) -> Dict[str, Any]:
    panel_url = cfg["panel_url"].rstrip("/")
    payload = json.dumps({
        "join_token": cfg.get("join_token", ""),
        "name": cfg.get("name") or socket.gethostname(),
        "hostname": socket.gethostname(),
        "role": cfg.get("role", "kharej"),
        "public_ip": get_public_ip(),
    }).encode("utf-8")
    req = urllib.request.Request(
        f"{panel_url}/api/nodes/register",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not data.get("ok") or not data.get("node_token"):
        raise RuntimeError(f"Registration failed: {data}")
    cfg["node_id"] = data["node_id"]
    cfg["node_token"] = data["node_token"]
    cfg.pop("join_token", None)
    save_conf(cfg)
    return cfg


def _install_validated_script(data: bytes, source_label: str) -> Tuple[bool, str]:
    target = Path(GRE_SCRIPT) if Path(GRE_SCRIPT).parent.is_dir() else Path("/root/gre-tunnel.sh")
    if len(data) < 500 or b"#!/usr/bin/env bash" not in data[:200] or b"owner=gre-tunnel.sh" not in data[:2000]:
        return False, f"Downloaded gre-tunnel.sh from {source_label} is missing expected markers."
    tmp = target.with_suffix(".sh.tmp")
    try:
        tmp.write_bytes(data)
        chk = subprocess.run(["bash", "-n", str(tmp)], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
        if chk.returncode != 0:
            tmp.unlink(missing_ok=True)
            return False, f"Syntax check failed: {(chk.stderr or chk.stdout).strip()}"
        os.chmod(tmp, 0o755)
        os.replace(tmp, target)
        synced = [str(target)]
        root_copy = Path("/root/gre-tunnel.sh")
        if root_copy.is_file() and root_copy.resolve() != target.resolve():
            try:
                rtmp = root_copy.with_suffix(".sh.tmp")
                rtmp.write_bytes(data)
                os.chmod(rtmp, 0o755)
                os.replace(rtmp, root_copy)
                synced.append(str(root_copy))
            except Exception:
                pass
        return True, f"Updated {', '.join(synced)} ({len(data)} bytes) from {source_label}"
    except Exception as e:
        try:
            tmp.unlink(missing_ok=True)
        except Exception:
            pass
        return False, f"Install error: {e}"


def sync_script_from_github() -> Tuple[bool, str]:
    ref_url = f"https://api.github.com/repos/majicplay/gre-tunnel/git/ref/heads/main?update={int(time.time())}"
    try:
        req = urllib.request.Request(ref_url, headers={"Cache-Control": "no-cache", "User-Agent": "gre-agent"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            meta = json.loads(resp.read().decode("utf-8"))
        sha = (meta.get("object") or {}).get("sha", "")
        if not sha or len(sha) != 40:
            return False, "GitHub did not return a valid commit SHA."
        raw_url = f"https://raw.githubusercontent.com/majicplay/gre-tunnel/{sha}/gre-tunnel.sh"
        req2 = urllib.request.Request(raw_url, headers={"Cache-Control": "no-cache", "User-Agent": "gre-agent"})
        with urllib.request.urlopen(req2, timeout=45) as resp2:
            data = resp2.read()
        return _install_validated_script(data, f"GitHub ({sha[:8]})")
    except Exception as e:
        return False, f"GitHub download failed: {e}"


def sync_script_from_panel() -> Tuple[bool, str]:
    cfg = load_conf()
    panel_url = (cfg.get("panel_url") or "").rstrip("/")
    target = Path(GRE_SCRIPT) if Path(GRE_SCRIPT).parent.is_dir() else Path("/root/gre-tunnel.sh")
    if panel_url:
        tmp = target.with_suffix(".sh.tmp")
        try:
            req = urllib.request.Request(f"{panel_url}/dl/gre-tunnel.sh", headers={"Cache-Control": "no-cache"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
            if len(data) < 500 or b"#!/usr/bin/env bash" not in data[:200] or b"owner=gre-tunnel.sh" not in data[:2000]:
                return False, "Downloaded gre-tunnel.sh is missing expected markers."
            tmp.write_bytes(data)
            chk = subprocess.run(["bash", "-n", str(tmp)], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
            if chk.returncode != 0:
                tmp.unlink(missing_ok=True)
                return False, f"Syntax check failed: {(chk.stderr or chk.stdout).strip()}"
            os.chmod(tmp, 0o755)
            os.replace(tmp, target)
            synced = [str(target)]
            # Also keep /root/gre-tunnel.sh in sync if present
            root_copy = Path("/root/gre-tunnel.sh")
            if root_copy.is_file() and root_copy.resolve() != target.resolve():
                try:
                    rtmp = root_copy.with_suffix(".sh.tmp")
                    rtmp.write_bytes(data)
                    os.chmod(rtmp, 0o755)
                    os.replace(rtmp, root_copy)
                    synced.append(str(root_copy))
                except Exception:
                    pass
            return True, f"Updated {', '.join(synced)} ({len(data)} bytes) from {panel_url}"
        except Exception as e:
            try:
                tmp.unlink(missing_ok=True)
            except Exception:
                pass
            # Fallback to built-in update-script
            ok_fb, out_fb = run_gre_cmd(["update-script"], timeout=75)
            return ok_fb, f"Panel download fallback ({e}): {out_fb}"
    return run_gre_cmd(["update-script"], timeout=75)


def update_agent_from_panel() -> Tuple[bool, str]:
    cfg = load_conf()
    panel_url = (cfg.get("panel_url") or "").rstrip("/")
    if not panel_url:
        return False, "No panel_url configured."
    target = Path(__file__).resolve()
    tmp = target.with_suffix(".py.tmp")
    try:
        req = urllib.request.Request(f"{panel_url}/dl/gre-agent.py", headers={"Cache-Control": "no-cache"})
        with urllib.request.urlopen(req, timeout=25) as resp:
            data = resp.read()
        if len(data) < 500 or b"agent_main" not in data:
            return False, "Downloaded gre-agent.py looks invalid."
        tmp.write_bytes(data)
        py_compile.compile(str(tmp), doraise=True)
        os.chmod(tmp, 0o755)
        os.replace(tmp, target)
        # Schedule a clean restart slightly after returning the RPC result
        subprocess.Popen(
            ["bash", "-c", "sleep 1.2 && systemctl restart gre-agent.service"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return True, f"Updated {target} ({len(data)} bytes). Restarting gre-agent.service..."
    except Exception as e:
        try:
            tmp.unlink(missing_ok=True)
        except Exception:
            pass
        return False, f"Agent update failed: {e}"


def run_gre_cmd(args: List[str], timeout: int = 60) -> Tuple[bool, str]:
    script = GRE_SCRIPT if Path(GRE_SCRIPT).is_file() else "/root/gre-tunnel.sh"
    try:
        res = subprocess.run(
            ["bash", script] + args,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            env={**os.environ, "NO_COLOR": "1", "LC_ALL": "C"},
        )
        out = ((res.stdout or "") + ("\n" + res.stderr if res.stderr else "")).strip()
        return res.returncode == 0, out
    except subprocess.TimeoutExpired:
        return False, f"Timed out after {timeout}s."
    except Exception as e:
        return False, str(e)


async def handle_rpc(msg: Dict[str, Any]) -> Dict[str, Any]:
    req_id = msg.get("id", "")
    action = msg.get("action", "")
    params = msg.get("params") or {}
    ok = False
    out = ""

    if action == "rename_server":
        name = str(params.get("name", "")).strip()
        ok, out = run_gre_cmd(["rename-server", name], timeout=15)
        if ok:
            cfg = load_conf()
            cfg["name"] = name
            save_conf(cfg)
    elif action == "server_action":
        act = params.get("action", "")
        mapping = {
            "doctor": ["doctor", "--plain"],
            "automtu": ["auto-mtu"],
            "fixip": ["fix-ip", "--yes"],
            "optimize": ["optimize-server"],
            "cleandisk": ["clean-disk"],
            "osupdate": ["update-server"],
            "reboot": ["reboot", "--yes"],
            "update_script": ["update-script"],
            "bbr": ["bbr"],
            "forwarding": ["forwarding"],
            "ipv6_on": ["ipv6", "on"],
            "ipv6_off": ["ipv6", "off"],
            "file_limit": ["file-limit"],
            "tcp_cleanup": ["tcp-cleanup"],
            "socket_buffers": ["socket-buffers"],
            "swap_auto": ["swap", "auto"],
            "swap_remove": ["swap", "remove"],
            "dns_test": ["dns-test"],
            "auto_update_on": ["auto-update", "on"],
            "auto_update_off": ["auto-update", "off"],
            "auto_update_status": ["auto-update", "status"],
            "shortcut_install": ["shortcut", "install"],
            "shortcut_remove": ["shortcut", "remove"],
            "setup_monitoring": ["setup-monitoring"],
            "telegram_report": ["telegram-report"],
        }
        if act == "update_script":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, sync_script_from_panel)
        elif act == "update_script_github":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, sync_script_from_github)
        elif act == "update_agent":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, update_agent_from_panel)
        elif act in mapping:
            tmo = 300 if act in ("optimize", "osupdate") else 75
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, mapping[act], tmo)
        else:
            out = f"Unsupported action: {act}"
    elif action == "tunnel_action":
        pn = str(params.get("peer_number", "1"))
        act = str(params.get("action", "status"))
        prefix = [] if pn == "legacy" else ["--peer", pn]
        args = prefix + ([act, "bidir"] if act == "speed-test" else [act])
        tmo = 95 if act == "speed-test" else 50
        ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, args, tmo)
    elif action == "switch_mode":
        pn = str(params.get("peer_number", "1"))
        mode = str(params.get("mode", "gre"))
        prefix = [] if pn == "legacy" else ["--peer", pn]
        ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, prefix + ["switch-mode", "--yes", mode], 55)
    elif action == "port_rule":
        pn = str(params.get("peer_number", "1"))
        op = str(params.get("op", "port-add"))
        proto = str(params.get("proto", "both"))
        listen_ip = str(params.get("listen_ip", ""))
        ports = str(params.get("ports", ""))
        peer_port = str(params.get("peer_port", ""))
        prefix = [] if pn == "legacy" else ["--peer", pn]
        args = prefix + [op, proto, listen_ip, ports]
        if op == "port-add" and peer_port:
            args.append(peer_port)
        ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, args, 30)
    elif action == "install_tunnel":
        pn = str(params.get("peer_number", "1"))
        role = str(params.get("role", "a"))
        local_ip = str(params.get("local_ip", ""))
        remote_ip = str(params.get("remote_ip", ""))
        inner_a = str(params.get("inner_a", "10.200.0.1"))
        inner_b = str(params.get("inner_b", "10.200.0.2"))
        proto = str(params.get("protocol", "gre"))
        profile = str(params.get("profile", "normal"))
        udp_port = str(params.get("udp_port", ""))
        vni = str(params.get("vni", ""))
        ipsec_psk = str(params.get("ipsec_psk", ""))
        prefix = [] if pn == "legacy" else ["--peer", pn]
        args = prefix + ["install", role, local_ip, remote_ip, inner_a, inner_b, "auto"]
        if proto in ("vxlan", "geneve"):
            args += [proto, vni or "100", udp_port or "4789"]
        elif proto in ("fou-gre", "gue-ipip", "l2tp"):
            args += [proto, udp_port or "5555"]
        elif proto in ("xgre", "gretap", "ipip", "sit", "isatap", "erspan"):
            args += [proto]
        if ipsec_psk:
            args += ["ipsec", ipsec_psk]
        if profile == "gaming":
            args += ["gaming"]
        ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, args, 75)
    else:
        out = f"Unknown RPC action: {action}"

    return {"type": "rpc_result", "id": req_id, "ok": ok, "output": out}


class StdlibWS:
    """Minimal zero-dependency RFC 6455 asyncio WebSocket client."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        self.reader = reader
        self.writer = writer
        self._write_lock = asyncio.Lock()
        self.closed = False

    @classmethod
    async def connect(cls, url: str, timeout: float = 15.0) -> "StdlibWS":
        parsed = urllib.parse.urlparse(url)
        use_ssl = parsed.scheme == "wss"
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if use_ssl else 80)
        path = parsed.path or "/"
        if parsed.query:
            path += "?" + parsed.query
        ssl_ctx = ssl.create_default_context() if use_ssl else None
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(host, port, ssl=ssl_ctx, server_hostname=host if use_ssl else None),
            timeout=timeout,
        )
        try:
            ws_key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
            host_hdr = f"{host}:{port}" if parsed.port else host
            req = (
                f"GET {path} HTTP/1.1\r\n"
                f"Host: {host_hdr}\r\n"
                f"Upgrade: websocket\r\n"
                f"Connection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {ws_key}\r\n"
                f"Sec-WebSocket-Version: 13\r\n"
                f"User-Agent: gre-agent/1.0\r\n\r\n"
            ).encode("ascii")
            writer.write(req)
            await asyncio.wait_for(writer.drain(), timeout=timeout)
            status_line = await asyncio.wait_for(reader.readline(), timeout=timeout)
            if not status_line.startswith(b"HTTP/1.1 101"):
                raise ConnectionError(f"WS handshake failed: {status_line.decode('utf-8', 'replace').strip()}")
            headers: Dict[str, str] = {}
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=timeout)
                if line in (b"\r\n", b"\n", b""):
                    break
                if b":" in line:
                    k, v = line.decode("latin1").split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            expected = base64.b64encode(
                hashlib.sha1((ws_key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
            ).decode("ascii")
            if headers.get("sec-websocket-accept") != expected:
                raise ConnectionError("Invalid Sec-WebSocket-Accept header")
            return cls(reader, writer)
        except Exception:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass
            raise

    async def _send_frame(self, opcode: int, payload: bytes) -> None:
        mask = secrets.token_bytes(4)
        n = len(payload)
        header = bytearray([0x80 | (opcode & 0x0F)])
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", n))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", n))
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        async with self._write_lock:
            self.writer.write(bytes(header) + masked)
            await self.writer.drain()

    async def send(self, text: str) -> None:
        await self._send_frame(0x1, text.encode("utf-8"))

    async def ping(self) -> None:
        await self._send_frame(0x9, b"hb")

    async def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        try:
            await self._send_frame(0x8, b"")
        except Exception:
            pass
        try:
            self.writer.close()
            await self.writer.wait_closed()
        except Exception:
            pass

    async def recv(self) -> Optional[str]:
        chunks: List[bytes] = []
        while True:
            hdr = await self.reader.readexactly(2)
            b1, b2 = hdr[0], hdr[1]
            fin = bool(b1 & 0x80)
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", await self.reader.readexactly(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", await self.reader.readexactly(8))[0]
            mask_key = await self.reader.readexactly(4) if masked else b""
            payload = await self.reader.readexactly(length) if length else b""
            if masked:
                payload = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))
            if opcode == 0x8:  # close
                self.closed = True
                return None
            if opcode == 0x9:  # ping -> pong
                await self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # pong
                continue
            chunks.append(payload)
            if fin:
                return b"".join(chunks).decode("utf-8", errors="replace")


async def agent_main() -> None:
    prev_cpu: Optional[Tuple[int, int]] = None
    prev_net: Optional[Tuple[int, int, float]] = None

    while True:
        cfg = load_conf()
        panel_url = (cfg.get("panel_url") or "").rstrip("/")
        if not panel_url:
            await asyncio.sleep(5)
            continue

        if not cfg.get("node_token"):
            try:
                cfg = register_node(cfg)
            except Exception as e:
                print(f"Register error: {e}", file=sys.stderr)
                await asyncio.sleep(5)
                continue

        ws_url = panel_url.replace("https://", "wss://").replace("http://", "ws://") + f"/ws/agent?token={cfg['node_token']}"
        ws: Optional[StdlibWS] = None
        try:
            ws = await StdlibWS.connect(ws_url, timeout=15.0)

            async def sender() -> None:
                nonlocal prev_cpu, prev_net
                tick = 0
                while not ws.closed:
                    metrics, prev_cpu, prev_net = collect_metrics(prev_cpu, prev_net)
                    tunnels = list_tunnels()
                    await ws.send(json.dumps({
                        "type": "heartbeat",
                        "public_ip": get_public_ip(),
                        "metrics": metrics,
                        "tunnels": tunnels,
                    }))
                    tick += 1
                    if tick % 4 == 0:
                        await ws.ping()
                    await asyncio.sleep(5)

            async def receiver() -> None:
                while not ws.closed:
                    raw = await ws.recv()
                    if raw is None:
                        break
                    msg = json.loads(raw)
                    if msg.get("type") == "rpc":
                        resp = await handle_rpc(msg)
                        await ws.send(json.dumps(resp))

            async def prober() -> None:
                while not ws.closed:
                    try:
                        await probe_connected_tunnels()
                    except Exception:
                        pass
                    await asyncio.sleep(8)

            tasks = [asyncio.create_task(sender()), asyncio.create_task(receiver()), asyncio.create_task(prober())]
            done, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for t in pending:
                t.cancel()
            for t in done:
                exc = t.exception()
                if exc:
                    raise exc
        except Exception as e:
            print(f"WS reconnecting: {e}", file=sys.stderr)
        finally:
            if ws is not None:
                await ws.close()
        await asyncio.sleep(4)


if __name__ == "__main__":
    asyncio.run(agent_main())
